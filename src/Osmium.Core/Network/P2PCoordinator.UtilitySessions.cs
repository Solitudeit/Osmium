using System.Collections.Concurrent;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using Osmium.Core.Interop;
using Osmium.Core.Models;
using Osmium.Core.Services;

namespace Osmium.Core.Network;

public sealed class ClientAuxSessionHandle : IDisposable
{
    private readonly Action<string?> _disposeAction;
    private int _disposed;

    public required string SessionId { get; init; }
    public required string TargetDeviceId { get; init; }
    public required AuxTransferChannel AuxChannel { get; init; }
    public required FileWorkspace Workspace { get; init; }
    public required PortMappingClient PortMapping { get; init; }
    public required bool PeerSupportsUdpTunnel { get; init; }
    public required bool IsHeadlessAuxOnly { get; init; }
    public required Func<int> GetTransportRoute { get; init; }

    public bool IsRelay => GetTransportRoute() == 4;
    public bool IsDisposed => Volatile.Read(ref _disposed) != 0;

    public event Action<string>? Ended;

    internal ClientAuxSessionHandle(Action<string?> disposeAction)
    {
        _disposeAction = disposeAction;
    }

    internal void NotifyEnded(string reason)
    {
        Ended?.Invoke(reason);
    }

    public void Dispose() => DisposeWithReason(null);

    public void DisposeWithReason(string? reason)
    {
        if (Interlocked.Exchange(ref _disposed, 1) != 0) return;
        _disposeAction(reason);
    }
}

// Headless Aux-Only utility sessions (file transfer + TCP/UDP port forwarding)
// kept isolated from the single remote-desktop video slot (HasActiveHostPipeline).
//
// [Controller] --(requestedProfile.auxOnly + hdr.reserved=0x0001)--> [P2PCoordinator.UtilitySessions]
//                                                                       ├── max 4 concurrent sessions
//                                                                       ├── AuxTransferChannel (0x40, KCP)
//                                                                       │     ├── FileWorkspace v2
//                                                                       │     └── PortMappingHost (TCP+UDP ctrl)
//                                                                       └── UdpTunnel (0x53, NO KCP)
public sealed partial class P2PCoordinator
{
    public const int MaxConcurrentUtilitySessions = 4;
    public const string PeerUpgradeRequiredErrorCode = "PEER_UPGRADE_REQUIRED";

    private sealed class UtilityHostSession : IDisposable
    {
        private readonly object _lock = new();
        private readonly SignalingClient _signaling;
        private readonly LoggingService _log;
        private readonly string _sessionId;
        private readonly string _clientDeviceId;
        private readonly Action<string> _onRemoved;
        private IntPtr _auxHandle;
        private IntPtr _transport;
        private CloudRelayTransport? _relay;
        private AuxTransferChannel? _auxChannel;
        // Rooted native callbacks for the lifetime of the native session handle.
        private OsmiumAuxDataDelegate? _auxDataDelegate;
        private OsmiumUdpTunnelDataDelegate? _udpTunnelDelegate;
        private OsmiumAuxSessionEndedDelegate? _endedDelegate;
        private int _disposed;
        private int _transportRoute;

        public UtilityHostSession(
            SignalingClient signaling,
            LoggingService log,
            string sessionId,
            string clientDeviceId,
            IntPtr transport,
            CloudRelayTransport? relay,
            int initialRoute,
            Action<string> onRemoved)
        {
            _signaling = signaling;
            _log = log;
            _sessionId = sessionId;
            _clientDeviceId = clientDeviceId;
            _transport = transport;
            _relay = relay;
            _transportRoute = initialRoute;
            _onRemoved = onRemoved;
        }

        public bool Start(
            OsmiumSettings settings,
            bool hostEncrypt,
            bool sameAccountVerified,
            bool viewOnly,
            bool reliableUnderlying,
            bool isServiceHostMode,
            string peerDisplayName,
            Func<string, string, int, CancellationToken, Task<bool>>? confirmPortMapping,
            Func<string, CancellationToken, Task<bool>>? confirmShell)
        {
            var auxChannel = new AuxTransferChannel(
                isController: false,
                sendRaw: SendAuxData,
                log: _log,
                reliableUnderlyingTransport: reliableUnderlying);

            auxChannel.SendUdpTunnel = SendUdpTunnelData;
            auxChannel.GetTransportRoute = GetCurrentRoute;
            auxChannel.GetHostAllowsFileTransfer = () => !viewOnly && settings.HostAllowFileTransfer;

            int remoteFileTransferDirection = (int)FileTransferDirection.Bidirectional;
            bool remoteFileTransferEnabled = true;

            auxChannel.RemoteFeatureConfigReceived += cfg =>
            {
                remoteFileTransferEnabled = cfg.FileTransferEnabled;
                remoteFileTransferDirection = (int)cfg.FileTransferDirection;
                if (!cfg.FileTransferEnabled)
                {
                    auxChannel.CancelAllFileTransfers();
                }
            };

            if (hostEncrypt && !viewOnly && settings.HostAllowPortMapping)
            {
                bool autoApprove = sameAccountVerified && settings.HostPortMappingAutoApproveSameAccount;
                auxChannel.EnablePortMappingHost(
                    confirmPortMapping == null
                        ? null
                        : (address, port, cancellation) => confirmPortMapping(peerDisplayName, address, port, cancellation),
                    confirmShell == null
                        ? null
                        : cancellation => confirmShell(peerDisplayName, cancellation),
                    autoApprove: autoApprove,
                    allowLanTargets: settings.HostAllowLanPortMapping);
            }

            if (hostEncrypt && !viewOnly)
            {
                bool allowFullDisk = sameAccountVerified && settings.HostAllowFullDiskBrowse;
                bool WorkspaceAllowed() => !viewOnly && settings.HostAllowFileTransfer && remoteFileTransferEnabled;
                auxChannel.EnableFileWorkspaceHost(
                    () => GetCurrentRoute() is >= 1 and <= 3,
                    () => WorkspaceAllowed() && (FileTransferDirection)remoteFileTransferDirection !=
                        FileTransferDirection.HostToControllerOnly,
                    () => WorkspaceAllowed() && (FileTransferDirection)remoteFileTransferDirection !=
                        FileTransferDirection.ControllerToHostOnly,
                    allowFullDiskBrowse: allowFullDisk,
                    allowRelay: true,
                    isServiceHostMode: isServiceHostMode);
            }

            _auxChannel = auxChannel;
            _auxDataDelegate = (ptr, len) =>
            {
                if (ptr == IntPtr.Zero || len <= 0 || Volatile.Read(ref _disposed) != 0) return;
                byte[] copy = new byte[len];
                Marshal.Copy(ptr, copy, 0, len);
                _auxChannel?.HandleIncomingPacket(copy);
            };
            _udpTunnelDelegate = (ptr, len) =>
            {
                if (ptr == IntPtr.Zero || len <= 0 || Volatile.Read(ref _disposed) != 0) return;
                byte[] copy = new byte[len];
                Marshal.Copy(ptr, copy, 0, len);
                _auxChannel?.HandleIncomingUdpTunnelPacket(copy);
            };
            _endedDelegate = (code, msg) =>
            {
                _log.Info($"Utility host session {_sessionId} ended ({code}): {msg}");
                _ = Task.Run(() => DisposeWithReason(notifyPeer: false, reason: null));
            };

            var callbacks = new OsmiumAuxSessionCallbacks
            {
                OnAuxData = Marshal.GetFunctionPointerForDelegate(_auxDataDelegate),
                OnUdpTunnelData = Marshal.GetFunctionPointerForDelegate(_udpTunnelDelegate),
                OnEnded = Marshal.GetFunctionPointerForDelegate(_endedDelegate),
                OnLog = IntPtr.Zero
            };

            if (NativeMethods.Osmium_StartAuxSession(_transport, isHost: 1, in callbacks, out IntPtr handle) == 0)
            {
                auxChannel.Dispose();
                _auxChannel = null;
                return false;
            }

            lock (_lock)
            {
                _auxHandle = handle;
            }

            auxChannel.NotifyHostFileTransferPolicy(settings.HostAllowFileTransfer);
            return true;
        }

        private int GetCurrentRoute()
        {
            IntPtr h;
            lock (_lock) h = _auxHandle;
            if (h != IntPtr.Zero)
            {
                int r = NativeMethods.Osmium_AuxGetTransportRoute(h);
                if (r > 0) Volatile.Write(ref _transportRoute, r);
            }

            return Volatile.Read(ref _transportRoute);
        }

        private bool SendAuxData(byte[] data, int len)
        {
            IntPtr h;
            lock (_lock) h = _auxHandle;
            if (h == IntPtr.Zero || Volatile.Read(ref _disposed) != 0) return false;
            return NativeMethods.Osmium_AuxSendAuxData(h, data, len) != 0;
        }

        private bool SendUdpTunnelData(byte[] data, int len)
        {
            IntPtr h;
            lock (_lock) h = _auxHandle;
            if (h == IntPtr.Zero || Volatile.Read(ref _disposed) != 0) return false;
            return NativeMethods.Osmium_AuxSendUdpTunnelData(h, data, len) != 0;
        }

        public void Dispose() => DisposeWithReason(notifyPeer: true, reason: null);

        public void DisposeWithReason(bool notifyPeer, string? reason)
        {
            if (Interlocked.Exchange(ref _disposed, 1) != 0) return;

            IntPtr auxHandle;
            IntPtr transport;
            CloudRelayTransport? relay;
            AuxTransferChannel? auxChannel;
            lock (_lock)
            {
                auxHandle = _auxHandle;
                _auxHandle = IntPtr.Zero;
                transport = _transport;
                _transport = IntPtr.Zero;
                relay = _relay;
                _relay = null;
                auxChannel = _auxChannel;
                _auxChannel = null;
            }

            _onRemoved(_sessionId);

            try { auxChannel?.Dispose(); } catch { }
            try
            {
                if (auxHandle != IntPtr.Zero)
                {
                    NativeMethods.Osmium_StopAuxSession(auxHandle, notifyPeer ? reason : null);
                }
            }
            catch { }

            try { relay?.Dispose(); } catch { }
            try
            {
                if (transport != IntPtr.Zero)
                {
                    NativeMethods.Osmium_CloseTransport(transport);
                    NativeMethods.Osmium_DestroyTransport(transport);
                }
            }
            catch { }

            if (notifyPeer)
            {
                _ = Task.Run(() => _signaling.SendSessionEndAsync(
                    _sessionId,
                    _clientDeviceId,
                    string.IsNullOrWhiteSpace(reason) ? "utility_host_closed" : reason,
                    role: "host",
                    failed: false));
            }

            _auxDataDelegate = null;
            _udpTunnelDelegate = null;
            _endedDelegate = null;
        }
    }

    private readonly ConcurrentDictionary<string, UtilityHostSession> _utilitySessions =
        new(StringComparer.OrdinalIgnoreCase);

    public int ActiveUtilitySessionCount => _utilitySessions.Count;

    public bool HasActiveUtilitySessions => !_utilitySessions.IsEmpty;

    public event Action? UtilitySessionsChanged;

    public void DisconnectAllUtilitySessions(bool notifyPeers = true, string? reason = null)
    {
        var keys = _utilitySessions.Keys.ToList();
        foreach (string key in keys)
        {
            if (_utilitySessions.TryRemove(key, out var session))
            {
                try
                {
                    session.DisposeWithReason(notifyPeers, reason);
                }
                catch
                {
                }
            }
        }

        if (keys.Count > 0)
        {
            UtilitySessionsChanged?.Invoke();
        }
    }

    private async Task HandleIncomingUtilityConnectAsync(IncomingConnectEventArgs args)
    {
        try
        {
            if (!EffectiveAllowRemoteControl)
            {
                await _signaling.SendConnectRejectAsync(args.SessionId, args.ClientDeviceId, "REMOTE_DISABLED",
                    "Host disabled remote control");
                return;
            }

            if (_utilitySessions.Count >= MaxConcurrentUtilitySessions)
            {
                await _signaling.SendConnectRejectAsync(args.SessionId, args.ClientDeviceId, "UTILITY_BUSY",
                    "Maximum concurrent background utility sessions reached");
                return;
            }

            bool relayOnly = _settings.Settings.RelayOnly || args.RelayOnly;
            var hostMode = _settings.Settings.ConnectionMode;
            bool hostRelayAllowed = hostMode is RemoteConnectionMode.Auto or RemoteConnectionMode.RelayOnly;
            if (args.RelayOnly && !hostRelayAllowed)
            {
                await _signaling.SendConnectRejectAsync(args.SessionId, args.ClientDeviceId, "RELAY_NOT_ALLOWED",
                    "Host connection method does not allow the Cloud Relay");
                return;
            }

            bool hostEncrypt = args.EncryptionRequired || _settings.Settings.EnableEncryption;
            if (args.EnableEncryption != hostEncrypt)
            {
                await _signaling.SendConnectRejectAsync(args.SessionId, args.ClientDeviceId, "ENCRYPTION_MISMATCH",
                    "Encryption setting mismatch between host and controller");
                return;
            }

            if (!args.SameAccountVerified && _settings.Settings.RequireApprovalDialog &&
                ConfirmIncomingConnectionAsync != null)
            {
                bool allowed = await ConfirmIncomingConnectionAsync(args);
                if (!allowed)
                {
                    await _signaling.SendConnectRejectAsync(args.SessionId, args.ClientDeviceId, "USER_DECLINED",
                        "Host user declined connection");
                    return;
                }
            }

            byte[] sessionToken = Convert.FromHexString(args.SessionId);
            if (sessionToken.Length != 16)
            {
                await _signaling.SendConnectRejectAsync(args.SessionId, args.ClientDeviceId, "BAD_TOKEN",
                    "Invalid session token");
                return;
            }

            using var hostEcdh = ECDiffieHellman.Create(ECCurve.NamedCurves.nistP256);
            byte[] hostPubBytes = hostEcdh.PublicKey.ExportSubjectPublicKeyInfo();
            byte[] challengeNonce = RandomNumberGenerator.GetBytes(16);
            byte[] clientPubBytes = Convert.FromBase64String(args.ClientPublicKeyBase64);

            var id = _settings.Identity;
            string primaryCode = args.SameAccountVerified && !string.IsNullOrWhiteSpace(args.SameAccountAuthSecret)
                ? args.SameAccountAuthSecret
                : id.TemporaryAccessCode;
            byte[] tempTag =
                ComputeAccessAuthTag(primaryCode, sessionToken, challengeNonce, clientPubBytes, hostPubBytes);
            bool hasFixed = id.UseFixedAccessCode && !string.IsNullOrWhiteSpace(id.FixedAccessCode);
            byte[] fixedTag = hasFixed
                ? ComputeAccessAuthTag(id.FixedAccessCode, sessionToken, challengeNonce, clientPubBytes, hostPubBytes)
                : new byte[32];

            byte[]? aesKey = null;
            IntPtr transport = IntPtr.Zero;
            CloudRelayTransport? hostRelay = null;
            bool handedOff = false;

            var authTcs =
                new TaskCompletionSource<ConnectAuthEventArgs>(TaskCreationOptions.RunContinuationsAsynchronously);
            var bridgeReadyTcs =
                new TaskCompletionSource<BridgeReadyEventArgs>(TaskCreationOptions.RunContinuationsAsynchronously);
            var relayFallbackTcs =
                new TaskCompletionSource<RelayFallbackEventArgs>(TaskCreationOptions.RunContinuationsAsynchronously);

            void OnAuth(ConnectAuthEventArgs a)
            {
                if (a.SessionId == args.SessionId) authTcs.TrySetResult(a);
            }

            void OnBridgeReady(BridgeReadyEventArgs br)
            {
                if (br.SessionId == args.SessionId) bridgeReadyTcs.TrySetResult(br);
            }

            void OnRelayFallback(RelayFallbackEventArgs rf)
            {
                if (rf.SessionId == args.SessionId &&
                    !string.Equals(rf.Channel, "audio", StringComparison.OrdinalIgnoreCase))
                {
                    relayFallbackTcs.TrySetResult(rf);
                }
            }

            _signaling.ConnectAuthReceived += OnAuth;
            _signaling.BridgeReadyReceived += OnBridgeReady;
            _signaling.RelayFallbackReceived += OnRelayFallback;

            try
            {
                await _signaling.SendConnectChallengeAsync(
                    args.SessionId,
                    args.ClientDeviceId,
                    Convert.ToBase64String(hostPubBytes),
                    Convert.ToBase64String(challengeNonce),
                    hostEncrypt,
                    webrtcSupported: false,
                    relayOnly: relayOnly);

                var (stunHost, stunPort) = relayOnly ? (null, (ushort)0) : GetStunEndpoint();
                if (!relayOnly && _settings.Settings.StunPortOverride <= 0 &&
                    !string.IsNullOrWhiteSpace(args.StunHost) && args.StunPort > 0)
                {
                    (stunHost, stunPort) = (args.StunHost, args.StunPort);
                }

                var preTransportTask = Task.Run(() => CreateSessionTransport(stunHost, stunPort));

                ConnectAuthEventArgs authMsg;
                using (var authTimeout = new CancellationTokenSource(TimeSpan.FromSeconds(15)))
                using (authTimeout.Token.Register(() => authTcs.TrySetCanceled()))
                {
                    try
                    {
                        authMsg = await authTcs.Task;
                    }
                    catch (OperationCanceledException)
                    {
                        return;
                    }
                }

                byte[] receivedTag;
                try
                {
                    receivedTag = Convert.FromBase64String(authMsg.AuthTagBase64);
                }
                catch
                {
                    await _signaling.SendConnectRejectAsync(args.SessionId, args.ClientDeviceId, "INVALID_ACCESS_CODE",
                        "Invalid remote access code");
                    return;
                }

                byte[] expectedTemp = tempTag;
                byte[] expectedFixed = fixedTag;
                if (authMsg.BoundAuth)
                {
                    aesKey = DeriveSessionAesKey(hostEcdh, clientPubBytes, sessionToken);
                    expectedTemp = BindSignalingAuthTag(aesKey, tempTag);
                    if (hasFixed) expectedFixed = BindSignalingAuthTag(aesKey, fixedTag);
                }

                bool tagMatched = receivedTag.Length == 32 &&
                                  (CryptographicOperations.FixedTimeEquals(receivedTag, expectedTemp) ||
                                   (hasFixed && CryptographicOperations.FixedTimeEquals(receivedTag, expectedFixed)));
                if (!tagMatched)
                {
                    await _signaling.SendConnectRejectAsync(args.SessionId, args.ClientDeviceId, "INVALID_ACCESS_CODE",
                        "Invalid remote access code");
                    return;
                }

                string localCandidatesJson;
                using (var probeTimeout = new CancellationTokenSource(GetEffectiveProbeTimeout()))
                {
                    (transport, localCandidatesJson) =
                        await CompleteTransportProbeAsync(preTransportTask, relayOnly, probeTimeout.Token);
                }

                if (transport == IntPtr.Zero)
                {
                    await _signaling.SendConnectRejectAsync(args.SessionId, args.ClientDeviceId, "TRANSPORT_ERROR",
                        "Host failed to bind UDP socket");
                    return;
                }

                if (!await _signaling.SendConnectAuthVerifiedAsync(
                        args.SessionId,
                        args.ClientDeviceId,
                        AppVersionInfo.Current,
                        relayOnly ? "[]" : localCandidatesJson,
                        "[]"))
                {
                    return;
                }

                BridgeReadyEventArgs bridge;
                using (var bridgeTimeout = new CancellationTokenSource(TimeSpan.FromSeconds(18)))
                using (bridgeTimeout.Token.Register(() => bridgeReadyTcs.TrySetCanceled()))
                {
                    try
                    {
                        bridge = await bridgeReadyTcs.Task;
                    }
                    catch (OperationCanceledException)
                    {
                        return;
                    }
                }

                aesKey ??= DeriveSessionAesKey(hostEcdh, clientPubBytes, sessionToken);
                NativeMethods.Osmium_SetNatPunchConservative(_settings.Settings.ConservativeNatPunch ? 1 : 0);
                NativeMethods.Osmium_SetTransportPunchHint(transport, bridge.PunchDelayMs,
                    bridge.SamePublicNetwork ? 1 : 0);
                NativeMethods.Osmium_SetTransportEncryption(transport, hostEncrypt ? 1 : 0);
                if (hostEncrypt)
                {
                    NativeMethods.Osmium_SetTransportKey(transport, aesKey);
                }

                int transportRoute = 0;
                var epSb = new StringBuilder(128);
                bool skipDirect = relayOnly || localCandidatesJson == "[]" ||
                                  string.IsNullOrWhiteSpace(bridge.CandidatesJson) ||
                                  bridge.CandidatesJson == "[]";

                async Task<bool> SwitchToRelayAsync()
                {
                    if (!hostRelayAllowed) return false;
                    try
                    {
                        if (string.IsNullOrWhiteSpace(bridge.RelayToken) && !relayFallbackTcs.Task.IsCompleted)
                        {
                            await _signaling.SendRelayFallbackAsync(args.SessionId);
                        }
                    }
                    catch
                    {
                    }

                    RelayFallbackEventArgs? allocation = null;
                    string rToken = bridge.RelayToken;
                    string rPath = string.IsNullOrWhiteSpace(bridge.RelayPath) ? "/relay" : bridge.RelayPath;
                    if (string.IsNullOrWhiteSpace(rToken))
                    {
                        try
                        {
                            var rf = allocation = await _signaling.WaitForRelayAllocationAsync(
                                relayFallbackTcs.Task, args.SessionId, "video", CancellationToken.None);
                            rToken = rf.RelayToken;
                            if (!string.IsNullOrWhiteSpace(rf.RelayPath)) rPath = rf.RelayPath;
                        }
                        catch
                        {
                        }
                    }

                    if (string.IsNullOrWhiteSpace(rToken)) return false;

                    hostRelay?.Dispose();
                    string sigNorm = SignalingClient.NormalizeServerUrl(_settings.Settings.SignalingServerUrl);
                    var relayUri = CloudRelayTransport.BuildRelayUri(sigNorm, rPath, args.SessionId, "host", rToken);
                    hostRelay = new CloudRelayTransport(transport, "Utility Relay", _log);
                    bool relayOk = await hostRelay.ConnectAndBindAsync(relayUri, sessionToken, 2,
                        GetEffectiveRelayConnectTimeoutMs(), CancellationToken.None, _signaling, allocation);
                    if (!relayOk)
                    {
                        hostRelay.Dispose();
                        hostRelay = null;
                        return false;
                    }

                    transportRoute = 4;
                    bool allowUpgrade = GetEffectiveRelayAutoUpgrade(relayOnly);
                    var (upgStunHost, upgStunPort) = allowUpgrade ? GetStunEndpoint() : (null, (ushort)0);
                    NativeMethods.Osmium_ConfigureTransportP2pUpgrade(
                        transport,
                        allowUpgrade ? 1 : 0,
                        upgStunHost,
                        upgStunPort,
                        GetEffectiveRelayUpgradeInitialDelayMs(),
                        GetEffectiveRelayUpgradeIntervalMs());
                    return true;
                }

                bool punched = false;
                if (!skipDirect)
                {
                    int maxAttempts = GetEffectiveP2pMaxAttempts();
                    int punchTimeoutMs = GetEffectiveP2pPunchTimeoutMs();
                    for (int attempt = 1; attempt <= maxAttempts; attempt++)
                    {
                        epSb.Clear();
                        int ok = NativeMethods.Osmium_ConnectPeerP2P(
                            transport,
                            sessionToken,
                            2,
                            bridge.CandidatesJson,
                            punchTimeoutMs,
                            out transportRoute,
                            epSb,
                            epSb.Capacity);
                        if (ok != 0)
                        {
                            punched = true;
                            break;
                        }

                        if (relayFallbackTcs.Task.IsCompleted) break;
                    }
                }

                bool connected = punched || await SwitchToRelayAsync();
                if (!connected) return;

                bool effectiveKcp = bridge.KcpEnabled && transportRoute != 4 && GetEffectiveKcpAllowed();
                NativeMethods.Osmium_SetTransportKcpEnabled(transport, effectiveKcp ? 1 : 0);

                int hostAuthTimeoutMs = transportRoute == 4
                    ? 12000
                    : (relayFallbackTcs.Task.IsCompleted ? 2500 : 5500);
                int authOk = NativeMethods.Osmium_WaitClientAuthHostEx(
                    transport,
                    tempTag,
                    fixedTag,
                    hasFixed ? 1 : 0,
                    hostAuthTimeoutMs,
                    out _,
                    out ushort clientReservedFlags);

                if (authOk != 1 && transportRoute != 4 && await SwitchToRelayAsync())
                {
                    effectiveKcp = false;
                    NativeMethods.Osmium_SetTransportKcpEnabled(transport, 0);
                    authOk = NativeMethods.Osmium_WaitClientAuthHostEx(
                        transport,
                        tempTag,
                        fixedTag,
                        hasFixed ? 1 : 0,
                        12000,
                        out _,
                        out clientReservedFlags);
                }

                if (authOk != 1)
                {
                    await _signaling.SendConnectRejectAsync(args.SessionId, args.ClientDeviceId, "INVALID_ACCESS_CODE",
                        "Tunnel access code verification failed");
                    return;
                }

                if ((clientReservedFlags & NativeMethods.AuthReservedAuxOnly) == 0)
                {
                    await _signaling.SendConnectRejectAsync(args.SessionId, args.ClientDeviceId, "AUX_FLAG_MISMATCH",
                        "Utility session requires AuxOnly authentication capability");
                    return;
                }

                if (_utilitySessions.Count >= MaxConcurrentUtilitySessions)
                {
                    await _signaling.SendConnectRejectAsync(args.SessionId, args.ClientDeviceId, "UTILITY_BUSY",
                        "Maximum concurrent background utility sessions reached");
                    return;
                }

                bool reliableUnderlying = transportRoute == 4 || effectiveKcp;
                string peerName = string.IsNullOrWhiteSpace(args.ClientName)
                    ? DeviceIdentity.FormatDeviceId(args.ClientDeviceId)
                    : args.ClientName;

                var utilitySession = new UtilityHostSession(
                    _signaling,
                    _log,
                    args.SessionId,
                    args.ClientDeviceId,
                    transport,
                    hostRelay,
                    transportRoute,
                    removedId =>
                    {
                        if (_utilitySessions.TryRemove(removedId, out _))
                        {
                            UtilitySessionsChanged?.Invoke();
                        }
                    });

                bool started = utilitySession.Start(
                    _settings.Settings,
                    hostEncrypt,
                    args.SameAccountVerified,
                    args.ViewOnlyRequested,
                    reliableUnderlying,
                    _settings.IsServiceHostMode,
                    peerName,
                    ConfirmPortMappingAsync,
                    ConfirmShellAsync);

                if (!started)
                {
                    utilitySession.DisposeWithReason(notifyPeer: false, reason: null);
                    return;
                }

                handedOff = true;
                _utilitySessions[args.SessionId] = utilitySession;
                UtilitySessionsChanged?.Invoke();
                _log.Info(
                    $"Started headless Aux-Only utility session {args.SessionId} for {args.ClientDeviceId} (route={transportRoute}, active={_utilitySessions.Count})");
            }
            finally
            {
                if (aesKey != null) CryptographicOperations.ZeroMemory(aesKey);
                _signaling.ConnectAuthReceived -= OnAuth;
                _signaling.BridgeReadyReceived -= OnBridgeReady;
                _signaling.RelayFallbackReceived -= OnRelayFallback;
                if (!handedOff)
                {
                    hostRelay?.Dispose();
                    if (transport != IntPtr.Zero)
                    {
                        NativeMethods.Osmium_CloseTransport(transport);
                        NativeMethods.Osmium_DestroyTransport(transport);
                    }
                }
            }
        }
        catch (Exception ex)
        {
            _log.Error($"HandleIncomingUtilityConnectAsync failed for {args.SessionId}: {ex.Message}");
        }
    }

    public async Task<(bool Ok, string ErrorMessage, ClientAuxSessionHandle? Session)> ConnectUtilitySessionAsync(
        string targetDeviceId,
        string? accessCode,
        CancellationToken ct,
        bool sameAccountConnect = false)
    {
        string normalizedTarget = DeviceIdentity.NormalizeDeviceId(targetDeviceId);
        if (string.IsNullOrEmpty(normalizedTarget))
        {
            return (false, "Invalid target device ID", null);
        }

        if (!_signaling.IsConnected)
        {
            return (false, "Not connected to signaling server", null);
        }

        byte[] sessionToken = RandomNumberGenerator.GetBytes(16);
        string sessionId = Convert.ToHexString(sessionToken).ToLowerInvariant();
        var s = _settings.Settings;
        bool clientEncrypt = s.EnableEncryption;
        var connectionMode = s.ConnectionMode;
        bool relayOnly = s.RelayOnly || connectionMode == RemoteConnectionMode.RelayOnly;
        bool relayFallbackAllowed = connectionMode is RemoteConnectionMode.Auto or RemoteConnectionMode.RelayOnly;
        bool punchEnabled = connectionMode != RemoteConnectionMode.DirectOnly;

        using var clientEcdh = ECDiffieHellman.Create(ECCurve.NamedCurves.nistP256);
        byte[] clientPubBytes = clientEcdh.PublicKey.ExportSubjectPublicKeyInfo();
        string clientPubB64 = Convert.ToBase64String(clientPubBytes);

        var challengeTcs =
            new TaskCompletionSource<ConnectChallengeEventArgs>(TaskCreationOptions.RunContinuationsAsynchronously);
        var rejectTcs =
            new TaskCompletionSource<ConnectRejectEventArgs>(TaskCreationOptions.RunContinuationsAsynchronously);
        var bridgeReadyTcs =
            new TaskCompletionSource<BridgeReadyEventArgs>(TaskCreationOptions.RunContinuationsAsynchronously);
        var relayFallbackTcs =
            new TaskCompletionSource<RelayFallbackEventArgs>(TaskCreationOptions.RunContinuationsAsynchronously);

        void OnChallenge(ConnectChallengeEventArgs c)
        {
            if (c.SessionId == sessionId) challengeTcs.TrySetResult(c);
        }

        void OnReject(ConnectRejectEventArgs r)
        {
            if (r.SessionId == sessionId) rejectTcs.TrySetResult(r);
        }

        void OnBridgeReady(BridgeReadyEventArgs b)
        {
            if (b.SessionId == sessionId) bridgeReadyTcs.TrySetResult(b);
        }

        void OnRelayFallback(RelayFallbackEventArgs rf)
        {
            if (rf.SessionId == sessionId &&
                !string.Equals(rf.Channel, "audio", StringComparison.OrdinalIgnoreCase))
            {
                relayFallbackTcs.TrySetResult(rf);
            }
        }

        _signaling.ConnectChallengeReceived += OnChallenge;
        _signaling.ConnectRejectReceived += OnReject;
        _signaling.BridgeReadyReceived += OnBridgeReady;
        _signaling.RelayFallbackReceived += OnRelayFallback;

        IntPtr transport = IntPtr.Zero;
        CloudRelayTransport? clientRelay = null;
        byte[]? aesKey = null;
        byte[]? authTag = null;
        bool handedOff = false;
        bool bridgeReadyReached = false;

        try
        {
            var (stunHost, stunPort) = relayOnly ? (null, (ushort)0) : GetStunEndpoint();
            var preTransportTask = Task.Run(() => CreateSessionTransport(stunHost, stunPort), ct);

            await _signaling.SendConnectRequestAsync(
                sessionId,
                normalizedTarget,
                clientPubB64,
                "[]",
                clientEncrypt,
                _account.CurrentLtoken,
                sameAccountConnect,
                viewOnly: false,
                relayOnly: relayOnly,
                auxOnly: true);

            ConnectChallengeEventArgs challenge;
            using (var challengeTimeout = CancellationTokenSource.CreateLinkedTokenSource(ct))
            {
                challengeTimeout.CancelAfter(TimeSpan.FromSeconds(18));
                using var reg = challengeTimeout.Token.Register(() => challengeTcs.TrySetCanceled(challengeTimeout.Token));
                var finished = await Task.WhenAny(challengeTcs.Task, rejectTcs.Task);
                if (finished == rejectTcs.Task)
                {
                    var rej = await rejectTcs.Task;
                    return (false, string.IsNullOrWhiteSpace(rej.Reason) ? rej.Code : rej.Reason, null);
                }

                challenge = await challengeTcs.Task;
            }

            relayOnly |= challenge.RelayOnly;
            byte[] hostPubBytes = Convert.FromBase64String(challenge.HostPublicKeyBase64);
            byte[] challengeNonce = Convert.FromBase64String(challenge.HostChallengeNonceBase64);
            string effectiveCode = !string.IsNullOrWhiteSpace(challenge.SameAccountAuthSecret)
                ? challenge.SameAccountAuthSecret
                : (accessCode ?? string.Empty);

            aesKey = DeriveSessionAesKey(clientEcdh, hostPubBytes, sessionToken);
            authTag = ComputeAccessAuthTag(effectiveCode, sessionToken, challengeNonce, clientPubBytes, hostPubBytes);

            string localCandidatesJson;
            using (var probeTimeout = CancellationTokenSource.CreateLinkedTokenSource(ct))
            {
                probeTimeout.CancelAfter(GetEffectiveProbeTimeout());
                (transport, localCandidatesJson) =
                    await CompleteTransportProbeAsync(preTransportTask, relayOnly, probeTimeout.Token, ct);
            }

            if (transport == IntPtr.Zero)
            {
                return (false, "Failed to bind local UDP transport", null);
            }

            string advertisedCandidates = punchEnabled ? localCandidatesJson : StripPunchCandidates(localCandidatesJson);
            if (!await _signaling.SendConnectAuthAsync(
                    sessionId,
                    normalizedTarget,
                    Convert.ToBase64String(challenge.BoundAuth ? BindSignalingAuthTag(aesKey, authTag) : authTag),
                    relayOnly ? "[]" : advertisedCandidates,
                    "[]",
                    ct))
            {
                return (false, "Signaling disconnected during authentication", null);
            }

            BridgeReadyEventArgs bridge;
            using (var bridgeTimeout = CancellationTokenSource.CreateLinkedTokenSource(ct))
            {
                bridgeTimeout.CancelAfter(TimeSpan.FromSeconds(18));
                using var reg = bridgeTimeout.Token.Register(() => bridgeReadyTcs.TrySetCanceled(bridgeTimeout.Token));
                var finished = await Task.WhenAny(bridgeReadyTcs.Task, rejectTcs.Task);
                if (finished == rejectTcs.Task)
                {
                    var rej = await rejectTcs.Task;
                    return (false, string.IsNullOrWhiteSpace(rej.Reason) ? rej.Code : rej.Reason, null);
                }

                bridge = await bridgeReadyTcs.Task;
                bridgeReadyReached = true;
            }

            NativeMethods.Osmium_SetNatPunchConservative(s.ConservativeNatPunch ? 1 : 0);
            NativeMethods.Osmium_SetTransportPunchHint(transport, bridge.PunchDelayMs,
                bridge.SamePublicNetwork ? 1 : 0);
            NativeMethods.Osmium_SetTransportEncryption(transport, clientEncrypt ? 1 : 0);
            if (clientEncrypt)
            {
                NativeMethods.Osmium_SetTransportKey(transport, aesKey);
            }

            string peerCandidatesJson = punchEnabled ? bridge.CandidatesJson : StripPunchCandidates(bridge.CandidatesJson);
            int transportRoute = 0;
            var epSb = new StringBuilder(128);
            bool skipDirect = relayOnly || advertisedCandidates == "[]" ||
                              string.IsNullOrWhiteSpace(peerCandidatesJson) || peerCandidatesJson == "[]";

            async Task<bool> SwitchToRelayAsync()
            {
                if (!relayFallbackAllowed) return false;
                try
                {
                    if (string.IsNullOrWhiteSpace(bridge.RelayToken) && !relayFallbackTcs.Task.IsCompleted)
                    {
                        await _signaling.SendRelayFallbackAsync(sessionId);
                    }
                }
                catch
                {
                }

                RelayFallbackEventArgs? allocation = null;
                string rToken = bridge.RelayToken;
                string rPath = string.IsNullOrWhiteSpace(bridge.RelayPath) ? "/relay" : bridge.RelayPath;
                if (string.IsNullOrWhiteSpace(rToken))
                {
                    try
                    {
                        var rf = allocation = await _signaling.WaitForRelayAllocationAsync(
                            relayFallbackTcs.Task, sessionId, "video", ct);
                        rToken = rf.RelayToken;
                        if (!string.IsNullOrWhiteSpace(rf.RelayPath)) rPath = rf.RelayPath;
                    }
                    catch
                    {
                    }
                }

                if (string.IsNullOrWhiteSpace(rToken)) return false;
                clientRelay?.Dispose();
                string sigNorm = SignalingClient.NormalizeServerUrl(s.SignalingServerUrl);
                var relayUri = CloudRelayTransport.BuildRelayUri(sigNorm, rPath, sessionId, "client", rToken);
                clientRelay = new CloudRelayTransport(transport, "Utility Relay", _log);
                bool relayOk = await clientRelay.ConnectAndBindAsync(relayUri, sessionToken, 1,
                    GetEffectiveRelayConnectTimeoutMs(), ct, _signaling, allocation);
                if (!relayOk)
                {
                    clientRelay.Dispose();
                    clientRelay = null;
                    return false;
                }

                transportRoute = 4;
                return true;
            }

            bool punched = false;
            if (!skipDirect)
            {
                int maxAttempts = GetEffectiveP2pMaxAttempts();
                int punchTimeoutMs = GetEffectiveP2pPunchTimeoutMs();
                for (int attempt = 1; attempt <= maxAttempts; attempt++)
                {
                    ct.ThrowIfCancellationRequested();
                    epSb.Clear();
                    int ok = await Task.Run(() => NativeMethods.Osmium_ConnectPeerP2P(
                        transport,
                        sessionToken,
                        1,
                        peerCandidatesJson,
                        punchTimeoutMs,
                        out transportRoute,
                        epSb,
                        epSb.Capacity), ct);
                    if (ok != 0)
                    {
                        punched = true;
                        break;
                    }

                    if (relayFallbackTcs.Task.IsCompleted) break;
                }
            }

            bool connected = punched || await SwitchToRelayAsync();
            if (!connected)
            {
                return (false, "Failed to establish utility transport", null);
            }

            bool effectiveKcp = bridge.KcpEnabled && transportRoute != 4 && GetEffectiveKcpAllowed();
            NativeMethods.Osmium_SetTransportKcpEnabled(transport, effectiveKcp ? 1 : 0);

            var dummyCfg = new OsmiumClientConfig();
            ushort peerReservedFlags = 0;
            ushort requestedFlags = NativeMethods.LocalAuthReservedCaps;
            int authTimeoutMs = transportRoute == 4 ? 10000 : 5000;
            int authRes = await Task.Run(() =>
            {
                int r = NativeMethods.Osmium_AuthenticateClientEx(
                    transport, authTag, in dummyCfg, requestedFlags, authTimeoutMs, out ushort flags);
                peerReservedFlags = flags;
                return r;
            }, ct);

            if (authRes == 0 && transportRoute != 4 && relayFallbackAllowed && await SwitchToRelayAsync())
            {
                effectiveKcp = false;
                NativeMethods.Osmium_SetTransportKcpEnabled(transport, 0);
                authRes = await Task.Run(() =>
                {
                    int r = NativeMethods.Osmium_AuthenticateClientEx(
                        transport, authTag, in dummyCfg, requestedFlags, 10000, out ushort flags);
                    peerReservedFlags = flags;
                    return r;
                }, ct);
            }

            if (authRes == -1) return (false, "Incorrect access code", null);
            if (authRes != 1) return (false, "Utility authentication timed out", null);

            // Fast-fail if the remote host is an older v1.3.0 build that does not support headless Aux-Only sessions.
            if ((peerReservedFlags & NativeMethods.AuthReservedAuxOnly) == 0)
            {
                await _signaling.SendSessionEndAsync(sessionId, normalizedTarget, PeerUpgradeRequiredErrorCode,
                    role: "client", failed: true);
                bridgeReadyReached = false;
                return (false, PeerUpgradeRequiredErrorCode, null);
            }

            bool reliableUnderlying = transportRoute == 4 || effectiveKcp;
            IntPtr auxHandle = IntPtr.Zero;
            var handleLock = new object();
            int disposedFlag = 0;
            int currentRoute = transportRoute;
            ClientAuxSessionHandle? sessionHandle = null;

            var auxChannel = new AuxTransferChannel(
                isController: true,
                sendRaw: (data, len) =>
                {
                    IntPtr h;
                    lock (handleLock) h = auxHandle;
                    if (h == IntPtr.Zero || Volatile.Read(ref disposedFlag) != 0) return false;
                    return NativeMethods.Osmium_AuxSendAuxData(h, data, len) != 0;
                },
                log: _log,
                reliableUnderlyingTransport: reliableUnderlying);

            int ResolveRoute()
            {
                IntPtr h;
                lock (handleLock) h = auxHandle;
                if (h != IntPtr.Zero)
                {
                    int r = NativeMethods.Osmium_AuxGetTransportRoute(h);
                    if (r > 0) Volatile.Write(ref currentRoute, r);
                }

                return Volatile.Read(ref currentRoute);
            }

            auxChannel.SendUdpTunnel = (data, len) =>
            {
                IntPtr h;
                lock (handleLock) h = auxHandle;
                if (h == IntPtr.Zero || Volatile.Read(ref disposedFlag) != 0) return false;
                return NativeMethods.Osmium_AuxSendUdpTunnelData(h, data, len) != 0;
            };
            auxChannel.GetTransportRoute = ResolveRoute;

            var workspace = new FileWorkspace(
                auxChannel,
                direct: () => ResolveRoute() is >= 1 and <= 3,
                canReceive: () => true,
                canSend: () => true);

            var portMapping = new PortMappingClient(auxChannel)
            {
                PeerSupportsUdpTunnel = (peerReservedFlags & NativeMethods.AuthReservedUdpTunnel) != 0
            };

            OsmiumAuxDataDelegate auxDataDelegate = (ptr, len) =>
            {
                if (ptr == IntPtr.Zero || len <= 0 || Volatile.Read(ref disposedFlag) != 0) return;
                byte[] copy = new byte[len];
                Marshal.Copy(ptr, copy, 0, len);
                auxChannel.HandleIncomingPacket(copy);
            };
            OsmiumUdpTunnelDataDelegate udpDelegate = (ptr, len) =>
            {
                if (ptr == IntPtr.Zero || len <= 0 || Volatile.Read(ref disposedFlag) != 0) return;
                byte[] copy = new byte[len];
                Marshal.Copy(ptr, copy, 0, len);
                auxChannel.HandleIncomingUdpTunnelPacket(copy);
            };
            OsmiumAuxSessionEndedDelegate endedDelegate = (code, msg) =>
            {
                string reason = string.IsNullOrWhiteSpace(msg) ? $"Ended ({code})" : msg;
                sessionHandle?.NotifyEnded(reason);
                _ = Task.Run(() => sessionHandle?.DisposeWithReason(null));
            };

            var callbacks = new OsmiumAuxSessionCallbacks
            {
                OnAuxData = Marshal.GetFunctionPointerForDelegate(auxDataDelegate),
                OnUdpTunnelData = Marshal.GetFunctionPointerForDelegate(udpDelegate),
                OnEnded = Marshal.GetFunctionPointerForDelegate(endedDelegate),
                OnLog = IntPtr.Zero
            };

            if (NativeMethods.Osmium_StartAuxSession(transport, isHost: 0, in callbacks, out IntPtr startedHandle) == 0)
            {
                portMapping.Dispose();
                workspace.Dispose();
                auxChannel.Dispose();
                return (false, "Failed to start native utility session", null);
            }

            lock (handleLock) auxHandle = startedHandle;

            IntPtr ownedTransport = transport;
            CloudRelayTransport? ownedRelay = clientRelay;
            // Capture delegates inside closure so GC keeps them pinned until disposal completes.
            sessionHandle = new ClientAuxSessionHandle(reason =>
            {
                if (Interlocked.Exchange(ref disposedFlag, 1) != 0) return;
                IntPtr h;
                lock (handleLock)
                {
                    h = auxHandle;
                    auxHandle = IntPtr.Zero;
                }

                try { portMapping.Dispose(); } catch { }
                try { workspace.Dispose(); } catch { }
                try { auxChannel.Dispose(); } catch { }
                try
                {
                    if (h != IntPtr.Zero) NativeMethods.Osmium_StopAuxSession(h, reason);
                }
                catch { }
                try { ownedRelay?.Dispose(); } catch { }
                try
                {
                    if (ownedTransport != IntPtr.Zero)
                    {
                        NativeMethods.Osmium_CloseTransport(ownedTransport);
                        NativeMethods.Osmium_DestroyTransport(ownedTransport);
                    }
                }
                catch { }
                _ = Task.Run(() => _signaling.SendSessionEndAsync(
                    sessionId, normalizedTarget, reason ?? "utility_client_closed", role: "client", failed: false));

                GC.KeepAlive(auxDataDelegate);
                GC.KeepAlive(udpDelegate);
                GC.KeepAlive(endedDelegate);
            })
            {
                SessionId = sessionId,
                TargetDeviceId = normalizedTarget,
                AuxChannel = auxChannel,
                Workspace = workspace,
                PortMapping = portMapping,
                PeerSupportsUdpTunnel = (peerReservedFlags & NativeMethods.AuthReservedUdpTunnel) != 0,
                IsHeadlessAuxOnly = true,
                GetTransportRoute = ResolveRoute
            };

            auxChannel.SendFeatureConfig(new AuxFeatureConfig(
                SharedClipboardEnabled: false,
                FileTransferEnabled: true,
                FileTransferDirection: FileTransferDirection.Bidirectional,
                MaxFileTransferMb: 4096,
                MaxClipboardMb: 16));

            handedOff = true;
            return (true, string.Empty, sessionHandle);
        }
        catch (OperationCanceledException)
        {
            return (false, "Connection cancelled", null);
        }
        catch (Exception ex)
        {
            _log.Error($"ConnectUtilitySessionAsync failed for {normalizedTarget}: {ex.Message}");
            return (false, ex.Message, null);
        }
        finally
        {
            if (aesKey != null) CryptographicOperations.ZeroMemory(aesKey);
            if (authTag != null) CryptographicOperations.ZeroMemory(authTag);
            _signaling.ConnectChallengeReceived -= OnChallenge;
            _signaling.ConnectRejectReceived -= OnReject;
            _signaling.BridgeReadyReceived -= OnBridgeReady;
            _signaling.RelayFallbackReceived -= OnRelayFallback;
            if (!handedOff)
            {
                if (bridgeReadyReached)
                {
                    _ = Task.Run(() => _signaling.SendSessionEndAsync(
                        sessionId, normalizedTarget, "utility_connect_failed", role: "client", failed: true));
                }

                clientRelay?.Dispose();
                if (transport != IntPtr.Zero)
                {
                    NativeMethods.Osmium_CloseTransport(transport);
                    NativeMethods.Osmium_DestroyTransport(transport);
                }
            }
        }
    }
}
