import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter_test/flutter_test.dart';
import 'package:osmium_mobile/core/models/port_mapping_rule.dart';
import 'package:osmium_mobile/services/engine/osmium_engine.dart';
import 'package:osmium_mobile/services/session/aux_channel.dart';
import 'package:osmium_mobile/services/session/file_workspace_client.dart';
import 'package:osmium_mobile/services/session/port_mapping_client.dart';
import 'package:osmium_mobile/services/session/udp_tunnel_codec.dart';
import 'package:osmium_mobile/services/update/mobile_update_service.dart';

void main() {
  group('UdpTunnelCodec', () {
    test('round-trips 9-byte header and enforces WAN 1099B / LAN 1380B caps', () {
      final wanOk = Uint8List(UdpTunnelCodec.maxWanPayloadBytes);
      wanOk[0] = 0xAB;
      wanOk[wanOk.length - 1] = 0xCD;

      final encoded = UdpTunnelCodec.tryEncode(
        ruleId: 17,
        flowId: 0x01020304,
        flags: 0x02,
        payload: wanOk,
        transportRoute: 4,
      );
      expect(encoded, isNotNull);
      expect(encoded!.length, UdpTunnelCodec.headerBytes + wanOk.length);

      final decoded = UdpTunnelCodec.tryDecode(encoded);
      expect(decoded, isNotNull);
      expect(decoded!.ruleId, 17);
      expect(decoded.flowId, 0x01020304);
      expect(decoded.flags, 0x02);
      expect(decoded.payload, equals(wanOk));

      // Oversize WAN/Relay/IPv6 dropped
      final wanTooBig = Uint8List(UdpTunnelCodec.maxWanPayloadBytes + 1);
      expect(
        UdpTunnelCodec.tryEncode(
          ruleId: 1,
          flowId: 1,
          payload: wanTooBig,
          transportRoute: 3,
        ),
        isNull,
      );
      expect(
        UdpTunnelCodec.tryEncode(
          ruleId: 1,
          flowId: 1,
          payload: wanTooBig,
          transportRoute: 4,
        ),
        isNull,
      );

      // LAN IPv4 allows 1380B and drops 1381B
      final lanOk = Uint8List(UdpTunnelCodec.maxLanPayloadBytes);
      final lanTooBig = Uint8List(UdpTunnelCodec.maxLanPayloadBytes + 1);
      expect(
        UdpTunnelCodec.tryEncode(
          ruleId: 1,
          flowId: 1,
          payload: lanOk,
          transportRoute: 1,
        ),
        isNotNull,
      );
      expect(
        UdpTunnelCodec.tryEncode(
          ruleId: 1,
          flowId: 1,
          payload: lanTooBig,
          transportRoute: 1,
        ),
        isNull,
      );

      // Truncated frame fails decode
      expect(
        UdpTunnelCodec.tryDecode(encoded.sublist(0, encoded.length - 1)),
        isNull,
      );
    });
  });

  group('AuxTransferChannel 0-byte chunk parity', () {
    test('matches C# GetChunkCount: 0 bytes -> 0 chunks', () {
      expect(AuxTransferChannel.chunkCountForBytes(0), 0);
      expect(AuxTransferChannel.chunkCountForBytes(1), 1);
      expect(AuxTransferChannel.chunkCountForBytes(1160), 1);
      expect(AuxTransferChannel.chunkCountForBytes(1161), 2);
    });
  });

  group('PortMappingRule & PortMappingClient', () {
    test('deserializes legacy v1.3.0 JSON with safe TCP/loopback defaults', () {
      final legacy = PortMappingRule.fromJson(<String, dynamic>{
        'id': 'r1',
        'deviceId': '123456789',
        'name': 'WebUI',
        'localPort': 8080,
        'targetAddress': '127.0.0.1',
        'targetPort': 80,
      });
      expect(legacy, isNotNull);
      expect(legacy!.protocol, 'tcp');
      expect(legacy.isUdp, isFalse);
      expect(legacy.bindAddress, '127.0.0.1');
      expect(legacy.isWildcardBind, isFalse);
      expect(legacy.autoStart, isFalse);
      expect(legacy.openScheme, '');
    });

    test('round-trips UDP + 0.0.0.0 + autoStart + openScheme', () {
      const rule = PortMappingRule(
        id: 'r2',
        deviceId: '123456789',
        name: 'MC Bedrock',
        localPort: 19132,
        targetAddress: '192.168.1.50',
        targetPort: 19132,
        protocol: 'udp',
        bindAddress: '0.0.0.0',
        autoStart: true,
        openScheme: 'http',
      );
      final parsed = PortMappingRule.fromJson(rule.toJson());
      expect(parsed, isNotNull);
      expect(parsed!.isUdp, isTrue);
      expect(parsed.isWildcardBind, isTrue);
      expect(parsed.autoStart, isTrue);
      expect(parsed.openScheme, 'http');
    });

    test('fast-fails UDP rule on v1.3.0 host when peerSupportsUdpTunnel is false', () async {
      final ch = AuxTransferChannel(sendRaw: (_) => true);
      final client = PortMappingClient(
        channel: ch,
        peerSupportsUdpTunnel: false,
      );
      const udpRule = PortMappingRule(
        id: 'u1',
        deviceId: '123456789',
        name: 'UDP Test',
        localPort: 19132,
        targetAddress: '127.0.0.1',
        targetPort: 19132,
        protocol: 'udp',
      );
      final err = await client.start(udpRule);
      expect(err, isNotNull);
      expect(err, contains('UDP'));
      client.dispose();
      ch.dispose();
    });
  });

  group('FileWorkspaceClient part file fingerprint', () {
    test('produces deterministic .osmium-incoming-<16hex>.part path', () {
      final p1 = FileWorkspaceClient.computePartFilePath('/tmp/demo.zip', 4096, 1700000);
      final p2 = FileWorkspaceClient.computePartFilePath('/tmp/demo.zip', 4096, 1700000);
      final p3 = FileWorkspaceClient.computePartFilePath('/tmp/demo.zip', 4097, 1700000);
      expect(p1, equals(p2));
      expect(p1, isNot(equals(p3)));
      expect(p1, contains('.osmium-incoming-'));
      expect(p1, endsWith('.part'));
    });

    test('sanitizes Windows-illegal filename characters cleanly', () {
      expect(
        FileWorkspaceClient.sanitizeRemoteFileName('Shot_2026-12-07_07:31:00.png'),
        'Shot_2026-12-07_07_31_00.png',
      );
      expect(
        FileWorkspaceClient.sanitizeRemoteFileName('bad<>name.. '),
        'bad__name',
      );
      expect(
        FileWorkspaceClient.joinRemotePath('D:/', 'a:b.txt'),
        'D:/a_b.txt',
      );
    });
  });

  group('AuxTransferChannel streaming upload + SACK recovery', () {
    test('recovers when chunk 0 is dropped and chunk 1 is SACKed first', () async {
      late AuxTransferChannel sender;
      late AuxTransferChannel receiver;

      var droppedChunk0 = false;
      sender = AuxTransferChannel(
        sendRaw: (pkt) {
          // Drop the very first transmission of chunk 0 (kind == 12, seq == 0).
          if (!droppedChunk0 && pkt.length >= 13 && pkt[0] == 12) {
            final seq = ByteData.sublistView(pkt).getUint32(5, Endian.little);
            if (seq == 0) {
              droppedChunk0 = true;
              return true;
            }
          }
          receiver.handleIncomingPacket(Uint8List.fromList(pkt));
          return true;
        },
      );
      receiver = AuxTransferChannel(
        sendRaw: (pkt) {
          sender.handleIncomingPacket(Uint8List.fromList(pkt));
          return true;
        },
      );

      final received = BytesBuilder(copy: false);
      var committed = false;
      receiver.openWorkspaceSink = (grantId, wireTotalBytes) {
        if (grantId != 77) return null;
        return _MemorySink(
          onWrite: received.add,
          onCommit: () => committed = true,
        );
      };

      // 3 chunks (3000 bytes)
      final payload = Uint8List.fromList(List<int>.generate(3000, (i) => i & 0xFF));
      final ok = await sender.sendWorkspaceFileStream(
        workspaceGrant: 77,
        totalBytes: payload.length,
        readChunk: (offset, length) async =>
            Uint8List.sublistView(payload, offset, offset + length),
      );

      expect(droppedChunk0, isTrue);
      expect(ok, isTrue);
      expect(committed, isTrue);
      expect(received.toBytes(), equals(payload));

      sender.dispose();
      receiver.dispose();
    });
  });

  group('MobileUpdateService Osmium Plus version comparison', () {
    test('parses v1.3.0-plus.N tags and compares releases accurately', () {
      expect(MobileUpdateService.parseVersionTuple('v1.3.0-plus.3'), (1, 3, 0, 3));
      expect(MobileUpdateService.parseVersionTuple('1.3.0.3'), (1, 3, 0, 3));
      expect(MobileUpdateService.parseVersionTuple('v1.3.1'), (1, 3, 1, 0));

      expect(MobileUpdateService.isNewerTag('v1.3.0-plus.4', 'v1.3.0-plus.3'), isTrue);
      expect(MobileUpdateService.isNewerTag('v1.3.0-plus.3', 'v1.3.0-plus.3'), isFalse);
      expect(MobileUpdateService.isNewerTag('v1.3.0-plus.2', 'v1.3.0-plus.3'), isFalse);
      expect(MobileUpdateService.isNewerTag('v1.3.1-plus.1', 'v1.3.0-plus.9'), isTrue);
      expect(MobileUpdateService.isNewerTag('v1.3.1-plus.2', 'v1.3.1-plus.1'), isTrue);
    });
  });

  group('Headless Aux-Only bound auth tag parity', () {
    test('bindSignalingAuthTag matches OSM1-CONNECT-AUTH-V2 domain separator', () {
      final aesKey = Uint8List.fromList(List<int>.generate(32, (i) => i + 1));
      final authTag = Uint8List.fromList(List<int>.generate(32, (i) => 255 - i));
      final material = DerivedSessionMaterial(aesKey32: aesKey, authTag32: authTag);

      final expected = Uint8List.fromList(
        crypto.Hmac(crypto.sha256, aesKey).convert(<int>[
          ...ascii.encode('OSM1-CONNECT-AUTH-V2'),
          ...authTag,
        ]).bytes,
      );
      expect(material.bindSignalingAuthTag(), equals(expected));
    });
  });
}

class _MemorySink implements WorkspaceIncomingSink {
  _MemorySink({required this.onWrite, required this.onCommit});

  final void Function(Uint8List bytes) onWrite;
  final void Function() onCommit;

  @override
  void writeChunk(Uint8List bytes) => onWrite(bytes);

  @override
  Future<void> commit() async => onCommit();

  @override
  Future<void> abort({required bool keepPart}) async {}
}
