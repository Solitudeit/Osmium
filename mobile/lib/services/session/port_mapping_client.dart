import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:osmium_mobile/core/i18n/osmium_l10n.dart';
import 'package:osmium_mobile/core/models/port_mapping_rule.dart';
import 'package:osmium_mobile/services/session/aux_channel.dart';
import 'package:osmium_mobile/services/session/udp_tunnel_codec.dart';

/// Commands understood by both ends of the port mapping tunnel.
enum PortMappingCommand {
  allow(1),
  allowed(2),
  stop(3),
  open(4),
  opened(5),
  data(6),
  end(7),
  reset(8),
  allowShell(9),
  registerUdpRule(10),
  unregisterUdpRule(11),
  udpRuleAck(12);

  const PortMappingCommand(this.wireValue);
  final int wireValue;

  static PortMappingCommand? fromWire(int value) {
    for (final command in PortMappingCommand.values) {
      if (command.wireValue == value) return command;
    }
    return null;
  }
}

class _UdpPeerFlow {
  _UdpPeerFlow({
    required this.flowId,
    required this.peerKey,
    required this.address,
    required this.port,
    required this.lastActiveMs,
  });

  final int flowId;
  final String peerKey;
  final InternetAddress address;
  final int port;
  int lastActiveMs;
}

class _Mapping {
  _Mapping(this.rule, this.id);

  final PortMappingRule rule;
  final int id;
  final Completer<int> approval = Completer<int>();
  ServerSocket? listener;
  RawDatagramSocket? udpSocket;
  StreamSubscription<RawSocketEvent>? udpSub;
  final Map<String, _UdpPeerFlow> udpFlowsByPeer = {};
  final Map<int, _UdpPeerFlow> udpFlowsById = {};
  int nextUdpFlowId = 1;
  bool listening = false;
  bool stopped = false;
}

class _Connection {
  _Connection(this.mapping, this.socket);

  final _Mapping mapping;
  final Socket socket;
  final Completer<bool> ready = Completer<bool>();
  final Completer<bool> remoteEnd = Completer<bool>();
  Future<void> pendingWrite = Future<void>.value();
}

/// Controller side of TCP + UDP port mapping:
/// - Listens on 127.0.0.1 (or 0.0.0.0 when LAN sharing is enabled).
/// - Relays TCP streams over KCP Aux lane and UDP datagrams over UdpTunnel (0x53, no KCP).
/// - D3 safety rule: `stopAllWildcardBindings()` stops all 0.0.0.0 rules on network change.
class PortMappingClient {
  PortMappingClient({
    required this.channel,
    this.log,
    this.peerSupportsUdpTunnel = true,
  });

  static const int _maxPayload = 16 * 1024;
  static const int _maxConnections = 16;
  static const int maxUdpFlowsPerRule = 256;
  static const int udpFlowIdleTimeoutMs = 60000;

  final AuxTransferChannel channel;
  final void Function(String)? log;
  bool peerSupportsUdpTunnel;

  final Map<String, _Mapping> _mappings = {};
  final Map<int, _Connection> _connections = {};

  StreamSubscription<Uint8List>? _packets;
  StreamSubscription<Uint8List>? _udpPackets;
  Timer? _udpGcTimer;
  int _nextId = 0;
  int _slots = _maxConnections;
  bool _disposed = false;

  int get activeRuleCount =>
      _mappings.values.where((m) => m.listening && !m.stopped).length;

  int _allocateId() => ++_nextId;

  int _allocateUdpRuleId() {
    for (var i = 0; i < 65535; i++) {
      final candidate = (_allocateId() % 65535) + 1;
      final inUse = _mappings.values.any(
        (m) => m.rule.isUdp && m.id == candidate,
      );
      if (!inUse) return candidate;
    }
    return 1;
  }

  void listen() {
    _packets ??= channel.portPacketStream.listen(_onPacket);
    _udpPackets ??= channel.udpTunnelStream.listen(_onUdpTunnelPacket);
    _udpGcTimer ??= Timer.periodic(
      const Duration(seconds: 15),
      (_) => _purgeIdleUdpFlows(),
    );
  }

  bool isEnabled(String ruleId) {
    final mapping = _mappings[ruleId];
    return mapping != null && mapping.listening;
  }

  bool isPending(String ruleId) => _mappings.containsKey(ruleId);

  /// D3 Safety Rule: immediately stop every active `0.0.0.0` rule when the
  /// device changes Wi-Fi/network while keeping `127.0.0.1` loopback rules alive.
  List<PortMappingRule> stopAllWildcardBindings() {
    final stopped = <PortMappingRule>[];
    for (final m in _mappings.values.toList()) {
      if (m.rule.isWildcardBind) {
        stopped.add(m.rule);
        _stop(m, notifyPeer: true);
      }
    }
    if (stopped.isNotEmpty) {
      log?.call('网络已切换，已自动停止 ${stopped.length} 条局域网共享 (0.0.0.0) 端口转发规则');
    }
    return stopped;
  }

  static bool isValidTargetAddress(String value) {
    if (value.isEmpty || value.length > 253) return false;
    if (InternetAddress.tryParse(value) != null) return true;
    return RegExp(r'^[A-Za-z0-9]([A-Za-z0-9\-.]*[A-Za-z0-9])?$')
        .hasMatch(value);
  }

  static InternetAddress resolveBindAddress(String raw) {
    final trimmed = raw.trim();
    if (trimmed == '0.0.0.0') return InternetAddress.anyIPv4;
    return InternetAddress.tryParse(trimmed) ?? InternetAddress.loopbackIPv4;
  }

  /// Starts [rule]; returns an error message or null when the tunnel is up.
  Future<String?> start(PortMappingRule rule) async {
    if (rule.localPort < 1 ||
        rule.localPort > 65535 ||
        rule.targetPort < 1 ||
        rule.targetPort > 65535 ||
        !isValidTargetAddress(rule.targetAddress)) {
      return OsmiumI18n.current.enterAValidAddressAndPort;
    }
    if (_disposed) return OsmiumI18n.current.theRemoteSessionEnded;
    if (_mappings.containsKey(rule.id)) {
      return OsmiumI18n.current.thisRuleIsAlreadyInUse;
    }

    if (rule.isUdp) {
      if (!peerSupportsUdpTunnel) {
        return '对端 Osmium 版本过低，暂不支持 UDP 端口转发，请升级电脑端';
      }
      return _startUdp(rule);
    }

    return _startTcp(rule);
  }

  Future<String?> _startTcp(PortMappingRule rule) async {
    final mapping = _Mapping(rule, _allocateId());
    _mappings[rule.id] = mapping;
    try {
      final address = utf8.encode(rule.targetAddress);
      final payload = Uint8List(2 + address.length);
      ByteData.sublistView(payload).setUint16(0, rule.targetPort, Endian.little);
      payload.setAll(2, address);
      if (!_send(PortMappingCommand.allow, mapping.id, payload)) {
        return OsmiumI18n.current.theRemoteSideDoesnTSupportPortMappingOrTheTransp;
      }
      final approval = await mapping.approval.future.timeout(
        const Duration(seconds: 60),
      );
      if (approval == 1) return OsmiumI18n.current.theHostRejectedThisMapping;
      if (approval != 0) {
        return OsmiumI18n.current.theHostCanTEnableThisMappingRightNow;
      }

      final listener = await ServerSocket.bind(
        resolveBindAddress(rule.bindAddress),
        rule.localPort,
      );
      mapping.listener = listener;
      mapping.listening = true;
      if (_disposed) {
        _stop(mapping, notifyPeer: true);
        return OsmiumI18n.current.theRemoteSessionEnded;
      }
      unawaited(_acceptLoop(mapping));
      return null;
    } on SocketException {
      return OsmiumI18n.current.theLocalPortIsInUseOrCanTBeBound;
    } on TimeoutException {
      return OsmiumI18n.current.timedOutWaitingForTheHostToConfirm;
    } finally {
      if (!mapping.listening) _stop(mapping, notifyPeer: true);
    }
  }

  Future<String?> _startUdp(PortMappingRule rule) async {
    final mapping = _Mapping(rule, _allocateUdpRuleId());
    _mappings[rule.id] = mapping;
    try {
      final address = utf8.encode(rule.targetAddress);
      final payload = Uint8List(2 + address.length);
      ByteData.sublistView(payload).setUint16(0, rule.targetPort, Endian.little);
      payload.setAll(2, address);
      if (!_send(PortMappingCommand.registerUdpRule, mapping.id, payload)) {
        return OsmiumI18n.current.theRemoteSideDoesnTSupportPortMappingOrTheTransp;
      }
      final ack = await mapping.approval.future.timeout(
        const Duration(seconds: 15),
      );
      if (ack == 1) return OsmiumI18n.current.theHostRejectedThisMapping;
      if (ack == 3) return OsmiumI18n.current.enterAValidAddressAndPort;
      if (ack == 4) return '对端 Osmium 版本过低，暂不支持 UDP 端口转发';
      if (ack != 0) {
        return OsmiumI18n.current.theHostCanTEnableThisMappingRightNow;
      }

      final sock = await RawDatagramSocket.bind(
        resolveBindAddress(rule.bindAddress),
        rule.localPort,
      );
      mapping.udpSocket = sock;
      mapping.listening = true;
      var lastWarnMs = 0;
      mapping.udpSub = sock.listen((event) {
        if (event != RawSocketEvent.read || mapping.stopped || _disposed) return;
        while (true) {
          final dg = sock.receive();
          if (dg == null) break;
          final now = DateTime.now().millisecondsSinceEpoch;
          final peerKey = '${dg.address.address}:${dg.port}';
          var flow = mapping.udpFlowsByPeer[peerKey];
          if (flow == null) {
            if (mapping.udpFlowsByPeer.length >= maxUdpFlowsPerRule) {
              _evictOldestUdpFlow(mapping);
            }
            final fid = mapping.nextUdpFlowId++;
            flow = _UdpPeerFlow(
              flowId: fid,
              peerKey: peerKey,
              address: dg.address,
              port: dg.port,
              lastActiveMs: now,
            );
            mapping.udpFlowsByPeer[peerKey] = flow;
            mapping.udpFlowsById[fid] = flow;
          } else {
            flow.lastActiveMs = now;
          }

          final route = channel.transportRoute;
          final encoded = UdpTunnelCodec.tryEncode(
            ruleId: mapping.id,
            flowId: flow.flowId,
            payload: dg.data,
            transportRoute: route,
          );
          if (encoded != null) {
            channel.sendUdpTunnelPacket(encoded);
          } else if (now - lastWarnMs >= 5000) {
            lastWarnMs = now;
            log?.call(
              '已丢弃超长 UDP 数据报 (${dg.data.length}B > ${UdpTunnelCodec.maxPayloadForRoute(route)}B MTU 上限)',
            );
          }
        }
      });
      return null;
    } on SocketException {
      return OsmiumI18n.current.theLocalPortIsInUseOrCanTBeBound;
    } on TimeoutException {
      return OsmiumI18n.current.timedOutWaitingForTheHostToConfirm;
    } finally {
      if (!mapping.listening) _stop(mapping, notifyPeer: true);
    }
  }

  void _onUdpTunnelPacket(Uint8List frame) {
    if (_disposed) return;
    final decoded = UdpTunnelCodec.tryDecode(frame);
    if (decoded == null) return;
    _Mapping? mapping;
    for (final m in _mappings.values) {
      if (m.rule.isUdp && m.id == decoded.ruleId && m.listening) {
        mapping = m;
        break;
      }
    }
    if (mapping == null || mapping.udpSocket == null) return;
    final flow = mapping.udpFlowsById[decoded.flowId];
    if (flow == null) return;
    flow.lastActiveMs = DateTime.now().millisecondsSinceEpoch;
    try {
      mapping.udpSocket!.send(decoded.payload, flow.address, flow.port);
    } catch (_) {}
  }

  void _evictOldestUdpFlow(_Mapping mapping) {
    _UdpPeerFlow? oldest;
    for (final f in mapping.udpFlowsByPeer.values) {
      if (oldest == null || f.lastActiveMs < oldest.lastActiveMs) {
        oldest = f;
      }
    }
    if (oldest != null) {
      mapping.udpFlowsByPeer.remove(oldest.peerKey);
      mapping.udpFlowsById.remove(oldest.flowId);
    }
  }

  void _purgeIdleUdpFlows() {
    if (_disposed) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    for (final m in _mappings.values) {
      if (!m.rule.isUdp) continue;
      final expired = m.udpFlowsByPeer.values
          .where((f) => now - f.lastActiveMs >= udpFlowIdleTimeoutMs)
          .toList();
      for (final f in expired) {
        m.udpFlowsByPeer.remove(f.peerKey);
        m.udpFlowsById.remove(f.flowId);
      }
    }
  }

  void stop(String ruleId) {
    final mapping = _mappings[ruleId];
    if (mapping != null) _stop(mapping, notifyPeer: true);
  }

  void _stop(_Mapping mapping, {required bool notifyPeer}) {
    if (mapping.stopped) return;
    mapping.stopped = true;
    mapping.listening = false;
    _mappings.remove(mapping.rule.id);
    unawaited(mapping.listener?.close());
    mapping.listener = null;
    unawaited(mapping.udpSub?.cancel());
    mapping.udpSub = null;
    mapping.udpSocket?.close();
    mapping.udpSocket = null;
    mapping.udpFlowsByPeer.clear();
    mapping.udpFlowsById.clear();
    if (!mapping.approval.isCompleted) mapping.approval.complete(2);
    for (final connection in _connections.values.toList()) {
      if (connection.mapping == mapping) connection.socket.destroy();
    }
    if (notifyPeer && !_disposed) {
      _send(
        mapping.rule.isUdp
            ? PortMappingCommand.unregisterUdpRule
            : PortMappingCommand.stop,
        mapping.id,
        Uint8List(0),
      );
    }
  }

  Future<void> _acceptLoop(_Mapping mapping) async {
    final listener = mapping.listener;
    if (listener == null) return;
    try {
      await for (final socket in listener) {
        if (_disposed || mapping.stopped) {
          socket.destroy();
          continue;
        }
        if (_slots <= 0) {
          socket.destroy();
          continue;
        }
        _slots--;
        final id = _allocateId();
        final connection = _Connection(mapping, socket);
        _connections[id] = connection;
        unawaited(_runConnection(id, connection));
      }
    } on SocketException {
      // Listener closed underneath us; fall through and stop the mapping.
    } finally {
      _stop(mapping, notifyPeer: true);
    }
  }

  Future<void> _runConnection(int id, _Connection connection) async {
    var ended = false;
    try {
      final mappingId = Uint8List(4);
      ByteData.sublistView(mappingId)
          .setUint32(0, connection.mapping.id, Endian.little);
      if (!_send(PortMappingCommand.open, id, mappingId)) return;
      final ready = await connection.ready.future.timeout(
        const Duration(seconds: 12),
      );
      if (!ready || _disposed) return;

      await for (final chunk in connection.socket) {
        if (_disposed || connection.mapping.stopped) return;
        var offset = 0;
        while (offset < chunk.length) {
          final end = (offset + _maxPayload).clamp(0, chunk.length);
          final slice = Uint8List.sublistView(chunk, offset, end);
          if (!_send(PortMappingCommand.data, id, slice)) return;
          offset = end;
        }
      }
      if (!_send(PortMappingCommand.end, id, Uint8List(0))) return;
      ended = await connection.remoteEnd.future.timeout(
        const Duration(seconds: 30),
        onTimeout: () => false,
      );
    } catch (_) {
    } finally {
      _connections.remove(id);
      connection.socket.destroy();
      _slots++;
      if (!ended && !_disposed) {
        _send(PortMappingCommand.reset, id, Uint8List(0));
      }
    }
  }

  void _onPacket(Uint8List packet) {
    if (_disposed || packet.length < 5) return;
    final command = PortMappingCommand.fromWire(packet[0]);
    if (command == null) return;
    final id = ByteData.sublistView(packet).getUint32(1, Endian.little);

    if ((command == PortMappingCommand.allowed ||
            command == PortMappingCommand.udpRuleAck) &&
        packet.length == 6) {
      for (final mapping in _mappings.values) {
        if (mapping.id == id && !mapping.approval.isCompleted) {
          mapping.approval.complete(packet[5]);
          break;
        }
      }
      return;
    }

    final connection = _connections[id];
    if (connection == null) return;

    switch (command) {
      case PortMappingCommand.opened:
        if (packet.length == 6 && !connection.ready.isCompleted) {
          connection.ready.complete(packet[5] == 0);
        }
        break;
      case PortMappingCommand.data:
        if (packet.length > 5 && !connection.remoteEnd.isCompleted) {
          final bytes = Uint8List.fromList(Uint8List.sublistView(packet, 5));
          connection.pendingWrite = connection.pendingWrite.then((_) {
            if (_disposed || connection.remoteEnd.isCompleted) return;
            try {
              connection.socket.add(bytes);
            } catch (_) {
              connection.socket.destroy();
            }
          });
        }
        break;
      case PortMappingCommand.end:
        if (packet.length == 5 && !connection.remoteEnd.isCompleted) {
          connection.pendingWrite = connection.pendingWrite.then((_) async {
            try {
              await connection.socket.flush();
              await connection.socket.close();
              if (!connection.remoteEnd.isCompleted) {
                connection.remoteEnd.complete(true);
              }
            } catch (_) {
              if (!connection.remoteEnd.isCompleted) {
                connection.remoteEnd.complete(false);
              }
              connection.socket.destroy();
            }
          });
        }
        break;
      case PortMappingCommand.reset:
        if (!connection.ready.isCompleted) connection.ready.complete(false);
        if (!connection.remoteEnd.isCompleted) {
          connection.remoteEnd.complete(false);
        }
        connection.socket.destroy();
        break;
      default:
        break;
    }
  }

  bool _send(PortMappingCommand command, int id, Uint8List payload) {
    final packet = Uint8List(5 + payload.length);
    packet[0] = command.wireValue;
    ByteData.sublistView(packet).setUint32(1, id, Endian.little);
    if (payload.isNotEmpty) {
      packet.setAll(5, payload);
    }
    return channel.sendPortPacket(packet);
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _udpGcTimer?.cancel();
    unawaited(_packets?.cancel());
    unawaited(_udpPackets?.cancel());
    for (final mapping in _mappings.values.toList()) {
      _stop(mapping, notifyPeer: false);
    }
  }
}
