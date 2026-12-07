import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:osmium_mobile/core/models/device_identity.dart';
import 'package:osmium_mobile/core/models/osmium_settings.dart';
import 'package:osmium_mobile/services/engine/native_bindings.dart';
import 'package:osmium_mobile/services/engine/osmium_engine.dart';
import 'package:osmium_mobile/services/session/aux_channel.dart';
import 'package:osmium_mobile/services/session/community_relay_connection.dart';
import 'package:osmium_mobile/services/session/port_mapping_client.dart';
import 'package:osmium_mobile/services/signaling/signaling_client.dart';

class MobileAuxSessionHandle {
  MobileAuxSessionHandle({
    required this.sessionId,
    required this.targetDeviceId,
    required this.auxChannel,
    required this.portMapping,
    required this.peerSupportsUdpTunnel,
    required this.isHeadlessAuxOnly,
    required this.getTransportRoute,
    required this.onDispose,
  });

  final String sessionId;
  final String targetDeviceId;
  final AuxTransferChannel auxChannel;
  final PortMappingClient portMapping;
  final bool peerSupportsUdpTunnel;
  final bool isHeadlessAuxOnly;
  final int Function() getTransportRoute;
  final void Function(String? reason) onDispose;

  bool _disposed = false;
  bool get isDisposed => _disposed;
  bool get isRelay => getTransportRoute() == 4;

  final _endedCtrl = StreamController<String>.broadcast();
  Stream<String> get endedStream => _endedCtrl.stream;

  void notifyEnded(String reason) {
    if (!_endedCtrl.isClosed) {
      _endedCtrl.add(reason);
    }
  }

  void dispose([String? reason]) {
    if (_disposed) return;
    _disposed = true;
    onDispose(reason);
    unawaited(_endedCtrl.close());
  }
}

class MobileAuxSessionLease {
  MobileAuxSessionLease({
    required this.deviceId,
    required this.session,
    required this.onRelease,
  });

  final String deviceId;
  final MobileAuxSessionHandle session;
  final void Function() onRelease;
  bool _released = false;

  void release() {
    if (_released) return;
    _released = true;
    onRelease();
  }
}

class _DeviceAuxEntry {
  MobileAuxSessionHandle? videoBacked;
  MobileAuxSessionHandle? headless;
  int leaseCount = 0;
  String? lastAccessCode;
  bool lastSameAccount = false;
  Timer? idleTimer;
  Future<({bool ok, String error, MobileAuxSessionHandle? session})>?
      connecting;
}

/// Unified per-device Aux/UDP session manager on Android:
/// - Reuses an active RemoteSessionController when viewing that PC.
/// - Otherwise connects a headless Aux-Only session (zero video decoder/audio).
/// - Fast-fails v1.3.0 hosts with `PEER_UPGRADE_REQUIRED` when hdr.reserved bit 0x0001 is absent.
/// - Keeps a 60s idle grace timer and performs make-before-break handoff on video close.
class DeviceAuxSessionManager extends ChangeNotifier {
  DeviceAuxSessionManager({
    required this.signaling,
    required this.engine,
    required this.getSettings,
    required this.getLtoken,
    this.refreshLtoken,
  }) {
    if (Platform.isAndroid) {
      _tunnelEventSub = _tunnelEvents
          .receiveBroadcastStream()
          .listen(_handleTunnelEvent, onError: (_) {});
    }
  }

  static const String peerUpgradeRequiredCode = 'PEER_UPGRADE_REQUIRED';
  static const Duration idleGracePeriod = Duration(seconds: 60);
  static const MethodChannel _tunnelService =
      MethodChannel('com.osmium.mobile/tunnel_service');
  static const EventChannel _tunnelEvents =
      EventChannel('com.osmium.mobile/tunnel_events');

  final SignalingClient signaling;
  final OsmiumEngine engine;
  final OsmiumSettings Function() getSettings;
  final String Function() getLtoken;
  final Future<String?> Function()? refreshLtoken;

  final Map<String, _DeviceAuxEntry> _entries = <String, _DeviceAuxEntry>{};
  StreamSubscription<dynamic>? _tunnelEventSub;
  bool _disposed = false;

  void _handleTunnelEvent(dynamic event) {
    final name = event?.toString() ?? '';
    if (name == 'network_changed') {
      // D3 safety cutoff: stop all 0.0.0.0 LAN-shared rules on every active device.
      for (final entry in _entries.values) {
        entry.videoBacked?.portMapping.stopAllWildcardBindings();
        entry.headless?.portMapping.stopAllWildcardBindings();
      }
      notifyListeners();
    } else if (name == 'disconnect_all' || name == 'service_timeout') {
      disconnectAllHeadless();
    }
  }

  void disconnectAllHeadless() {
    for (final entry in _entries.values) {
      entry.idleTimer?.cancel();
      entry.headless?.dispose('user_disconnect_all');
      entry.headless = null;
      entry.leaseCount = 0;
    }
    unawaited(syncForegroundService());
    notifyListeners();
  }

  Future<void> syncForegroundService() async {
    if (!Platform.isAndroid) return;
    var activeMappings = 0;
    for (final entry in _entries.values) {
      activeMappings += entry.headless?.portMapping.activeRuleCount ?? 0;
    }
    final activeSessions = activeHeadlessCount;
    if (activeMappings > 0 || activeSessions > 0) {
      try {
        await _tunnelService.invokeMethod<bool>('startOrUpdate', <String, dynamic>{
          'title': 'Osmium Plus 后台通道运行中',
          'body': activeMappings > 0
              ? '活跃端口转发：$activeMappings 条 · 后台会话：$activeSessions'
              : '正在保持后台文件传输与端口转发连接',
        });
      } catch (_) {}
    } else {
      try {
        await _tunnelService.invokeMethod<bool>('stop');
      } catch (_) {}
    }
  }

  static Future<bool> openUrlExternally(String url) async {
    try {
      return await _tunnelService.invokeMethod<bool>(
            'openUrl',
            <String, dynamic>{'url': url},
          ) ??
          false;
    } catch (_) {
      return false;
    }
  }

  static String _norm(String deviceId) =>
      DeviceIdentity.normalizeDeviceId(deviceId);

  MobileAuxSessionHandle? getActiveSession(String deviceId) {
    final entry = _entries[_norm(deviceId)];
    if (entry == null) return null;
    if (entry.videoBacked != null && !entry.videoBacked!.isDisposed) {
      return entry.videoBacked;
    }
    if (entry.headless != null && !entry.headless!.isDisposed) {
      return entry.headless;
    }
    return null;
  }

  int get activeHeadlessCount => _entries.values
      .where((e) => e.headless != null && !e.headless!.isDisposed)
      .length;

  void registerActiveVideoSession(
    String deviceId,
    MobileAuxSessionHandle videoSession,
  ) {
    final key = _norm(deviceId);
    if (key.isEmpty) return;
    final entry = _entries.putIfAbsent(key, _DeviceAuxEntry.new);
    entry.videoBacked = videoSession;
    entry.idleTimer?.cancel();
    entry.idleTimer = null;
    notifyListeners();
  }

  Future<void> unregisterActiveVideoSession(
    String deviceId,
    MobileAuxSessionHandle closingVideo,
  ) async {
    final key = _norm(deviceId);
    final entry = _entries[key];
    if (entry == null || !identical(entry.videoBacked, closingVideo)) return;

    final needHandoff =
        !_disposed &&
        entry.leaseCount > 0 &&
        (entry.headless == null || entry.headless!.isDisposed);

    if (needHandoff) {
      final res = await _connectHeadlessAux(
        targetDeviceId: key,
        accessCode: entry.lastAccessCode,
        sameAccountConnect: entry.lastSameAccount,
      );
      if (res.ok && res.session != null) {
        entry.headless = res.session;
        _hookHeadlessEnded(key, entry, res.session!);
      }
    }

    if (identical(entry.videoBacked, closingVideo)) {
      entry.videoBacked = null;
    }
    notifyListeners();
  }

  Future<({bool ok, String error, MobileAuxSessionLease? lease})> acquire({
    required String deviceId,
    String? accessCode,
    bool sameAccountConnect = false,
  }) async {
    if (_disposed) {
      return (ok: false, error: 'Session manager disposed', lease: null);
    }
    final key = _norm(deviceId);
    if (key.isEmpty) {
      return (ok: false, error: 'Invalid device ID', lease: null);
    }
    final entry = _entries.putIfAbsent(key, _DeviceAuxEntry.new);
    entry.lastAccessCode = accessCode;
    entry.lastSameAccount = sameAccountConnect;
    entry.idleTimer?.cancel();
    entry.idleTimer = null;

    final existing = getActiveSession(key);
    if (existing != null) {
      entry.leaseCount++;
      return (
        ok: true,
        error: '',
        lease: MobileAuxSessionLease(
          deviceId: key,
          session: existing,
          onRelease: () => _releaseLease(key, entry),
        ),
      );
    }

    entry.connecting ??= _connectHeadlessAux(
      targetDeviceId: key,
      accessCode: accessCode,
      sameAccountConnect: sameAccountConnect,
    );
    final res = await entry.connecting!;
    entry.connecting = null;

    if (!res.ok || res.session == null) {
      return (ok: false, error: res.error, lease: null);
    }

    entry.headless = res.session;
    entry.leaseCount++;
    _hookHeadlessEnded(key, entry, res.session!);
    notifyListeners();
    return (
      ok: true,
      error: '',
      lease: MobileAuxSessionLease(
        deviceId: key,
        session: res.session!,
        onRelease: () => _releaseLease(key, entry),
      ),
    );
  }

  void _hookHeadlessEnded(
    String key,
    _DeviceAuxEntry entry,
    MobileAuxSessionHandle handle,
  ) {
    handle.endedStream.listen((_) {
      if (identical(entry.headless, handle)) {
        entry.headless = null;
        notifyListeners();
      }
    });
  }

  void _releaseLease(String key, _DeviceAuxEntry entry) {
    if (entry.leaseCount > 0) entry.leaseCount--;
    if (entry.leaseCount == 0 &&
        entry.headless != null &&
        !entry.headless!.isDisposed) {
      entry.idleTimer?.cancel();
      entry.idleTimer = Timer(idleGracePeriod, () {
        if (entry.leaseCount == 0 && entry.headless != null) {
          final h = entry.headless!;
          entry.headless = null;
          h.dispose('utility_idle_timeout');
          notifyListeners();
        }
      });
    }
  }

  Future<({bool ok, String error, MobileAuxSessionHandle? session})>
      _connectHeadlessAux({
    required String targetDeviceId,
    required String? accessCode,
    required bool sameAccountConnect,
  }) async {
    if (signaling.state != SignalingConnectionState.connected) {
      return (ok: false, error: 'Signaling server is offline', session: null);
    }
    if (!engine.isAvailable) {
      return (ok: false, error: 'Native engine unavailable', session: null);
    }

    final settings = getSettings();
    final rng = Random.secure();
    final sessionToken = Uint8List.fromList(
      List<int>.generate(16, (_) => rng.nextInt(256)),
    );
    final sessionId = sessionToken
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join();

    final keyPair = engine.generateKeyPair();
    if (keyPair == null) {
      return (ok: false, error: 'Failed to generate ECDH keypair', session: null);
    }

    Pointer<Void>? transport;
    Pointer<Void>? sessionHandle;
    WebSocket? relayWs;
    Timer? relayPumpTimer;
    Timer? eventPollTimer;
    bool handedOff = false;
    bool bridgeReached = false;

    final challengeCompleter = Completer<ConnectChallengeEvent>();
    final rejectCompleter = Completer<ConnectRejectEvent>();
    final bridgeCompleter = Completer<BridgeReadyEvent>();
    final relayCompleter = Completer<RelayFallbackEvent>();

    final subChallenge = signaling.challengeStream.listen((e) {
      if (e.sessionId == sessionId && !challengeCompleter.isCompleted) {
        challengeCompleter.complete(e);
      }
    });
    final subReject = signaling.rejectStream.listen((e) {
      if (e.sessionId == sessionId && !rejectCompleter.isCompleted) {
        rejectCompleter.complete(e);
      }
    });
    final subBridge = signaling.bridgeReadyStream.listen((e) {
      if (e.sessionId == sessionId && !bridgeCompleter.isCompleted) {
        bridgeCompleter.complete(e);
      }
    });
    final subRelay = signaling.relayFallbackStream.listen((e) {
      if (e.sessionId == sessionId &&
          e.channel.toLowerCase() != 'audio' &&
          !relayCompleter.isCompleted) {
        relayCompleter.complete(e);
      }
    });

    try {
      final relayOnly = settings.connectionMode == RemoteConnectionMode.relayOnly;
      var ltoken = getLtoken();
      if (sameAccountConnect &&
          (ltoken.isEmpty || !signaling.isAccountAuthenticated) &&
          refreshLtoken != null) {
        final refreshed = await refreshLtoken!();
        if (refreshed != null && refreshed.isNotEmpty) {
          ltoken = refreshed;
        } else {
          ltoken = getLtoken();
        }
      }
      final sent = signaling.sendConnectRequest(
        sessionId: sessionId,
        targetDeviceId: targetDeviceId,
        clientPublicKeyBase64: base64Encode(keyPair.publicKeySpkiDer),
        enableEncryption: settings.enableEncryption,
        ltoken: ltoken,
        sameAccountConnect: sameAccountConnect,
        viewOnly: false,
        relayOnly: relayOnly,
        auxOnly: true,
      );
      if (!sent) {
        return (ok: false, error: 'Failed to send connect request', session: null);
      }

      final firstEvent = await Future.any<Object>([
        challengeCompleter.future,
        rejectCompleter.future,
      ]).timeout(const Duration(seconds: 18));

      if (firstEvent is ConnectRejectEvent) {
        return (
          ok: false,
          error: firstEvent.reason.isNotEmpty ? firstEvent.reason : firstEvent.code,
          session: null,
        );
      }
      final challenge = firstEvent as ConnectChallengeEvent;
      final effectiveRelayOnly = relayOnly || challenge.relayOnly;
      final effectiveEncrypt = challenge.enableEncryption || settings.enableEncryption;

      final sameSecret = challenge.sameAccountAuthSecret ?? '';
      final effectiveCode = sameSecret.isNotEmpty
          ? sameSecret
          : (accessCode ?? '');
      final material = engine.deriveSessionMaterial(
        keyHandle: keyPair.handle,
        peerPubSpkiDer: base64Decode(challenge.hostPublicKeyBase64),
        sessionToken16: sessionToken,
        challengeNonce: base64Decode(challenge.hostChallengeNonceBase64),
        accessCode: effectiveCode,
      );
      if (material == null) {
        return (ok: false, error: 'Failed to derive session keys', session: null);
      }

      final stunHost = challenge.stunHost.isNotEmpty
          ? challenge.stunHost
          : signaling.advertisedStunHost;
      final stunPort = challenge.stunPort > 0
          ? challenge.stunPort
          : signaling.advertisedStunPort;

      final created = effectiveRelayOnly
          ? engine.createTransport(stunHost: null, stunPort: 0)
          : engine.createTransport(stunHost: stunHost, stunPort: stunPort);
      if (created == null) {
        return (ok: false, error: 'Failed to create transport', session: null);
      }
      transport = created.handle;
      final localCandidatesJson = effectiveRelayOnly ? '[]' : created.candidatesJson;

      final signalingTag = challenge.boundAuth
          ? material.bindSignalingAuthTag()
          : material.authTag32;

      signaling.sendConnectAuth(
        sessionId: sessionId,
        targetDeviceId: targetDeviceId,
        authTagBase64: base64Encode(signalingTag),
        candidatesJson: localCandidatesJson,
        audioCandidatesJson: '[]',
      );

      final bridgeOrReject = await Future.any<Object>([
        bridgeCompleter.future,
        rejectCompleter.future,
      ]).timeout(const Duration(seconds: 18));

      if (bridgeOrReject is ConnectRejectEvent) {
        return (
          ok: false,
          error: bridgeOrReject.reason.isNotEmpty
              ? bridgeOrReject.reason
              : bridgeOrReject.code,
          session: null,
        );
      }
      final bridge = bridgeOrReject as BridgeReadyEvent;
      bridgeReached = true;

      engine.setTransportPunchHint(
        transport: transport,
        punchDelayMs: bridge.punchDelayMs,
        samePublicNetwork: bridge.samePublicNetwork,
      );
      engine.configureTransportCrypto(
        transport: transport,
        aesKey32: material.aesKey32,
        enabled: effectiveEncrypt,
      );

      var route = 0;
      var connected = false;
      final transportAddr = transport.address;

      if (!effectiveRelayOnly &&
          localCandidatesJson != '[]' &&
          bridge.candidatesJson.isNotEmpty &&
          bridge.candidatesJson != '[]') {
        final punch = await Isolate.run(() {
          final e = OsmiumEngine();
          return e.connectPeerP2P(
            transport: Pointer<Void>.fromAddress(transportAddr),
            sessionToken16: sessionToken,
            peerCandidatesJson: bridge.candidatesJson,
            timeoutMs: 4200,
          );
        });
        if (punch.success) {
          connected = true;
          route = punch.route;
        }
      }

      Uri buildRelayUri({
        required String relayPath,
        required String relayToken,
        String? routeId,
      }) {
        final trimmed = relayPath.trim();
        final query = <String, String>{
          'sessionId': sessionId,
          'role': 'client',
          if (routeId == null || routeId.isEmpty)
            'token': relayToken
          else
            'routeId': routeId,
          'flow': '1',
        };
        if (trimmed.startsWith('wss://') ||
            trimmed.startsWith('ws://') ||
            trimmed.startsWith('https://') ||
            trimmed.startsWith('http://')) {
          final parsed = Uri.parse(trimmed);
          final wsScheme = (parsed.scheme == 'http' || parsed.scheme == 'ws')
              ? 'ws'
              : 'wss';
          final normalizedPath = parsed.path.isEmpty || parsed.path == '/'
              ? '/relay'
              : parsed.path;
          return parsed.replace(
            scheme: wsScheme,
            path: normalizedPath,
            queryParameters: query,
          );
        }
        final baseUri = Uri.parse(
          SignalingClient.normalizeServerUrl(signaling.serverUrl),
        );
        final normalizedPath = trimmed.isEmpty
            ? '/relay'
            : (trimmed.startsWith('/') ? trimmed : '/$trimmed');
        return baseUri.replace(path: normalizedPath, queryParameters: query);
      }

      Future<bool> connectRelay() async {
        if (settings.connectionMode == RemoteConnectionMode.directOnly) {
          return false;
        }
        RelayFallbackEvent? allocation;
        var token = bridge.relayToken;
        var path = bridge.relayPath.isNotEmpty ? bridge.relayPath : '/relay';
        if (token.isEmpty) {
          signaling.sendRelayFallback(sessionId: sessionId);
          try {
            final rf = await relayCompleter.future
                .timeout(const Duration(seconds: 12));
            if (rf.unavailable) return false;
            allocation = rf;
            token = rf.relayToken;
            if (rf.relayPath.isNotEmpty) path = rf.relayPath;
          } catch (_) {}
        }
        if (token.isEmpty || transport == null) return false;
        final activeTransport = transport;
        final uri = buildRelayUri(
          relayPath: path,
          relayToken: token,
          routeId: allocation?.routeId,
        );
        final headers = relayAdmissionHeaders(allocation, token);
        try {
          final ws = await openVerifiedRelaySocket(
            uri,
            allocation?.node?.address,
            () => WebSocket.connect(uri.toString(), headers: headers),
            headers,
          );
          relayWs = ws;
          final inbound = await authenticateRelayNode(signaling, ws, allocation);

          var bound = false;
          bool bindNative() {
            if (!bound) {
              if (!engine.enableRelay(
                transport: activeTransport,
                sessionToken16: sessionToken,
                label: 'aux-relay',
              )) {
                return false;
              }
              bound = true;
            }
            return true;
          }

          final peerReady = Completer<bool>();
          var mediaAllowed = allocation == null;
          var flowControl = false;
          var receivedBytes = 0;
          var lastAckBytes = 0;
          var lastAckMs = 0;
          final ackClock = Stopwatch()..start();

          if (allocation == null) {
            if (!peerReady.isCompleted) peerReady.complete(bindNative());
          }

          inbound.listen(
            (dynamic data) {
              if (!identical(relayWs, ws)) return;
              if (data is String) {
                try {
                  final map = jsonDecode(data) as Map<String, dynamic>;
                  if (map['type'] == 'relay_peer_ready' &&
                      (allocation == null ||
                          map['routeId'] == allocation.routeId)) {
                    mediaAllowed = true;
                    flowControl = map['flowControl'] == true;
                    if (!peerReady.isCompleted) {
                      peerReady.complete(bindNative());
                    }
                  }
                } catch (_) {}
              } else if (data is List<int>) {
                if (!peerReady.isCompleted && data.length >= 10) {
                  mediaAllowed = true;
                  peerReady.complete(bindNative());
                }
                if (!mediaAllowed || !bound) return;
                final bytes =
                    data is Uint8List ? data : Uint8List.fromList(data);
                engine.pushRelayBatch(activeTransport, bytes);
                receivedBytes += bytes.length;
                final now = ackClock.elapsedMilliseconds;
                if (flowControl &&
                    ws.readyState == WebSocket.open &&
                    (lastAckBytes == 0 ||
                        now - lastAckMs >= 20 ||
                        receivedBytes - lastAckBytes >= 32 * 1024)) {
                  try {
                    ws.add('{"type":"relay_ack","bytes":$receivedBytes}');
                  } catch (_) {}
                  lastAckBytes = receivedBytes;
                  lastAckMs = now;
                }
              }
            },
            onError: (_) {
              if (!peerReady.isCompleted) peerReady.complete(false);
            },
            onDone: () {
              if (!peerReady.isCompleted) peerReady.complete(false);
            },
            cancelOnError: true,
          );

          relayPumpTimer?.cancel();
          relayPumpTimer = Timer.periodic(const Duration(milliseconds: 4), (_) {
            if (!mediaAllowed ||
                !identical(relayWs, ws) ||
                ws.readyState != WebSocket.open) {
              return;
            }
            final batch = BytesBuilder(copy: false);
            var count = 0;
            while (count < 32) {
              final pkt = engine.pollRelayOutgoing(activeTransport);
              if (pkt == null || pkt.isEmpty) break;
              final hdr = ByteData(2)..setUint16(0, pkt.length, Endian.little);
              batch.add(hdr.buffer.asUint8List());
              batch.add(pkt);
              count++;
              if (batch.length >= 32 * 1024) break;
            }
            if (batch.length > 0) {
              try {
                ws.add(batch.takeBytes());
              } catch (_) {}
            }
          });

          final ready = await peerReady.future.timeout(
            const Duration(seconds: 12),
            onTimeout: () {
              if (!identical(relayWs, ws)) return false;
              mediaAllowed = true;
              return bindNative();
            },
          );
          if (!ready) {
            if (allocation != null) {
              signaling.sendRelayRouteStatus(
                allocation,
                'failed',
                reason: 'peer_ready_timeout',
              );
            }
            relayPumpTimer?.cancel();
            relayPumpTimer = null;
            unawaited(ws.close());
            if (identical(relayWs, ws)) relayWs = null;
            return false;
          }
          if (allocation != null) {
            signaling.sendRelayRouteStatus(allocation, 'connected');
          }
          route = 4;
          return true;
        } catch (_) {
          if (allocation != null) {
            signaling.sendRelayRouteStatus(
              allocation,
              'failed',
              reason: 'relay_unreachable',
            );
          }
          return false;
        }
      }

      if (!connected) {
        connected = await connectRelay();
      }
      if (!connected) {
        return (ok: false, error: 'Failed to connect utility transport', session: null);
      }

      final useKcp = bridge.kcpEnabled && route != 4;
      engine.setTransportKcpEnabled(transport: transport, enabled: useKcp);

      const reqFlags = NativeBindings.kAuthReservedAuxOnly |
          NativeBindings.kAuthReservedUdpTunnel;
      var auth = await Isolate.run(() {
        final e = OsmiumEngine();
        return e.authenticateClientEx(
          transport: Pointer<Void>.fromAddress(transportAddr),
          authTag32: material.authTag32,
          requestReservedFlags: reqFlags,
          timeoutMs: route == 4 ? 10000 : 5000,
        );
      });

      if (auth.$1 == 0 && route != 4 && await connectRelay()) {
        engine.setTransportKcpEnabled(transport: transport, enabled: false);
        auth = await Isolate.run(() {
          final e = OsmiumEngine();
          return e.authenticateClientEx(
            transport: Pointer<Void>.fromAddress(transportAddr),
            authTag32: material.authTag32,
            requestReservedFlags: reqFlags,
            timeoutMs: 10000,
          );
        });
      }

      if (auth.$1 == -1) {
        return (ok: false, error: auth.$3.isNotEmpty ? auth.$3 : 'Incorrect access code', session: null);
      }
      if (auth.$1 != 1) {
        return (ok: false, error: 'Authentication timed out', session: null);
      }

      final peerFlags = auth.$2;
      if ((peerFlags & NativeBindings.kAuthReservedAuxOnly) == 0) {
        signaling.sendSessionEnd(
          sessionId: sessionId,
          targetDeviceId: targetDeviceId,
          reason: peerUpgradeRequiredCode,
          failed: true,
        );
        bridgeReached = false;
        return (ok: false, error: peerUpgradeRequiredCode, session: null);
      }

      sessionHandle = engine.startAuxSession(transport: transport);
      if (sessionHandle == null) {
        return (ok: false, error: 'Failed to start native Aux-Only session', session: null);
      }
      signaling.sendSessionConfirm(sessionId: sessionId);

      final ownedTransport = transport;
      final ownedSession = sessionHandle;
      final auxChannel = AuxTransferChannel(
        sendRaw: (bytes) => engine.sendAuxData(ownedSession, bytes),
        sendUdpTunnel: (bytes) => engine.sendUdpTunnelData(ownedSession, bytes),
        getTransportRoute: () => engine.getTransportRoute(ownedTransport),
        reliableUnderlyingTransport: route == 4 || useKcp,
      );
      final peerSupportsUdp =
          (peerFlags & NativeBindings.kAuthReservedUdpTunnel) != 0;
      final portMapping = PortMappingClient(
        channel: auxChannel,
        peerSupportsUdpTunnel: peerSupportsUdp,
      )..listen();
      auxChannel.sendFeatureConfig(
        sharedClipboard: false,
        fileTransfer: true,
        maxFileMb: 4096,
      );

      late final MobileAuxSessionHandle handle;
      eventPollTimer = Timer.periodic(const Duration(milliseconds: 16), (_) {
        for (var i = 0; i < 32; i++) {
          final ev = engine.pollEvent(ownedSession);
          if (ev == null) break;
          switch (ev.type) {
            case 3:
              auxChannel.handleIncomingPacket(ev.payload);
              break;
            case NativeBindings.kEventUdpTunnelData:
              auxChannel.handleIncomingUdpTunnelPacket(ev.payload);
              break;
            case 4:
              final reason = utf8.decode(ev.payload, allowMalformed: true);
              handle.notifyEnded(reason.isNotEmpty ? reason : 'Disconnected');
              handle.dispose();
              return;
          }
        }
      });

      handle = MobileAuxSessionHandle(
        sessionId: sessionId,
        targetDeviceId: targetDeviceId,
        auxChannel: auxChannel,
        portMapping: portMapping,
        peerSupportsUdpTunnel:
            (peerFlags & NativeBindings.kAuthReservedUdpTunnel) != 0,
        isHeadlessAuxOnly: true,
        getTransportRoute: () => engine.getTransportRoute(ownedTransport),
        onDispose: (reason) {
          eventPollTimer?.cancel();
          relayPumpTimer?.cancel();
          portMapping.dispose();
          auxChannel.dispose();
          engine.stopSession(ownedSession);
          unawaited(relayWs?.close());
          engine.closeTransport(ownedTransport);
          engine.destroyTransport(ownedTransport);
          signaling.sendSessionEnd(
            sessionId: sessionId,
            targetDeviceId: targetDeviceId,
            reason: reason ?? 'utility_client_closed',
            failed: false,
          );
        },
      );

      handedOff = true;
      return (ok: true, error: '', session: handle);
    } catch (e) {
      return (ok: false, error: e.toString(), session: null);
    } finally {
      engine.destroyKeyPair(keyPair.handle);
      await subChallenge.cancel();
      await subReject.cancel();
      await subBridge.cancel();
      await subRelay.cancel();
      if (!handedOff) {
        eventPollTimer?.cancel();
        relayPumpTimer?.cancel();
        unawaited(relayWs?.close());
        if (bridgeReached) {
          signaling.sendSessionEnd(
            sessionId: sessionId,
            targetDeviceId: targetDeviceId,
            reason: 'utility_connect_failed',
            failed: true,
          );
        }
        if (sessionHandle != null) engine.stopSession(sessionHandle);
        if (transport != null) {
          engine.closeTransport(transport);
          engine.destroyTransport(transport);
        }
      }
    }
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    unawaited(_tunnelEventSub?.cancel());
    for (final entry in _entries.values) {
      entry.idleTimer?.cancel();
      entry.headless?.dispose('app_shutdown');
    }
    _entries.clear();
    super.dispose();
  }
}
