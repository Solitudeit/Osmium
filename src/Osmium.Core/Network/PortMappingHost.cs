using System.Buffers.Binary;
using System.Collections.Concurrent;
using System.Net;
using System.Net.Sockets;
using System.Text;
using Command = Osmium.Core.Network.PortMappingWire.Command;

namespace Osmium.Core.Network;

internal sealed class PortMappingHost : IDisposable
{
    internal const int MaxUdpFlowsPerRule = 256;
    internal const long UdpFlowIdleTimeoutMs = 60_000;

    private sealed class Connection(uint rule)
    {
        internal readonly uint Rule = rule;
        internal readonly TcpClient Socket = new();
        internal readonly TaskCompletionSource<bool> RemoteEnd = new(TaskCreationOptions.RunContinuationsAsynchronously);
        internal volatile bool Connected;
    }

    private sealed class UdpFlowState : IDisposable
    {
        public required uint FlowId { get; init; }
        public required UdpClient Client { get; init; }
        public required CancellationTokenSource Cts { get; init; }
        public long LastActiveMs;

        public void Dispose()
        {
            try { Cts.Cancel(); } catch { }
            try { Client.Dispose(); } catch { }
            try { Cts.Dispose(); } catch { }
        }
    }

    private sealed class UdpRuleState : IDisposable
    {
        public required ushort RuleId { get; init; }
        public required string TargetAddress { get; init; }
        public required int TargetPort { get; init; }
        public readonly ConcurrentDictionary<uint, UdpFlowState> Flows = new();

        public void Dispose()
        {
            foreach (var kv in Flows)
            {
                if (Flows.TryRemove(kv.Key, out var flow))
                {
                    flow.Dispose();
                }
            }
        }
    }

    private readonly AuxTransferChannel _channel;
    private readonly Func<string, int, CancellationToken, Task<bool>>? _approve;
    private readonly Func<CancellationToken, Task<bool>>? _approveShell;
    private readonly bool _autoApprove;
    private readonly bool _allowLanTargets;
    private readonly CancellationTokenSource _stop = new();
    private readonly object _gate = new();
    private readonly Dictionary<uint, (string Address, int Port)> _rules = new();
    private readonly Dictionary<uint, Connection> _connections = new();
    private readonly ConcurrentDictionary<ushort, UdpRuleState> _udpRules = new();
    private readonly Timer _udpGcTimer;
    private uint? _shellRule;
    private uint? _pendingRule;
    private bool _approvalVisible;
    private bool _closed;

    internal PortMappingHost(
        AuxTransferChannel channel,
        Func<string, int, CancellationToken, Task<bool>>? approve,
        Func<CancellationToken, Task<bool>>? approveShell,
        bool autoApprove = false,
        bool allowLanTargets = false)
    {
        _channel = channel;
        _approve = approve;
        _approveShell = approveShell;
        _autoApprove = autoApprove;
        _allowLanTargets = allowLanTargets;
        channel.PortPacketReceived = ReceiveAsync;
        channel.UdpTunnelReceived = HandleIncomingUdpTunnel;
        _udpGcTimer = new Timer(_ => PurgeIdleUdpFlows(), null, 15_000, 15_000);
    }

    internal static bool IsLoopbackTarget(string address)
    {
        if (string.Equals(address, "localhost", StringComparison.OrdinalIgnoreCase)) return true;
        return IPAddress.TryParse(address, out var ip) && IPAddress.IsLoopback(ip);
    }

    private bool IsAllowedTarget(string address, int port)
    {
        if (port is < 1 or > 65535 || !PortMappingClient.IsTargetAddress(address)) return false;
        return _allowLanTargets || IsLoopbackTarget(address);
    }

    private async Task<bool> ReceiveAsync(byte[] packet)
    {
        if (_stop.IsCancellationRequested || packet.Length < 5) return false;
        var command = (Command)packet[0];
        uint id = BinaryPrimitives.ReadUInt32LittleEndian(packet.AsSpan(1, 4));
        if (id == 0) return false;

        switch (command)
        {
            case Command.Allow when packet.Length is >= 8 and <= 260:
            {
                string address = Encoding.UTF8.GetString(packet.AsSpan(7));
                int port = BinaryPrimitives.ReadUInt16LittleEndian(packet.AsSpan(5, 2));
                if (!IsAllowedTarget(address, port))
                {
                    _ = ResultAsync(Command.Allowed, id, 1);
                    return true;
                }

                // Same-account unattended auto-approve bypasses `_approvalVisible` so concurrent
                // autoStart rules never collide with MappingBusy.
                if (_autoApprove)
                {
                    bool registered;
                    lock (_gate)
                    {
                        registered = !_closed && _rules.Count < 32 && !_rules.ContainsKey(id);
                        if (registered) _rules[id] = (address, port);
                    }

                    _ = ResultAsync(Command.Allowed, id, registered ? 0 : 2);
                    return true;
                }

                if (_approve == null)
                {
                    _ = ResultAsync(Command.Allowed, id, 1);
                    return true;
                }

                bool valid;
                lock (_gate)
                {
                    valid = !_closed && !_approvalVisible && _rules.Count < 32 && !_rules.ContainsKey(id);
                    if (valid)
                    {
                        _approvalVisible = true;
                        _pendingRule = id;
                    }
                }

                _ = valid ? AuthorizeAsync(id, address, port, shell: false) : ResultAsync(Command.Allowed, id, 2);
                return true;
            }
            case Command.AllowShell when packet.Length == 5:
            {
                bool offer;
                lock (_gate)
                {
                    offer = _approveShell != null && !_closed && !_approvalVisible && _shellRule == null && !_rules.ContainsKey(id);
                    if (offer)
                    {
                        _pendingRule = id;
                        _approvalVisible = true;
                    }
                }
                _ = offer ? AuthorizeAsync(id, "127.0.0.1", 22, shell: true) : ResultAsync(Command.Allowed, id, 2);
                return true;
            }
            case Command.Stop when packet.Length == 5:
                StopRule(id);
                return true;
            case Command.Open when packet.Length == 9:
                StartConnection(id, BinaryPrimitives.ReadUInt32LittleEndian(packet.AsSpan(5)));
                return true;
            case Command.Reset when packet.Length == 5:
                CloseConnection(id);
                return true;
            case Command.RegisterUdpRule when packet.Length is >= 8 and <= 260:
            {
                string address = Encoding.UTF8.GetString(packet.AsSpan(7));
                int port = BinaryPrimitives.ReadUInt16LittleEndian(packet.AsSpan(5, 2));
                if (id > ushort.MaxValue || !IsAllowedTarget(address, port))
                {
                    _ = ResultAsync(Command.UdpRuleAck, id, 3);
                    return true;
                }

                ushort ruleId = (ushort)id;
                if (_autoApprove)
                {
                    if (_closed || _udpRules.Count >= 32 || _udpRules.ContainsKey(ruleId))
                    {
                        _ = ResultAsync(Command.UdpRuleAck, id, 2);
                        return true;
                    }

                    var state = new UdpRuleState { RuleId = ruleId, TargetAddress = address, TargetPort = port };
                    bool added = _udpRules.TryAdd(ruleId, state);
                    _ = ResultAsync(Command.UdpRuleAck, id, added ? 0 : 2);
                    return true;
                }

                if (_approve == null)
                {
                    _ = ResultAsync(Command.UdpRuleAck, id, 1);
                    return true;
                }

                bool canPrompt;
                lock (_gate)
                {
                    canPrompt = !_closed && !_approvalVisible && _udpRules.Count < 32 && !_udpRules.ContainsKey(ruleId);
                    if (canPrompt)
                    {
                        _approvalVisible = true;
                        _pendingRule = id;
                    }
                }

                _ = canPrompt ? AuthorizeUdpAsync(ruleId, address, port) : ResultAsync(Command.UdpRuleAck, id, 2);
                return true;
            }
            case Command.UnregisterUdpRule when packet.Length == 5:
            {
                if (id <= ushort.MaxValue && _udpRules.TryRemove((ushort)id, out var removed))
                {
                    removed.Dispose();
                }

                return true;
            }
        }

        Connection? connection;
        lock (_gate) _connections.TryGetValue(id, out connection);
        if (connection is not { Connected: true } || connection.RemoteEnd.Task.IsCompleted)
            return false;
        try
        {
            if (command == Command.Data && packet.Length > 5)
            {
                using var write = CancellationTokenSource.CreateLinkedTokenSource(_stop.Token);
                write.CancelAfter(TimeSpan.FromSeconds(12));
                await connection.Socket.GetStream().WriteAsync(packet.AsMemory(5), write.Token)
                    .ConfigureAwait(false);
                return true;
            }
            if (command == Command.End && packet.Length == 5)
            {
                connection.Socket.Client.Shutdown(SocketShutdown.Send);
                connection.RemoteEnd.TrySetResult(true);
                return true;
            }
        }
        catch (Exception ex) when (ex is IOException or SocketException or OperationCanceledException or
            ObjectDisposedException or InvalidOperationException)
        {
            CloseConnection(id);
        }
        return false;
    }

    private void HandleIncomingUdpTunnel(byte[] frame)
    {
        if (_closed || _stop.IsCancellationRequested) return;
        if (!UdpTunnelCodec.TryDecode(frame, out ushort ruleId, out uint flowId, out _, out var payload)) return;
        if (!_udpRules.TryGetValue(ruleId, out var rule)) return;

        long now = Environment.TickCount64;
        if (!rule.Flows.TryGetValue(flowId, out var flow))
        {
            if (rule.Flows.Count >= MaxUdpFlowsPerRule)
            {
                EvictOldestUdpFlow(rule);
            }

            try
            {
                var client = new UdpClient();
                client.Connect(rule.TargetAddress, rule.TargetPort);
                var cts = CancellationTokenSource.CreateLinkedTokenSource(_stop.Token);
                var created = new UdpFlowState
                {
                    FlowId = flowId,
                    Client = client,
                    Cts = cts,
                    LastActiveMs = now
                };
                if (!rule.Flows.TryAdd(flowId, created))
                {
                    created.Dispose();
                    if (!rule.Flows.TryGetValue(flowId, out flow)) return;
                }
                else
                {
                    flow = created;
                    _ = RunUdpFlowRecvLoopAsync(rule, flow);
                }
            }
            catch
            {
                return;
            }
        }

        Volatile.Write(ref flow.LastActiveMs, now);
        try
        {
            byte[] datagram = payload.ToArray();
            flow.Client.Send(datagram, datagram.Length);
        }
        catch
        {
            if (rule.Flows.TryRemove(flowId, out var dead))
            {
                dead.Dispose();
            }
        }
    }

    private async Task RunUdpFlowRecvLoopAsync(UdpRuleState rule, UdpFlowState flow)
    {
        try
        {
            while (!flow.Cts.IsCancellationRequested && !_stop.IsCancellationRequested)
            {
                var res = await flow.Client.ReceiveAsync(flow.Cts.Token).ConfigureAwait(false);
                Volatile.Write(ref flow.LastActiveMs, Environment.TickCount64);
                int route = _channel.GetTransportRoute?.Invoke() ?? 0;
                if (UdpTunnelCodec.TryEncode(rule.RuleId, flow.FlowId, 0, res.Buffer, route, out byte[] frame))
                {
                    _channel.SendUdpTunnel?.Invoke(frame, frame.Length);
                }
            }
        }
        catch (OperationCanceledException)
        {
        }
        catch (SocketException)
        {
        }
        catch (ObjectDisposedException)
        {
        }
        finally
        {
            if (rule.Flows.TryRemove(flow.FlowId, out var removed))
            {
                removed.Dispose();
            }
        }
    }

    private static void EvictOldestUdpFlow(UdpRuleState rule)
    {
        uint oldestKey = 0;
        long oldestTick = long.MaxValue;
        bool found = false;
        foreach (var kv in rule.Flows)
        {
            long t = Volatile.Read(ref kv.Value.LastActiveMs);
            if (t < oldestTick)
            {
                oldestTick = t;
                oldestKey = kv.Key;
                found = true;
            }
        }

        if (found && rule.Flows.TryRemove(oldestKey, out var evicted))
        {
            evicted.Dispose();
        }
    }

    private void PurgeIdleUdpFlows()
    {
        if (_closed) return;
        long now = Environment.TickCount64;
        foreach (var rule in _udpRules.Values)
        {
            foreach (var kv in rule.Flows)
            {
                if (now - Volatile.Read(ref kv.Value.LastActiveMs) >= UdpFlowIdleTimeoutMs &&
                    rule.Flows.TryRemove(kv.Key, out var idle))
                {
                    idle.Dispose();
                }
            }
        }
    }

    private async Task AuthorizeUdpAsync(ushort ruleId, string address, int port)
    {
        bool allowed;
        try
        {
            using var timeout = CancellationTokenSource.CreateLinkedTokenSource(_stop.Token);
            allowed = _approve != null &&
                      await _approve(address, port, timeout.Token).ConfigureAwait(false) &&
                      !timeout.IsCancellationRequested;
        }
        catch
        {
            allowed = false;
        }

        lock (_gate)
        {
            _approvalVisible = false;
            if (_closed || _pendingRule != ruleId) return;
            _pendingRule = null;
        }

        if (allowed)
        {
            var state = new UdpRuleState { RuleId = ruleId, TargetAddress = address, TargetPort = port };
            if (!_udpRules.TryAdd(ruleId, state))
            {
                state.Dispose();
                allowed = false;
            }
        }

        await ResultAsync(Command.UdpRuleAck, ruleId, allowed ? 0 : 1).ConfigureAwait(false);
    }

    private async Task AuthorizeAsync(uint id, string address, int port, bool shell)
    {
        bool allowed;
        try
        {
            using var timeout = CancellationTokenSource.CreateLinkedTokenSource(_stop.Token);
            if (shell) timeout.CancelAfter(TimeSpan.FromSeconds(55));
            allowed = shell
                ? await _approveShell!(timeout.Token).ConfigureAwait(false)
                : (_approve != null && await _approve(address, port, timeout.Token).ConfigureAwait(false));
            allowed &= !timeout.IsCancellationRequested;
        }
        catch { allowed = false; }
        lock (_gate)
        {
            _approvalVisible = false;
            if (_closed || _pendingRule != id) return;
            _pendingRule = null;
            if (allowed)
            {
                _rules[id] = (address, port);
                if (shell) _shellRule = id;
            }
        }
        if (!await ResultAsync(Command.Allowed, id, allowed ? 0 : 1).ConfigureAwait(false))
            StopRule(id);
    }

    private void StopRule(uint id)
    {
        uint[] sockets;
        lock (_gate)
        {
            if (_pendingRule == id) _pendingRule = null;
            if (_shellRule == id) _shellRule = null;
            _rules.Remove(id);
            sockets = _connections.Where(pair => pair.Value.Rule == id).Select(pair => pair.Key).ToArray();
        }
        foreach (uint socket in sockets) CloseConnection(socket);
    }

    private void StartConnection(uint id, uint rule)
    {
        Connection? connection = null;
        (string Address, int Port) target;
        lock (_gate)
        {
            if (_connections.ContainsKey(id)) return;
            if (!_closed && _rules.TryGetValue(rule, out target) && _connections.Count < 16)
            {
                connection = new Connection(rule);
                _connections[id] = connection;
                if (_shellRule == rule) _rules.Remove(rule);
            }
            else target = default;
        }
        if (connection == null)
            _ = ResultAsync(Command.Opened, id, 2);
        else
            _ = RunAsync(id, connection, target);
    }

    private async Task RunAsync(uint id, Connection connection, (string Address, int Port) target)
    {
        bool ended = false;
        try
        {
            using var connect = CancellationTokenSource.CreateLinkedTokenSource(_stop.Token);
            connect.CancelAfter(TimeSpan.FromSeconds(7));
            await connection.Socket.ConnectAsync(target.Address, target.Port, connect.Token)
                .ConfigureAwait(false);
            connection.Connected = true;
            if (!await ResultAsync(Command.Opened, id, 0).ConfigureAwait(false)) return;
            if (await PortMappingWire.SendSocketAsync(_channel, id, connection.Socket.GetStream(), _stop.Token)
                    .ConfigureAwait(false))
                ended = await connection.RemoteEnd.Task.WaitAsync(_stop.Token).ConfigureAwait(false);
        }
        catch (Exception ex) when (ex is IOException or SocketException or OperationCanceledException or
            ObjectDisposedException or InvalidOperationException)
        {
            if (!connection.Connected && !_stop.IsCancellationRequested)
                await ResultAsync(Command.Opened, id, 2).ConfigureAwait(false);
        }
        finally
        {
            if (CloseConnection(id) && !ended && connection.Connected)
                _ = PortMappingWire.SendAsync(_channel, Command.Reset, id, ReadOnlyMemory<byte>.Empty, _stop.Token);
        }
    }

    private bool CloseConnection(uint id)
    {
        Connection? connection;
        lock (_gate)
        {
            if (!_connections.Remove(id, out connection)) return false;
        }
        connection.RemoteEnd.TrySetResult(false);
        connection.Socket.Dispose();
        return true;
    }

    private Task<bool> ResultAsync(Command command, uint id, int status) =>
        PortMappingWire.SendAsync(_channel, command, id, new byte[] { (byte)status }, _stop.Token);

    public void Dispose()
    {
        uint[] sockets;
        lock (_gate)
        {
            _closed = true;
            _pendingRule = null;
            _shellRule = null;
            _rules.Clear();
            sockets = _connections.Keys.ToArray();
        }
        _stop.Cancel();
        _udpGcTimer.Dispose();
        _channel.PortPacketReceived = null;
        _channel.UdpTunnelReceived = null;
        foreach (uint socket in sockets) CloseConnection(socket);
        foreach (var kv in _udpRules)
        {
            if (_udpRules.TryRemove(kv.Key, out var rule))
            {
                rule.Dispose();
            }
        }
    }
}
