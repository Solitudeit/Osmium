#include "OsmiumProtocol.h"

#include <cassert>
#include <cstdint>
#include <limits>
#include <set>

int main()
{
    using namespace osmium::proto;

    // 1. Verify AppPacketType::UdpTunnel == 0x53 and has zero wire collision with existing types.
    static_assert(static_cast<uint8_t>(AppPacketType::AuxData) == 0x40, "AuxData wire ID changed");
    static_assert(static_cast<uint8_t>(AppPacketType::InputStateSync) == 0x41, "InputStateSync wire ID changed");
    static_assert(static_cast<uint8_t>(AppPacketType::P2pPathProbe) == 0x52, "P2pPathProbe wire ID changed");
    static_assert(static_cast<uint8_t>(AppPacketType::UdpTunnel) == 0x53, "UdpTunnel must be 0x53");

    const std::set<uint8_t> packetTypes = {
        static_cast<uint8_t>(AppPacketType::AuthRequest),
        static_cast<uint8_t>(AppPacketType::AuthResponse),
        static_cast<uint8_t>(AppPacketType::Ping),
        static_cast<uint8_t>(AppPacketType::Pong),
        static_cast<uint8_t>(AppPacketType::Disconnect),
        static_cast<uint8_t>(AppPacketType::AuxData),
        static_cast<uint8_t>(AppPacketType::InputStateSync),
        static_cast<uint8_t>(AppPacketType::KcpSegment),
        static_cast<uint8_t>(AppPacketType::P2pUpgradeControl),
        static_cast<uint8_t>(AppPacketType::P2pPathProbe),
        static_cast<uint8_t>(AppPacketType::UdpTunnel),
    };
    assert(packetTypes.size() == 11);

    // 2. Verify UdpTunnel bypasses KCP (returns 0), while AuxData still uses kKcpConvAux.
    AppPacketHeader dummyHdr{};
    assert(SelectKcpChannel(AppPacketType::UdpTunnel, &dummyHdr, sizeof(dummyHdr)) == 0);
    assert(SelectKcpChannel(AppPacketType::AuxData, &dummyHdr, sizeof(dummyHdr)) == kKcpConvAux);
    assert(SelectKcpChannel(AppPacketType::Ping, &dummyHdr, sizeof(dummyHdr)) == 0);
    assert(SelectKcpChannel(AppPacketType::Pong, &dummyHdr, sizeof(dummyHdr)) == 0);
    assert(SelectKcpChannel(AppPacketType::Disconnect, &dummyHdr, sizeof(dummyHdr)) == 0);

    // 3. Verify AuthRequestPayload / AuthResponsePayload reserved capability bits
    //    do NOT disturb AppPacketHeader.flags (all 8 bits are occupied by kPeerCap*).
    static_assert((kPeerCapVideoFec | kPeerCapInputStateSync | kPeerCapP2pUpgrade |
                   kPeerCapGamepadRumble | kPeerCapAdaptiveRoute | kPeerCapDirectRecovery |
                   kPeerCapSystemDisplaySettings | kPeerCapPersistentRoutes) == 0xFF,
                  "All 8 bits of AppPacketHeader.flags are reserved for kPeerCap*");
    static_assert(kAuthReservedAuxOnly == 0x0001, "kAuthReservedAuxOnly must be 0x0001");
    static_assert(kAuthReservedUdpTunnel == 0x0002, "kAuthReservedUdpTunnel must be 0x0002");
    static_assert((kLocalAuthReservedCaps & kAuthReservedAuxOnly) != 0, "Local caps must include AuxOnly");
    static_assert((kLocalAuthReservedCaps & kAuthReservedUdpTunnel) != 0, "Local caps must include UdpTunnel");

    AuthRequestPayload req{};
    req.hdr.flags = kLocalPeerCaps;
    req.hdr.reserved = kLocalAuthReservedCaps;
    assert(req.hdr.flags == kLocalPeerCaps);
    assert((req.hdr.reserved & kAuthReservedAuxOnly) != 0);
    assert((req.hdr.reserved & kAuthReservedUdpTunnel) != 0);

    // Older v1.3.0 peer leaves hdr.reserved == 0.
    AuthResponsePayload legacyResp{};
    assert((legacyResp.hdr.reserved & kAuthReservedAuxOnly) == 0);
    assert((legacyResp.hdr.reserved & kAuthReservedUdpTunnel) == 0);

    // 4. Verify Cloud Relay UDP tunnel sentinel dropGroupId == INT32_MIN (distinct from 0, -1, video frame IDs).
    static_assert(kRelayDropGroupUdpTunnel == std::numeric_limits<int32_t>::min(),
                  "kRelayDropGroupUdpTunnel must be INT32_MIN");
    assert(kRelayDropGroupUdpTunnel != 0);
    assert(kRelayDropGroupUdpTunnel != -1);

    // 5. Verify UDP tunnel payload caps fit unfragmented MTU budgets.
    static_assert(kUdpTunnelHeaderSize == 9, "UDP tunnel header must be 9 bytes");
    static_assert(kMaxWanUdpTunnelDataPayload == 1099, "WAN UDP payload cap must be 1099 bytes");
    static_assert(kMaxLanUdpTunnelDataPayload == 1380, "LAN UDP payload cap must be 1380 bytes");
    static_assert(kMaxUdpTunnelPacketBytes == 1389, "Total UDP tunnel packet cap must be 1389 bytes");

    return 0;
}
