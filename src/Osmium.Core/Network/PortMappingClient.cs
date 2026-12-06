using System.Buffers.Binary;
using System.Collections.Concurrent;
using System.Net;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Text;
using Command = Osmium.Core.Network.PortMappingWire.Command;

namespace Osmium.Core.Network;

public enum PortMappingProtocol
{
    Tcp = 0,
    Udp = 1
}

public sealed record PortMappingRule(
    Guid Id,
    string DeviceId,
    string Name,
    int LocalPort,
    string TargetAddress,
    int TargetPort,
    PortMappingProtocol Protocol = PortMappingProtocol.Tcp,
    string BindAddress = "127.0.0.1",
    bool AutoStart = false,
    string OpenScheme = "")
{
    public bool IsWildcardBind =>
        string.Equals(BindAddress?.Trim(), "0.0.0.0", StringComparison.Ordinal) ||
        string.Equals(BindAddress?.Trim(), "::", StringComparison.Ordinal);
}

public enum PortMappingError
{
    None,
    InvalidAddress,
    SessionEnded,
    RuleInUse,
    ShellUnavailable,
    MappingUnavailable,
    ShellDenied,
    ShellBusy,
    MappingDenied,
    MappingBusy,
    MappingClosed,
    LocalPortInUse,
    LocalListenFailed,
    ApprovalTimeout,
    UdpUnsupportedByPeer,
}

public sealed class PortMappingClient : IDisposable
{
    internal const int MaxUdpFlowsPerRule = 256;
    internal const long UdpFlowIdleTimeoutMs = 60_000;

    private sealed class Mapping
    {
        internal readonly PortMappingRule Rule;
        internal readonly uint Id;
        internal readonly TcpListener? Listener;
        internal readonly UdpClient? UdpListener;
        internal readonly CancellationTokenSource Stop;
        internal readonly TaskCompletionSource<int> Approval = new(TaskCreationOptions.RunContinuationsAsynchronously);
        internal readonly bool Shell;
        internal readonly ConcurrentDictionary<string, (uint FlowId, IPEndPoint EndPoint, long LastActiveMs)> UdpFlowsByPeer = new();
        internal readonly ConcurrentDictionary<uint, (string PeerKey, IPEndPoint EndPoint)> UdpFlowsById = new();
        internal int NextUdpFlowId;
        internal volatile bool Listening;

        internal Mapping(PortMappingRule rule, uint id, CancellationToken lifetime, CancellationToken caller, bool shell)
        {
            Rule = rule;
            Id = id;
            Shell = shell;
            Stop = CancellationTokenSource.CreateLinkedTokenSource(lifetime, caller);
            IPAddress bindIp = ResolveBindAddress(rule.BindAddress);
            if (rule.Protocol == PortMappingProtocol.Udp)
            {
                UdpListener = null; // Bound only after host acks RegisterUdpRule
            }
            else
            {
                Listener = new TcpListener(bindIp, rule.LocalPort);
            }
        }

        internal UdpClient? BoundUdp { get; set; }
    }

    private sealed class Connection(Mapping mapping, TcpClient socket)
    {
        internal readonly Mapping Mapping = mapping;
        internal readonly TcpClient Socket = socket;
        internal readonly TaskCompletionSource<bool> Ready = new(TaskCreationOptions.RunContinuationsAsynchronously);
        internal readonly TaskCompletionSource<bool> RemoteEnd = new(TaskCreationOptions.RunContinuationsAsynchronously);
    }

    private readonly AuxTransferChannel _channel;
    private readonly CancellationTokenSource _stop = new();
    private readonly ConcurrentDictionary<Guid, Mapping> _mappings = new();
    private readonly ConcurrentDictionary<uint, Connection> _connections = new();
    private readonly SemaphoreSlim _connectionSlots = new(16, 16);
    private readonly Timer _udpGcTimer;
    private int _nextId;
    private int _disposed;

    public bool PeerSupportsUdpTunnel { get; set; } = true;

    public event Action<IReadOnlyList<PortMappingRule>>? WildcardRulesStoppedByNetworkChange;
    public event Action<string>? UdpOversizeDropped;

    public PortMappingClient(AuxTransferChannel channel)
    {
        _channel = channel;
        channel.PortPacketReceived = ReceiveAsync;
        channel.UdpTunnelReceived = HandleIncomingUdpTunnel;
        _udpGcTimer = new Timer(_ => PurgeIdleUdpFlows(), null, 15_000, 15_000);
        try
        {
            NetworkChange.NetworkAddressChanged += OnNetworkAddressChanged;
        }
        catch
        {
        }
    }

    private void OnNetworkAddressChanged(object? sender, EventArgs e)
    {
        StopAllWildcardBindings();
    }

    /// D3 Safety Rule: immediately stop every active `0.0.0.0` (LAN-shared) rule on
    /// network/Wi-Fi change while keeping loopback (`127.0.0.1`) rules alive.
    public IReadOnlyList<PortMappingRule> StopAllWildcardBindings()
    {
        var stopped = new List<PortMappingRule>();
        foreach (var mapping in _mappings.Values.ToArray())
        {
            if (mapping.Rule.IsWildcardBind)
            {
                stopped.Add(mapping.Rule);
                Stop(mapping, notifyPeer: true);
            }
        }

        if (stopped.Count > 0)
        {
            WildcardRulesStoppedByNetworkChange?.Invoke(stopped);
        }

        return stopped;
    }

    public bool IsEnabled(Guid rule) =>
        _mappings.TryGetValue(rule, out var mapping) && mapping.Listening;

    public bool IsPending(Guid rule) =>
        _mappings.TryGetValue(rule, out var mapping) && !mapping.Listening;

    public int ActiveRuleCount => _mappings.Values.Count(m => m.Listening);

    public static bool IsTargetAddress(string value) =>
        !string.IsNullOrWhiteSpace(value) && value.Length <= 253 && (IPAddress.TryParse(value, out _) ||
        Uri.CheckHostName(value) == UriHostNameType.Dns);

    internal static IPAddress ResolveBindAddress(string? bindAddress)
    {
        if (string.IsNullOrWhiteSpace(bindAddress)) return IPAddress.Loopback;
        string trimmed = bindAddress.Trim();
        if (string.Equals(trimmed, "0.0.0.0", StringComparison.Ordinal)) return IPAddress.Any;
        return IPAddress.TryParse(trimmed, out var ip) ? ip : IPAddress.Loopback;
    }

    public async Task<PortMappingError> StartAsync(PortMappingRule rule)
    {
        if (rule.LocalPort is < 1 or > 65535 || rule.TargetPort is < 1 or > 65535 ||
            !IsTargetAddress(rule.TargetAddress))
            return PortMappingError.InvalidAddress;

        if (rule.Protocol == PortMappingProtocol.Udp)
        {
            if (!PeerSupportsUdpTunnel) return PortMappingError.UdpUnsupportedByPeer;
            return await StartUdpAsync(rule).ConfigureAwait(false);
        }

        return await StartAsync(rule, shell: false, CancellationToken.None).ConfigureAwait(false);
    }

    public async Task<(Guid Id, int Port, PortMappingError Error)> StartShellAsync(CancellationToken caller)
    {
        var rule = new PortMappingRule(Guid.NewGuid(), "", "", 0, "127.0.0.1", 22);
        PortMappingError error = await StartAsync(rule, shell: true, caller).ConfigureAwait(false);
        if (error != PortMappingError.None) return (rule.Id, 0, error);
        if (_mappings.TryGetValue(rule.Id, out var mapping) &&
            mapping.Listener?.LocalEndpoint is IPEndPoint endpoint && endpoint.Port != 0)
            return (rule.Id, endpoint.Port, PortMappingError.None);
        return (rule.Id, 0, PortMappingError.SessionEnded);
    }

    private async Task<PortMappingError> StartUdpAsync(PortMappingRule rule)
    {
        if (_stop.IsCancellationRequested) return PortMappingError.SessionEnded;
        uint rawId = AllocateUdpRuleId();
        var mapping = new Mapping(rule, rawId, _stop.Token, CancellationToken.None, shell: false);
        CancellationToken cancellation = mapping.Stop.Token;
        if (!_mappings.TryAdd(rule.Id, mapping))
        {
            mapping.Stop.Dispose();
            return PortMappingError.RuleInUse;
        }

        try
        {
            var address = Encoding.UTF8.GetBytes(rule.TargetAddress);
            var target = new byte[2 + address.Length];
            BinaryPrimitives.WriteUInt16LittleEndian(target, (ushort)rule.TargetPort);
            address.CopyTo(target, 2);

            if (!await SendAsync(Command.RegisterUdpRule, mapping.Id, target, cancellation).ConfigureAwait(false))
                return PortMappingError.MappingUnavailable;

            int ack = await mapping.Approval.Task.WaitAsync(TimeSpan.FromSeconds(15), cancellation)
                .ConfigureAwait(false);
            if (ack != 0)
            {
                return ack switch
                {
                    1 => PortMappingError.MappingDenied,
                    3 => PortMappingError.InvalidAddress,
                    4 => PortMappingError.UdpUnsupportedByPeer,
                    _ => PortMappingError.MappingBusy
                };
            }

            cancellation.ThrowIfCancellationRequested();
            IPAddress bindIp = ResolveBindAddress(rule.BindAddress);
            var udp = new UdpClient(new IPEndPoint(bindIp, rule.LocalPort));
            mapping.BoundUdp = udp;
            mapping.Listening = true;
            _ = AcceptUdpLoopAsync(mapping, udp, cancellation);
            return PortMappingError.None;
        }
        catch (SocketException ex)
        {
            return ex.SocketErrorCode == SocketError.AddressAlreadyInUse
                ? PortMappingError.LocalPortInUse : PortMappingError.LocalListenFailed;
        }
        catch (TimeoutException)
        {
            return PortMappingError.ApprovalTimeout;
        }
        catch (OperationCanceledException)
        {
            return PortMappingError.MappingClosed;
        }
        finally
        {
            if (!mapping.Listening) Stop(mapping, notifyPeer: true);
        }
    }

    private async Task AcceptUdpLoopAsync(Mapping mapping, UdpClient udp, CancellationToken cancellation)
    {
        long lastOversizeWarnMs = 0;
        try
        {
            while (!cancellation.IsCancellationRequested)
            {
                var res = await udp.ReceiveAsync(cancellation).ConfigureAwait(false);
                string peerKey = res.RemoteEndPoint.ToString();
                long now = Environment.TickCount64;
                uint flowId;
                if (mapping.UdpFlowsByPeer.TryGetValue(peerKey, out var existing))
                {
                    flowId = existing.FlowId;
                    mapping.UdpFlowsByPeer[peerKey] = (flowId, res.RemoteEndPoint, now);
                }
                else
                {
                    if (mapping.UdpFlowsByPeer.Count >= MaxUdpFlowsPerRule)
                    {
                        EvictOldestLocalUdpFlow(mapping);
                    }

                    flowId = unchecked((uint)Interlocked.Increment(ref mapping.NextUdpFlowId));
                    if (flowId == 0) flowId = unchecked((uint)Interlocked.Increment(ref mapping.NextUdpFlowId));
                    mapping.UdpFlowsByPeer[peerKey] = (flowId, res.RemoteEndPoint, now);
                    mapping.UdpFlowsById[flowId] = (peerKey, res.RemoteEndPoint);
                }

                int route = _channel.GetTransportRoute?.Invoke() ?? 0;
                if (UdpTunnelCodec.TryEncode((ushort)mapping.Id, flowId, 0, res.Buffer, route, out byte[] frame))
                {
                    _channel.SendUdpTunnel?.Invoke(frame, frame.Length);
                }
                else if (now - lastOversizeWarnMs >= 5000)
                {
                    lastOversizeWarnMs = now;
                    UdpOversizeDropped?.Invoke(
                        $"Dropped oversized UDP datagram ({res.Buffer.Length}B > {UdpTunnelCodec.MaxPayloadForRoute(route)}B MTU cap)");
                }
            }
        }
        catch (OperationCanceledException) { }
        catch (SocketException) { }
        catch (ObjectDisposedException) { }
        finally
        {
            Stop(mapping, notifyPeer: true);
        }
    }

    private void HandleIncomingUdpTunnel(byte[] frame)
    {
        if (_stop.IsCancellationRequested) return;
        if (!UdpTunnelCodec.TryDecode(frame, out ushort ruleId, out uint flowId, out _, out var payload)) return;
        var mapping = _mappings.Values.FirstOrDefault(m =>
            m.Rule.Protocol == PortMappingProtocol.Udp && m.Id == ruleId && m.Listening);
        if (mapping?.BoundUdp == null) return;
        if (!mapping.UdpFlowsById.TryGetValue(flowId, out var flow)) return;

        try
        {
            byte[] datagram = payload.ToArray();
            mapping.BoundUdp.Send(datagram, datagram.Length, flow.EndPoint);
            mapping.UdpFlowsByPeer[flow.PeerKey] = (flowId, flow.EndPoint, Environment.TickCount64);
        }
        catch
        {
        }
    }

    private static void EvictOldestLocalUdpFlow(Mapping mapping)
    {
        string? oldestPeer = null;
        uint oldestId = 0;
        long oldestTick = long.MaxValue;
        foreach (var kv in mapping.UdpFlowsByPeer)
        {
            if (kv.Value.LastActiveMs < oldestTick)
            {
                oldestTick = kv.Value.LastActiveMs;
                oldestPeer = kv.Key;
                oldestId = kv.Value.FlowId;
            }
        }

        if (oldestPeer != null)
        {
            mapping.UdpFlowsByPeer.TryRemove(oldestPeer, out _);
            mapping.UdpFlowsById.TryRemove(oldestId, out _);
        }
    }

    private void PurgeIdleUdpFlows()
    {
        if (Volatile.Read(ref _disposed) != 0) return;
        long now = Environment.TickCount64;
        foreach (var mapping in _mappings.Values)
        {
            if (mapping.Rule.Protocol != PortMappingProtocol.Udp) continue;
            foreach (var kv in mapping.UdpFlowsByPeer)
            {
                if (now - kv.Value.LastActiveMs >= UdpFlowIdleTimeoutMs &&
                    mapping.UdpFlowsByPeer.TryRemove(kv.Key, out var removed))
                {
                    mapping.UdpFlowsById.TryRemove(removed.FlowId, out _);
                }
            }
        }
    }

    private async Task<PortMappingError> StartAsync(PortMappingRule rule, bool shell, CancellationToken caller)
    {
        if (_stop.IsCancellationRequested) return PortMappingError.SessionEnded;
        var mapping = new Mapping(rule, NextId(), _stop.Token, caller, shell);
        CancellationToken cancellation = mapping.Stop.Token;
        if (!_mappings.TryAdd(rule.Id, mapping))
        {
            mapping.Stop.Dispose();
            return PortMappingError.RuleInUse;
        }

        try
        {
            var address = Encoding.UTF8.GetBytes(rule.TargetAddress);
            var target = new byte[2 + address.Length];
            BinaryPrimitives.WriteUInt16LittleEndian(target, (ushort)rule.TargetPort);
            address.CopyTo(target, 2);
            var command = shell ? Command.AllowShell : Command.Allow;
            if (!await SendAsync(command, mapping.Id, shell ? ReadOnlyMemory<byte>.Empty : target, cancellation).ConfigureAwait(false))
                return shell ? PortMappingError.ShellUnavailable : PortMappingError.MappingUnavailable;

            int approval = await mapping.Approval.Task.WaitAsync(TimeSpan.FromSeconds(60), cancellation)
                .ConfigureAwait(false);
            if (approval != 0)
                return shell ? (approval == 1 ? PortMappingError.ShellDenied : PortMappingError.ShellBusy) :
                    (approval == 1 ? PortMappingError.MappingDenied : PortMappingError.MappingBusy);
            cancellation.ThrowIfCancellationRequested();
            mapping.Listener!.Start(16);
            mapping.Listening = true;
            if (cancellation.IsCancellationRequested)
            {
                mapping.Listener.Stop();
                return PortMappingError.MappingClosed;
            }
            _ = AcceptAsync(mapping, cancellation);
            return PortMappingError.None;
        }
        catch (SocketException ex)
        {
            return ex.SocketErrorCode == SocketError.AddressAlreadyInUse
                ? PortMappingError.LocalPortInUse : PortMappingError.LocalListenFailed;
        }
        catch (TimeoutException)
        {
            return PortMappingError.ApprovalTimeout;
        }
        catch (OperationCanceledException)
        {
            return PortMappingError.MappingClosed;
        }
        finally
        {
            if (!mapping.Listening) Stop(mapping, notifyPeer: true);
        }
    }

    public void Stop(Guid rule)
    {
        if (_mappings.TryGetValue(rule, out var mapping)) Stop(mapping, notifyPeer: true);
    }

    private void Stop(Mapping mapping, bool notifyPeer)
    {
        if (!_mappings.TryRemove(new KeyValuePair<Guid, Mapping>(mapping.Rule.Id, mapping))) return;
        mapping.Listening = false;
        mapping.Stop.Cancel();
        try { mapping.Listener?.Stop(); } catch { }
        try { mapping.BoundUdp?.Dispose(); } catch { }
        mapping.BoundUdp = null;
        mapping.UdpFlowsByPeer.Clear();
        mapping.UdpFlowsById.Clear();
        foreach (var connection in _connections.Values)
        {
            if (connection.Mapping == mapping) connection.Socket.Dispose();
        }
        mapping.Stop.Dispose();
        if (notifyPeer && !_stop.IsCancellationRequested)
        {
            var stopCmd = mapping.Rule.Protocol == PortMappingProtocol.Udp
                ? Command.UnregisterUdpRule
                : Command.Stop;
            _ = SendAsync(stopCmd, mapping.Id, ReadOnlyMemory<byte>.Empty, _stop.Token);
        }
    }

    private async Task AcceptAsync(Mapping mapping, CancellationToken cancellation)
    {
        try
        {
            while (!cancellation.IsCancellationRequested)
            {
                TcpClient socket = await mapping.Listener!.AcceptTcpClientAsync(cancellation).ConfigureAwait(false);
                if (!_connectionSlots.Wait(0))
                {
                    socket.Dispose();
                    continue;
                }
                uint id = NextId();
                var connection = new Connection(mapping, socket);
                _connections[id] = connection;
                if (mapping.Shell)
                {
                    await RunConnectionAsync(id, connection, cancellation).ConfigureAwait(false);
                    return;
                }
                _ = RunConnectionAsync(id, connection, cancellation);
            }
        }
        catch (OperationCanceledException) { }
        catch (SocketException) { }
        finally
        {
            Stop(mapping, notifyPeer: true);
        }
    }

    private async Task RunConnectionAsync(uint id, Connection connection, CancellationToken cancellation)
    {
        bool ended = false;
        try
        {
            var mappingId = new byte[4];
            BinaryPrimitives.WriteUInt32LittleEndian(mappingId, connection.Mapping.Id);
            if (!await SendAsync(Command.Open, id, mappingId, cancellation).ConfigureAwait(false) ||
                !await connection.Ready.Task.WaitAsync(TimeSpan.FromSeconds(12), cancellation).ConfigureAwait(false))
                return;

            var stream = connection.Socket.GetStream();
            if (await PortMappingWire.SendSocketAsync(_channel, id, stream, cancellation).ConfigureAwait(false))
                ended = await connection.RemoteEnd.Task.WaitAsync(cancellation).ConfigureAwait(false);
        }
        catch (Exception ex) when (ex is SocketException or IOException or TimeoutException or
            OperationCanceledException or ObjectDisposedException or InvalidOperationException) { }
        finally
        {
            _connections.TryRemove(id, out _);
            connection.Socket.Dispose();
            _connectionSlots.Release();
            if (!ended && !cancellation.IsCancellationRequested)
                _ = SendAsync(Command.Reset, id, ReadOnlyMemory<byte>.Empty, _stop.Token);
        }
    }

    private async Task<bool> ReceiveAsync(byte[] packet)
    {
        if (_stop.IsCancellationRequested || packet.Length < 5) return false;
        var command = (Command)packet[0];
        uint id = BinaryPrimitives.ReadUInt32LittleEndian(packet.AsSpan(1, 4));
        if ((command == Command.Allowed || command == Command.UdpRuleAck) && packet.Length == 6)
        {
            var mapping = _mappings.Values.FirstOrDefault(mapping => mapping.Id == id);
            mapping?.Approval.TrySetResult(packet[5]);
            return true;
        }
        if (!_connections.TryGetValue(id, out var connection))
            return command == Command.Reset;

        switch (command)
        {
            case Command.Opened when packet.Length == 6:
                connection.Ready.TrySetResult(packet[5] == 0);
                return true;
            case Command.Data when packet.Length > 5 && connection.Ready.Task.IsCompletedSuccessfully &&
                connection.Ready.Task.Result && !connection.RemoteEnd.Task.IsCompleted:
                try
                {
                    using var write = new CancellationTokenSource(TimeSpan.FromSeconds(12));
                    await connection.Socket.GetStream().WriteAsync(packet.AsMemory(5), write.Token)
                        .ConfigureAwait(false);
                    return true;
                }
                catch (Exception ex) when (ex is SocketException or IOException or
                    OperationCanceledException or ObjectDisposedException or InvalidOperationException)
                {
                    connection.Socket.Dispose();
                    return false;
                }
            case Command.End when packet.Length == 5 && !connection.RemoteEnd.Task.IsCompleted:
                try
                {
                    connection.Socket.Client.Shutdown(SocketShutdown.Send);
                    connection.RemoteEnd.TrySetResult(true);
                    return true;
                }
                catch (Exception ex) when (ex is SocketException or ObjectDisposedException)
                {
                    connection.RemoteEnd.TrySetResult(false);
                    connection.Socket.Dispose();
                    return false;
                }
            case Command.Reset when packet.Length == 5:
                connection.Ready.TrySetResult(false);
                connection.RemoteEnd.TrySetResult(false);
                connection.Socket.Dispose();
                return true;
            default:
                return false;
        }
    }

    private uint NextId() => unchecked((uint)Interlocked.Increment(ref _nextId));

    private uint AllocateUdpRuleId()
    {
        for (int attempt = 0; attempt < 65535; attempt++)
        {
            uint candidate = (NextId() % 65535U) + 1U;
            if (!_mappings.Values.Any(m => m.Rule.Protocol == PortMappingProtocol.Udp && m.Id == candidate))
            {
                return candidate;
            }
        }

        return 1;
    }

    private Task<bool> SendAsync(Command command, uint id, ReadOnlyMemory<byte> payload, CancellationToken cancellation)
        => PortMappingWire.SendAsync(_channel, command, id, payload, cancellation);

    public void Dispose()
    {
        if (Interlocked.Exchange(ref _disposed, 1) != 0) return;
        try
        {
            NetworkChange.NetworkAddressChanged -= OnNetworkAddressChanged;
        }
        catch
        {
        }

        _stop.Cancel();
        _udpGcTimer.Dispose();
        _channel.PortPacketReceived = null;
        _channel.UdpTunnelReceived = null;
        foreach (var mapping in _mappings.Values.ToArray())
            Stop(mapping, notifyPeer: false);
    }
}

internal static class PortMappingWire
{
    internal enum Command : byte
    {
        Allow = 1,
        Allowed = 2,
        Stop = 3,
        Open = 4,
        Opened = 5,
        Data = 6,
        End = 7,
        Reset = 8,
        AllowShell = 9,
        RegisterUdpRule = 10,
        UnregisterUdpRule = 11,
        UdpRuleAck = 12,
    }

    internal static Task<bool> SendAsync(AuxTransferChannel channel, Command command, uint id,
        ReadOnlyMemory<byte> payload, CancellationToken cancellation)
    {
        var packet = new byte[5 + payload.Length];
        packet[0] = (byte)command;
        BinaryPrimitives.WriteUInt32LittleEndian(packet.AsSpan(1, 4), id);
        payload.CopyTo(packet.AsMemory(5));
        return channel.SendPortPacketAsync(packet, cancellation);
    }

    internal static async Task<bool> SendSocketAsync(AuxTransferChannel channel, uint id,
        NetworkStream stream, CancellationToken cancellation)
    {
        var buffer = new byte[AuxTransferChannel.MaxPortPacketBytes - 5];
        int count;
        while ((count = await stream.ReadAsync(buffer, cancellation).ConfigureAwait(false)) > 0)
        {
            if (!await SendAsync(channel, Command.Data, id, buffer.AsMemory(0, count), cancellation)
                    .ConfigureAwait(false))
                return false;
        }
        return await SendAsync(channel, Command.End, id, ReadOnlyMemory<byte>.Empty, cancellation)
            .ConfigureAwait(false);
    }
}
