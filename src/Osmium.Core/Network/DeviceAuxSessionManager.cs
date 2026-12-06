using System.Collections.Concurrent;
using Osmium.Core.Models;
using Osmium.Core.Services;

namespace Osmium.Core.Network;

public sealed class AuxSessionLease : IDisposable
{
    private readonly Action _release;
    private int _disposed;

    public string DeviceId { get; }
    public ClientAuxSessionHandle Session { get; }

    internal AuxSessionLease(string deviceId, ClientAuxSessionHandle session, Action release)
    {
        DeviceId = deviceId;
        Session = session;
        _release = release;
    }

    public void Dispose()
    {
        if (Interlocked.Exchange(ref _disposed, 1) != 0) return;
        _release();
    }
}

/// <summary>
/// Manages per-device Aux/UDP utility sessions on Windows:
/// - Reuses an active full video session if one is already open to the target device.
/// - Otherwise connects and ref-counts a headless Aux-Only utility session with a 60s idle grace timer.
/// - Performs make-before-break handoff when a video session closes while utility leases are still held.
/// </summary>
public sealed class DeviceAuxSessionManager : IDisposable
{
    private static readonly TimeSpan IdleGracePeriod = TimeSpan.FromSeconds(60);

    private sealed class DeviceEntry
    {
        public readonly SemaphoreSlim Gate = new(1, 1);
        public ClientAuxSessionHandle? VideoBackedSession;
        public ClientAuxSessionHandle? HeadlessSession;
        public int LeaseCount;
        public string? LastAccessCode;
        public bool LastSameAccount;
        public CancellationTokenSource? IdleTimerCts;
    }

    private readonly P2PCoordinator _coordinator;
    private readonly LoggingService _log;
    private readonly ConcurrentDictionary<string, DeviceEntry> _entries = new(StringComparer.OrdinalIgnoreCase);
    private int _disposed;

    public event Action<string, ClientAuxSessionHandle?>? DeviceSessionSwitched;

    public DeviceAuxSessionManager(P2PCoordinator coordinator, LoggingService log)
    {
        _coordinator = coordinator;
        _log = log;
    }

    private static string Norm(string deviceId) => DeviceIdentity.NormalizeDeviceId(deviceId);

    public void RegisterActiveVideoSession(string deviceId, ClientAuxSessionHandle videoSession)
    {
        string key = Norm(deviceId);
        if (string.IsNullOrEmpty(key)) return;
        var entry = _entries.GetOrAdd(key, _ => new DeviceEntry());
        entry.Gate.Wait();
        try
        {
            entry.VideoBackedSession = videoSession;
            entry.IdleTimerCts?.Cancel();
            entry.IdleTimerCts = null;
        }
        finally
        {
            entry.Gate.Release();
        }

        DeviceSessionSwitched?.Invoke(key, videoSession);
    }

    public async Task UnregisterActiveVideoSessionAsync(string deviceId, ClientAuxSessionHandle closingVideoSession)
    {
        string key = Norm(deviceId);
        if (string.IsNullOrEmpty(key) || !_entries.TryGetValue(key, out var entry)) return;

        bool needHandoff;
        string? code;
        bool sameAccount;
        await entry.Gate.WaitAsync().ConfigureAwait(false);
        try
        {
            if (!ReferenceEquals(entry.VideoBackedSession, closingVideoSession)) return;
            needHandoff = entry.LeaseCount > 0 && entry.HeadlessSession is not { IsDisposed: false };
            code = entry.LastAccessCode;
            sameAccount = entry.LastSameAccount;
        }
        finally
        {
            entry.Gate.Release();
        }

        if (needHandoff && Volatile.Read(ref _disposed) == 0)
        {
            // Make-before-break: bring up a headless Aux-Only replacement before clearing the video reference.
            using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(15));
            var (ok, err, replacement) = await _coordinator.ConnectUtilitySessionAsync(
                key, code, cts.Token, sameAccount).ConfigureAwait(false);
            if (ok && replacement != null)
            {
                await entry.Gate.WaitAsync().ConfigureAwait(false);
                try
                {
                    entry.HeadlessSession = replacement;
                    HookHeadlessEnded(key, entry, replacement);
                }
                finally
                {
                    entry.Gate.Release();
                }

                _log.Info($"Make-before-break handoff to headless Aux-Only session succeeded for {key}");
            }
            else
            {
                _log.Warn($"Make-before-break handoff failed for {key}: {err}");
            }
        }

        ClientAuxSessionHandle? active;
        await entry.Gate.WaitAsync().ConfigureAwait(false);
        try
        {
            if (ReferenceEquals(entry.VideoBackedSession, closingVideoSession))
            {
                entry.VideoBackedSession = null;
            }

            active = entry.HeadlessSession is { IsDisposed: false } h ? h : null;
        }
        finally
        {
            entry.Gate.Release();
        }

        DeviceSessionSwitched?.Invoke(key, active);
    }

    public ClientAuxSessionHandle? TryGetActiveSession(string deviceId)
    {
        string key = Norm(deviceId);
        if (string.IsNullOrEmpty(key) || !_entries.TryGetValue(key, out var entry)) return null;
        if (entry.VideoBackedSession is { IsDisposed: false } v) return v;
        if (entry.HeadlessSession is { IsDisposed: false } h) return h;
        return null;
    }

    public async Task<(bool Ok, string ErrorMessage, AuxSessionLease? Lease)> AcquireAsync(
        string deviceId,
        string? accessCode,
        CancellationToken ct,
        bool sameAccountConnect = false)
    {
        if (Volatile.Read(ref _disposed) != 0)
        {
            return (false, "Session manager disposed", null);
        }

        string key = Norm(deviceId);
        if (string.IsNullOrEmpty(key)) return (false, "Invalid device ID", null);
        var entry = _entries.GetOrAdd(key, _ => new DeviceEntry());

        await entry.Gate.WaitAsync(ct).ConfigureAwait(false);
        try
        {
            entry.LastAccessCode = accessCode;
            entry.LastSameAccount = sameAccountConnect;
            entry.IdleTimerCts?.Cancel();
            entry.IdleTimerCts = null;

            ClientAuxSessionHandle? existing = entry.VideoBackedSession is { IsDisposed: false } v
                ? v
                : (entry.HeadlessSession is { IsDisposed: false } h ? h : null);

            if (existing != null)
            {
                entry.LeaseCount++;
                return (true, string.Empty, new AuxSessionLease(key, existing, () => ReleaseLease(key, entry)));
            }

            var (ok, err, created) = await _coordinator.ConnectUtilitySessionAsync(
                key, accessCode, ct, sameAccountConnect).ConfigureAwait(false);
            if (!ok || created == null)
            {
                return (false, err, null);
            }

            entry.HeadlessSession = created;
            entry.LeaseCount++;
            HookHeadlessEnded(key, entry, created);
            DeviceSessionSwitched?.Invoke(key, created);
            return (true, string.Empty, new AuxSessionLease(key, created, () => ReleaseLease(key, entry)));
        }
        finally
        {
            entry.Gate.Release();
        }
    }

    private void HookHeadlessEnded(string key, DeviceEntry entry, ClientAuxSessionHandle handle)
    {
        handle.Ended += _reason =>
        {
            _ = Task.Run(async () =>
            {
                await entry.Gate.WaitAsync().ConfigureAwait(false);
                try
                {
                    if (ReferenceEquals(entry.HeadlessSession, handle))
                    {
                        entry.HeadlessSession = null;
                    }
                }
                finally
                {
                    entry.Gate.Release();
                }

                DeviceSessionSwitched?.Invoke(key, entry.VideoBackedSession);
            });
        };
    }

    private void ReleaseLease(string key, DeviceEntry entry)
    {
        _ = Task.Run(async () =>
        {
            CancellationTokenSource? idleCts = null;
            await entry.Gate.WaitAsync().ConfigureAwait(false);
            try
            {
                if (entry.LeaseCount > 0) entry.LeaseCount--;
                if (entry.LeaseCount == 0 && entry.HeadlessSession is { IsDisposed: false })
                {
                    entry.IdleTimerCts?.Cancel();
                    idleCts = entry.IdleTimerCts = new CancellationTokenSource();
                }
            }
            finally
            {
                entry.Gate.Release();
            }

            if (idleCts == null) return;
            try
            {
                await Task.Delay(IdleGracePeriod, idleCts.Token).ConfigureAwait(false);
                ClientAuxSessionHandle? toClose = null;
                await entry.Gate.WaitAsync().ConfigureAwait(false);
                try
                {
                    if (entry.LeaseCount == 0 && ReferenceEquals(entry.IdleTimerCts, idleCts))
                    {
                        toClose = entry.HeadlessSession;
                        entry.HeadlessSession = null;
                        entry.IdleTimerCts = null;
                    }
                }
                finally
                {
                    entry.Gate.Release();
                }

                toClose?.DisposeWithReason("utility_idle_timeout");
                if (toClose != null)
                {
                    DeviceSessionSwitched?.Invoke(key, entry.VideoBackedSession);
                }
            }
            catch (OperationCanceledException)
            {
            }
        });
    }

    public void Dispose()
    {
        if (Interlocked.Exchange(ref _disposed, 1) != 0) return;
        foreach (var kv in _entries)
        {
            var entry = kv.Value;
            entry.IdleTimerCts?.Cancel();
            try
            {
                entry.HeadlessSession?.DisposeWithReason("app_shutdown");
            }
            catch
            {
            }
        }

        _entries.Clear();
    }
}
