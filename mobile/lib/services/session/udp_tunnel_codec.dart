import 'dart:typed_data';

class UdpTunnelFrame {
  const UdpTunnelFrame({
    required this.ruleId,
    required this.flowId,
    required this.flags,
    required this.payload,
  });

  final int ruleId;
  final int flowId;
  final int flags;
  final Uint8List payload;
}

/// 9-byte UDP tunnel framing codec matching Windows `UdpTunnelCodec.cs`.
/// Enforces route-aware unfragmented MTU caps (1380B on LAN IPv4, 1099B on WAN/IPv6/Relay).
class UdpTunnelCodec {
  static const int headerBytes = 9;
  static const int maxWanPayloadBytes = 1099;
  static const int maxLanPayloadBytes = 1380;
  static const int maxPacketBytes = headerBytes + maxLanPayloadBytes;

  static int maxPayloadForRoute(int transportRoute) =>
      transportRoute == 1 ? maxLanPayloadBytes : maxWanPayloadBytes;

  static Uint8List? tryEncode({
    required int ruleId,
    required int flowId,
    int flags = 0,
    required Uint8List payload,
    required int transportRoute,
  }) {
    final cap = maxPayloadForRoute(transportRoute);
    if (payload.length > cap || payload.length > 0xFFFF) {
      return null;
    }
    final out = Uint8List(headerBytes + payload.length);
    final bd = ByteData.sublistView(out);
    bd.setUint16(0, ruleId & 0xFFFF, Endian.little);
    bd.setUint32(2, flowId & 0xFFFFFFFF, Endian.little);
    bd.setUint8(6, flags & 0xFF);
    bd.setUint16(7, payload.length, Endian.little);
    out.setRange(headerBytes, out.length, payload);
    return out;
  }

  static UdpTunnelFrame? tryDecode(Uint8List frame) {
    if (frame.length < headerBytes) return null;
    final bd = ByteData.sublistView(frame);
    final len = bd.getUint16(7, Endian.little);
    if (headerBytes + len != frame.length) return null;
    return UdpTunnelFrame(
      ruleId: bd.getUint16(0, Endian.little),
      flowId: bd.getUint32(2, Endian.little),
      flags: bd.getUint8(6),
      payload: Uint8List.sublistView(frame, headerBytes, headerBytes + len),
    );
  }
}
