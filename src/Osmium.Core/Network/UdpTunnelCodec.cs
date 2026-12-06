using System.Buffers.Binary;

namespace Osmium.Core.Network;

/// 9-byte UDP tunnel framing codec carried inside AppPacketType::UdpTunnel (0x53),
/// bypassing KCP completely and enforcing route-aware unfragmented MTU caps.
///
/// Layout (little-endian):
///   [0..2) ruleId (u16)
///   [2..6) flowId (u32)
///   [6]    flags  (u8)
///   [7..9) payloadLen (u16)
///   [9..)  payload
public static class UdpTunnelCodec
{
    public const int HeaderBytes = 9;
    public const int MaxWanPayloadBytes = 1099;
    public const int MaxLanPayloadBytes = 1380;
    public const int MaxPacketBytes = HeaderBytes + MaxLanPayloadBytes;

    /// Transport route constants matching native `TransportRoute`:
    /// 1 = LAN IPv4 -> 1380B; 0/2/3/4 (Unknown/IPv6/WAN P2P/Cloud Relay) -> 1099B.
    public static int MaxPayloadForRoute(int transportRoute) =>
        transportRoute == 1 ? MaxLanPayloadBytes : MaxWanPayloadBytes;

    public static bool TryEncode(
        ushort ruleId,
        uint flowId,
        byte flags,
        ReadOnlySpan<byte> payload,
        int transportRoute,
        out byte[] frame)
    {
        int cap = MaxPayloadForRoute(transportRoute);
        if (payload.Length > cap || payload.Length > ushort.MaxValue)
        {
            frame = [];
            return false;
        }

        frame = new byte[HeaderBytes + payload.Length];
        BinaryPrimitives.WriteUInt16LittleEndian(frame.AsSpan(0, 2), ruleId);
        BinaryPrimitives.WriteUInt32LittleEndian(frame.AsSpan(2, 4), flowId);
        frame[6] = flags;
        BinaryPrimitives.WriteUInt16LittleEndian(frame.AsSpan(7, 2), (ushort)payload.Length);
        payload.CopyTo(frame.AsSpan(HeaderBytes));
        return true;
    }

    public static bool TryDecode(
        ReadOnlySpan<byte> frame,
        out ushort ruleId,
        out uint flowId,
        out byte flags,
        out ReadOnlySpan<byte> payload)
    {
        ruleId = 0;
        flowId = 0;
        flags = 0;
        payload = default;

        if (frame.Length < HeaderBytes) return false;
        ushort len = BinaryPrimitives.ReadUInt16LittleEndian(frame.Slice(7, 2));
        if (HeaderBytes + len != frame.Length) return false;

        ruleId = BinaryPrimitives.ReadUInt16LittleEndian(frame.Slice(0, 2));
        flowId = BinaryPrimitives.ReadUInt32LittleEndian(frame.Slice(2, 4));
        flags = frame[6];
        payload = frame.Slice(HeaderBytes, len);
        return true;
    }
}
