
import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import 'package:osmium_mobile/core/constants/osmium_constants.dart';
import 'package:osmium_mobile/core/models/account_models.dart';
import 'package:osmium_mobile/core/models/device_identity.dart';
import 'package:osmium_mobile/core/models/host_status.dart';
import 'package:osmium_mobile/core/models/osmium_settings.dart';
import 'package:osmium_mobile/core/models/port_mapping_rule.dart';
import 'package:osmium_mobile/core/models/remote_session_profile.dart';
import 'package:osmium_mobile/services/engine/native_bindings.dart';
import 'package:osmium_mobile/services/engine/osmium_engine.dart';
import 'package:osmium_mobile/services/engine/platform_bridge.dart';
import 'package:osmium_mobile/services/signaling/signaling_client.dart';
import 'package:osmium_mobile/services/session/aux_channel.dart';
import 'package:osmium_mobile/services/session/community_relay_connection.dart';
import 'package:osmium_mobile/services/session/port_mapping_client.dart';
import 'package:osmium_mobile/core/i18n/osmium_l10n.dart';

/// How long "punch only" / "direct only" keep their promise before behaving like Auto.
const Duration strictModeGrace = Duration(seconds: 2);

enum SessionPhase {
  idle,
  requesting,
  authenticating,
  negotiatingTransport,
  connectingRelay,
  startingStream,
  streaming,
  ended,
  failed,
}

class SessionConnectRequest {
  const SessionConnectRequest({
    required this.targetDeviceId,
    required this.targetDeviceName,
    this.accessCode = '',
    this.sameAccount = false,
    this.viewOnly = false,
    this.extendedDisplay = false,
    this.extendedDisplayWidth = 0,
    this.extendedDisplayHeight = 0,
    this.extendedDisplayRefreshRate = 0,
    this.extendedDisplayInviteId = '',
  });

  final String targetDeviceId;
  final String targetDeviceName;
  final String accessCode;
  final bool sameAccount;
  final bool viewOnly;
  final bool extendedDisplay;
  final int extendedDisplayWidth;
  final int extendedDisplayHeight;
  final int extendedDisplayRefreshRate;
  final String extendedDisplayInviteId;
}

/// Runs one FFI call that owns a native transport. Production defers it to a
/// worker isolate; tests run it inline against a fake engine.
typedef TransportOpRunner = Future<T> Function<T>(
  int transportAddr,
  FutureOr<T> Function() op,
);

/// Runs a transport-independent FFI call (STUN gather / socket bind).
typedef EngineOpRunner = Future<T> Function<T>(FutureOr<T> Function() op);

Future<T> _defaultTransportOpRunner<T>(
  int transportAddr,
  FutureOr<T> Function() op,
) => Isolate.run(op);

Future<T> _defaultEngineOpRunner<T>(FutureOr<T> Function() op) =>
    Isolate.run(op);

// Isolate.run copies the closure's entire captured context. A closure created
// inside `_connect` drags along its completers and subscriptions, which are
// unsendable, so worker-isolate ops are built here and capture only arguments.
(int, String)? Function() _createTransportOp(
  OsmiumEngine Function() engineFactory,
  String? stunHost,
  int stunPort,
) => () {
  final created = engineFactory().createTransport(
    stunHost: stunHost,
    stunPort: stunPort,
  );
  if (created == null) return null;
  return (created.handle.address, created.candidatesJson);
};

(int, String)? Function() _createLocalTransportOp(
  OsmiumEngine Function() engineFactory,
) => () {
  final created = engineFactory().createLocalTransport();
  if (created == null) return null;
  return (created.handle.address, created.candidatesJson);
};

(bool, int, String) Function() _connectPeerOp(
  OsmiumEngine Function() engineFactory,
  int transportAddr,
  Uint8List sessionToken,
  String peerCandidatesJson,
  int timeoutMs,
) => () {
  final res = engineFactory().connectPeerP2P(
    transport: Pointer<Void>.fromAddress(transportAddr),
    sessionToken16: sessionToken,
    peerCandidatesJson: peerCandidatesJson,
    timeoutMs: timeoutMs,
  );
  return (res.success, res.route, res.endpoint);
};

(int, String) Function() _authenticateOp(
  OsmiumEngine Function() engineFactory,
  int transportAddr,
  Uint8List authTag,
  OsmiumSettings settings,
  int timeoutMs,
) =>
    () => engineFactory().authenticateClient(
      transport: Pointer<Void>.fromAddress(transportAddr),
      authTag32: authTag,
      settings: settings,
      timeoutMs: timeoutMs,
    );

/// Shows the security captcha for a connect challenge; resolves true once the
/// server marked it solved.
typedef ConnectCaptchaSolver = Future<bool> Function(
  AccountChallengeInfo challenge,
);

String get _accountRequiredText =>
    OsmiumI18n.current.onlySignedInAccountsInGoodStandingCanStartARemot;
String get _captchaRequiredText =>
    OsmiumI18n.current.youVeReachedTheDailyRemoteSessionSecurityThresho;

/// Mirrors Windows `P2PCoordinator.FormatReject` (zh-CN strings).
String formatConnectReject(ConnectRejectEvent rej) {
  switch (int.tryParse(rej.code.trim())) {
    case OsmiumErrorCode.accountAuthRequired:
      return _accountRequiredText;
    case OsmiumErrorCode.accountLocked:
      return OsmiumI18n.current.thisAccountIsLockedUnlockItFirst;
    case OsmiumErrorCode.blacklistedByHost:
      return OsmiumI18n.current.theHostAccountBlockedYouSoYouCanTStartARemoteSes;
    case OsmiumErrorCode.captchaRequired:
      return _captchaRequiredText;
    case OsmiumErrorCode.connectCooldown:
      final waitSeconds = max(1, (max(1000, rej.cooldownMs) / 1000).ceil());
      return OsmiumI18n.current.tooManyAttemptsWait(waitSeconds);
    case OsmiumErrorCode.deviceOffline:
      return OsmiumI18n.current.theTargetDeviceIsOffline;
    case OsmiumErrorCode.remoteDisabled:
      return OsmiumI18n.current.remoteControlIsDisabledOnTheTargetDevice;
    case OsmiumErrorCode.selfConnect:
      return OsmiumI18n.current.youCanTConnectToThisDeviceItself;
    case OsmiumErrorCode.rateLimited:
      return OsmiumI18n.current.tooManyRequestsTryAgainLater;
  }

  // Host-originated string codes; the host sends English reasons.
  switch (rej.code.trim().toUpperCase()) {
    case 'REMOTE_DISABLED':
      return OsmiumI18n.current.remoteControlIsDisabledOnTheTargetDevice;
    case 'ENCRYPTION_MISMATCH':
      return OsmiumI18n.current.encryptionSettingsDonTMatchTheHostAndTheControll;
    case 'INVALID_ACCESS_CODE':
      return OsmiumI18n.current.incorrectAccessCodeTheHostDeclinedTheConnection;
    case 'HOST_BUSY':
      return OsmiumI18n.current.anotherDeviceIsAlreadyControllingTheTarget;
    case 'USER_DECLINED':
      return OsmiumI18n.current.theOtherSideDeclinedThisConnection;
    case 'VIRTUAL_DISPLAY_DRIVER_UNAVAILABLE':
      return OsmiumI18n.current.thePcDoesnTHaveTheVirtualExtendedDisplayDriverYe;
    case 'VIRTUAL_DISPLAY_PLUG_FAILED':
      return OsmiumI18n.current.thePcCouldnTCreateTheVirtualExtendedDisplayPleas;
    case 'EXTENDED_DISPLAY_SAME_ACCOUNT_REQUIRED':
      return OsmiumI18n.current.wirelessExtendedDisplayOnlyWorksBetweenDevicesOn;
    case 'EXTENDED_DISPLAY_UNSUPPORTED_PLATFORM':
      return OsmiumI18n.current.theTargetDeviceDoesnTSupportWirelessExtendedDisp;
    case 'HOST_START_FAILED':
      return OsmiumI18n.current.thePcCouldnTStartExtendedScreenStreaming;
  }

  if (rej.reason.trim().isNotEmpty) return rej.reason.trim();
  return rej.code.trim().isEmpty ? OsmiumI18n.current.theHostDeclinedTheConnection : OsmiumI18n.current.connectionDeclinedWithCode(rej.code.trim());
}

class RemoteSessionController extends ChangeNotifier {
  RemoteSessionController({
    required this.engine,
    required this.platformBridge,
    required this.signaling,
    required OsmiumSettings initialSettings,
    RemoteSessionProfile? profile,
    this.onProfileChanged,
    this.solveCaptcha,
    this.refreshAuthToken,
    this.onDesktopWallpaperReceived,
    OsmiumEngine Function()? isolateEngineFactory,
    TransportOpRunner? transportOpRunner,
    EngineOpRunner? engineOpRunner,
  }) : _settings = initialSettings,
       profile = profile ?? RemoteSessionProfile(),
       _isolateEngineFactory = isolateEngineFactory ?? OsmiumEngine.new,
       _transportOpRunner = transportOpRunner ?? _defaultTransportOpRunner,
       _engineOpRunner = engineOpRunner ?? _defaultEngineOpRunner {}

  final OsmiumEngine engine;
  final PlatformBridge platformBridge;
  final SignalingClient signaling;

  final ConnectCaptchaSolver? solveCaptcha;
  final Future<String?> Function()? refreshAuthToken;
  final void Function(String deviceId, Uint8List wallpaperBytes)?
  onDesktopWallpaperReceived;
  final OsmiumEngine Function() _isolateEngineFactory;
  final TransportOpRunner _transportOpRunner;
  final EngineOpRunner _engineOpRunner;

  OsmiumSettings _settings;
  OsmiumSettings get settings => _settings;

  /// Choices from earlier sessions with this host; updated as the user changes them.
  final RemoteSessionProfile profile;
  final void Function(RemoteSessionProfile profile)? onProfileChanged;
  bool _profileRestored = false;

  void _saveProfile() => onProfileChanged?.call(profile);

  SessionPhase _phase = SessionPhase.idle;
  SessionPhase get phase => _phase;

  String _statusText = '';
  String get statusText => _statusText;

  String? _errorMessage;
  String? get errorMessage => _errorMessage;

  AccountChallengeInfo? _pendingCaptcha;
  AccountChallengeInfo? get pendingCaptcha => _pendingCaptcha;

  SessionConnectRequest? _request;
  SessionConnectRequest? get request => _request;
  bool get isExtendedDisplay =>
      _request?.extendedDisplay == true || _hostStatus.extendedDisplay;

  static ({int width, int height, int refreshRate})
  resolveNativeExtendedDisplaySpec() {
    try {
      final views = PlatformDispatcher.instance.views;
      if (views.isNotEmpty) {
        final view = views.first;
        final phys = view.physicalSize;
        final rawW = phys.width.round();
        final rawH = phys.height.round();
        if (rawW > 0 && rawH > 0) {
          final w = max(rawW, rawH).clamp(320, OsmiumConstants.maxStreamWidth) & ~1;
          final h = min(rawW, rawH).clamp(320, OsmiumConstants.maxStreamHeight) & ~1;
          final rawHz = view.display.refreshRate.round();
          final hz = (rawHz > 0 ? rawHz : 60).clamp(30, OsmiumConstants.maxStreamFps);
          return (width: w, height: h, refreshRate: hz);
        }
      }
    } catch (_) {}
    return (width: 1920, height: 1080, refreshRate: 60);
  }

  String _sessionId = '';
  String _hostName = '';
  String get hostName =>
      _hostName.isNotEmpty ? _hostName : (_request?.targetDeviceName ?? '');
  String get targetDeviceId => _request?.targetDeviceId ?? '';

  int? _textureId;
  int? get textureId => _textureId;

  int _surfaceHandleId = 0;

  SessionStatsSnapshot _stats = const SessionStatsSnapshot();
  SessionStatsSnapshot get stats => _stats;

  HostSessionStatusDto _hostStatus = const HostSessionStatusDto();
  HostSessionStatusDto get hostStatus => _hostStatus;

  HostTextFocus _textFocus = HostTextFocus.none;
  HostTextFocus get textFocus => _textFocus;
  bool _textFocusAnswered = false;
  Timer? _textFocusTimer;

  int _remoteCursorShape = 32512;
  int get remoteCursorShape => _remoteCursorShape;

  bool _audioMuted = false;
  bool get audioMuted => _audioMuted;

  /// Playback level of the received audio on this device, 0..1.
  double _audioVolume = 1.0;
  double get audioVolume => _audioVolume;

  bool _virtualSpeaker = false;
  bool get virtualSpeaker => _virtualSpeaker;

  bool _micEnabled = false;
  bool get micEnabled => _micEnabled;

  bool _pointerCaptureActive = false;
  double _capturedMouseRemainderX = 0;
  double _capturedMouseRemainderY = 0;
  final _pendingMouseClicks = <int, Timer>{};
  bool get pointerCaptureActive => _pointerCaptureActive;

  bool _viewOnly = false;
  bool get viewOnly => _viewOnly;

  /// The host granted this session view-only, so input can't be turned back on.
  bool get viewOnlyLocked => _request?.viewOnly ?? false;

  late int _orientationMode =
      profile.orientationMode ?? 2; // 0=system, 1=portrait, 2=landscape
  int get orientationMode => _orientationMode;

  AuxTransferProgressEvent? _lastTransferProgress;
  AuxTransferProgressEvent? get lastTransferProgress => _lastTransferProgress;

  String? _toastMessage;
  String? get toastMessage => _toastMessage;

  Pointer<Void>? _transportHandle;
  Pointer<Void>? _audioTransportHandle;
  Pointer<Void>? _sessionHandle;
  NativeKeyPair? _keyPair;

  CommunityRelayConnection? _videoCommunityRelay;
  CommunityRelayConnection? _audioCommunityRelay;
  final _relayBound = <int>{};
  WebSocket? _relayWs;
  Timer? _relayPumpTimer;
  Timer? _relaySilenceTimer;
  Timer? _videoRouteTimer;
  bool get _isVideoOnRelay => engine.getTransportRoute(_transportHandle) == 4;
  String _videoRelayLocation = '';

  /// Which relay step failed last, surfaced in the error text for diagnostics.
  String _relayStage = '';
  String get videoRelayLocation => _videoRelayLocation;
  WebSocket? _audioRelayWs;
  Timer? _audioRelayPumpTimer;
  bool _audioTransportConnected = false;
  bool _audioTransportAttached = false;
  Timer? _eventPollTimer;
  Timer? _statsTimer;

  AuxTransferChannel? _auxChannel;
  PortMappingClient? _portMapping;
  AuxTransferChannel? get auxChannel => _auxChannel;
  PortMappingClient? get portMapping => _portMapping;
  final bool _peerSupportsUdpTunnel = true;
  bool get peerSupportsUdpTunnel => _peerSupportsUdpTunnel;
  StreamSubscription<NativeInputEvent>? _nativeInputSub;
  StreamSubscription<(String, String)>? _sessionEndSub;
  StreamSubscription<String>? _relayBitrateSub;
  StreamSubscription<String>? _sessionEstablishedSub;
  StreamSubscription<String>? _auxClipSub;
  StreamSubscription<List<String>>? _auxFilesSub;
  StreamSubscription<Uint8List>? _auxWallpaperSub;
  StreamSubscription<AuxTransferProgressEvent>? _auxProgressSub;

  bool _disposed = false;
  bool _cancelling = false;
  bool _hasReceivedFirstFrame = false;
  bool get hasReceivedFirstFrame => _hasReceivedFirstFrame;

  // `bridge_ready` reached means the host already holds a session handle for
  // us, so a failure must be reported with session_end(failed:true) or the host
  // keeps the slot reserved and rejects the retry with HOST_BUSY.
  bool _bridgeReached = false;
  bool _signalingEndSent = false;
  bool _sessionConfirmed = false;
  bool _sessionEstablished = false;
  bool _reliableAuxTransport = false;
  int _relayAttempts = 0;

  // Every connect() run gets a generation. Stale runs may finish their awaits
  // but must never mutate session state or tear down a newer session.
  int _connectEpoch = 0;

  // Native transport addresses referenced by in-flight Isolate.run FFI calls.
  // Cleanup defers destroyTransport for these addresses so a cancel cannot free
  // a transport while connectPeerP2P/authenticateClient is still using it.
  final Set<int> _nativeOpsInFlight = <int>{};
  final Map<int, Pointer<Void>> _deferredTransportDestroy =
      <int, Pointer<Void>>{};

  bool _isStale(int epoch) =>
      _disposed || epoch != _connectEpoch || _cancelling;

  Future<T> _runTransportOp<T>(
    int transportAddr,
    FutureOr<T> Function() op,
  ) async {
    _nativeOpsInFlight.add(transportAddr);
    try {
      return await _transportOpRunner<T>(transportAddr, op);
    } finally {
      _nativeOpsInFlight.remove(transportAddr);
      final deferred = _deferredTransportDestroy.remove(transportAddr);
      if (deferred != null) {
        engine.destroyTransport(deferred);
      }
    }
  }

  void clearToast() {
    if (_toastMessage != null) {
      _toastMessage = null;
      notifyListeners();
    }
  }

  void showToast(String message) => _emitToast(message);

  void _emitToast(String msg) {
    _toastMessage = msg;
    notifyListeners();
  }

  void _setPhase(SessionPhase next, String label) {
    if (_disposed) return;
    _phase = next;
    _statusText = label;
    notifyListeners();
  }

  Future<void> connect(SessionConnectRequest req, {required String ltoken}) =>
      _connect(req, ltoken: ltoken, captchaRetried: false, authRetried: false);

  Future<void> _connect(
    SessionConnectRequest req, {
    required String ltoken,
    required bool captchaRetried,
    bool authRetried = false,
  }) async {
    if (_phase != SessionPhase.idle ||
        _transportHandle != null ||
        _audioTransportHandle != null ||
        _sessionHandle != null ||
        _relayWs != null ||
        _audioRelayWs != null ||
        _textureId != null) {
      await disconnect(notifySignaling: false, resetState: false);
    }

    final epoch = ++_connectEpoch;
    final connectionMode = _settings.connectionMode;
    var relayOnly = connectionMode == RemoteConnectionMode.relayOnly;
    // "Direct only" must not punch through NAT; punch-only and direct-only may
    // never fall back to the cloud relay — until the strict window runs out.
    var punchEnabled = connectionMode != RemoteConnectionMode.directOnly;
    var relayFallbackAllowed =
        connectionMode == RemoteConnectionMode.auto || relayOnly;
    final strictDeadline = DateTime.now().add(strictModeGrace);
    _cancelling = false;
    _request = req;
    _hostName = req.targetDeviceName;
    _viewOnly = req.viewOnly;
    _errorMessage = null;
    _pendingCaptcha = null;
    _hasReceivedFirstFrame = false;
    _profileRestored = false;
    _bridgeReached = false;
    _signalingEndSent = false;
    _sessionConfirmed = false;
    _sessionEstablished = false;
    _reliableAuxTransport = false;
    _relayAttempts = 0;
    _relayStage = '';
    _audioTransportConnected = false;
    _audioTransportAttached = false;

    bool aborted() => _isStale(epoch);

    if (!engine.isAvailable) {
      _fail(OsmiumI18n.current.failedToLoadTheNativeEngineLibraryOnlyAndroidDev);
      return;
    }

    final ready = await signaling.ensureConnectedAndResponsive(
      timeout: const Duration(seconds: 7),
    );
    if (aborted()) return;
    if (!ready || signaling.state != SignalingConnectionState.connected) {
      _fail(OsmiumI18n.current.notConnectedToSignalingCheckYourNetworkAndTryAga);
      return;
    }

    if (ltoken.trim().isEmpty) {
      if (!authRetried && refreshAuthToken != null) {
        await _retryAfterAuthRefresh(req, captchaRetried, epoch);
        return;
      }
      _fail(_accountRequiredText);
      return;
    }

    unawaited(WakelockPlus.enable().catchError((_) {}));
    unawaited(platformBridge.setImmersiveMode(true));

    // Generate 16-byte session token & uppercase hex sessionId (matches Osmium C# Convert.ToHexString)
    final rng = Random.secure();
    final sessionToken = Uint8List.fromList(
      List<int>.generate(16, (_) => rng.nextInt(256)),
    );
    final audioSessionToken = Uint8List.fromList(sessionToken);
    audioSessionToken[15] ^= 0xA5;
    final sid = sessionToken
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join()
        .toUpperCase();
    _sessionId = sid;

    _setPhase(SessionPhase.requesting, OsmiumI18n.current.contactingTheHost);

    // Step 1: Generate ephemeral ECDH P-256 keypair
    _keyPair = engine.generateKeyPair();
    if (_keyPair == null) {
      _fail(OsmiumI18n.current.keyGenerationFailed);
      return;
    }

    // Set up signaling listeners scoped to this run's sessionId.
    final challengeComp = Completer<ConnectChallengeEvent>();
    final bridgeComp = Completer<BridgeReadyEvent>();
    final relayFallbackComp = Completer<RelayFallbackEvent>();
    final rejectComp = Completer<ConnectRejectEvent>();
    final wsLostComp = Completer<void>();

    final subs = <StreamSubscription<dynamic>>[
      signaling.stateStream.listen((s) {
        if (s != SignalingConnectionState.connected && !wsLostComp.isCompleted) {
          wsLostComp.complete();
        }
      }),
      signaling.challengeStream.listen((e) {
        if (e.sessionId == sid && !challengeComp.isCompleted) {
          challengeComp.complete(e);
        }
      }),
      signaling.bridgeReadyStream.listen((e) {
        if (e.sessionId == sid && !bridgeComp.isCompleted) {
          bridgeComp.complete(e);
        }
      }),
      signaling.relayFallbackStream.listen((e) {
        if (e.sessionId == sid &&
            e.channel != 'audio' &&
            !relayFallbackComp.isCompleted) {
          relayFallbackComp.complete(e);
        }
      }),
      signaling.rejectStream.listen((e) {
        if (e.sessionId == sid && !rejectComp.isCompleted) {
          rejectComp.complete(e);
        }
      }),
    ];

    AccountChallengeInfo? captchaToSolve;
    bool authRetryNeeded = false;

    Future<T?> awaitOrReject<T>(
      Future<T> target,
      Duration timeout, {
      bool allowCaptchaRetry = false,
      bool allowAuthRetry = false,
    }) async {
      final result = await Future.any<Object?>([
        target,
        rejectComp.future,
        wsLostComp.future.then((_) => const _SignalingLostSentinel()),
        Future<Object?>.delayed(timeout, () => const _TimeoutSentinel()),
      ]);
      if (aborted()) return null;
      if (result is _SignalingLostSentinel) {
        _fail(OsmiumI18n.current.signalingDisconnectedPleaseTryAgain);
        return null;
      }
      if (result is ConnectRejectEvent) {
        final numericCode = int.tryParse(result.code.trim());
        if (allowAuthRetry &&
            !authRetried &&
            refreshAuthToken != null &&
            numericCode == OsmiumErrorCode.accountAuthRequired) {
          authRetryNeeded = true;
          return null;
        }
        final challenge = result.challenge;
        if (allowCaptchaRetry &&
            !captchaRetried &&
            challenge != null &&
            solveCaptcha != null &&
            numericCode == OsmiumErrorCode.captchaRequired) {
          captchaToSolve = challenge;
          return null;
        }
        _pendingCaptcha = challenge;
        _fail(formatConnectReject(result));
        return null;
      }
      if (result is _TimeoutSentinel) {
        _fail(OsmiumI18n.current.connectionTimedOutMakeSureTheTargetDeviceIsOnlin);
        return null;
      }
      return result as T;
    }

    Timer? bridgeRetry;
    Future<(int, String)?>? preTransportFuture;
    Future<(int, String)?>? preAudioTransportFuture;
    Future<NativeSurfaceInfo?>? preSurfaceFuture;
    try {
      final engineFactory = _isolateEngineFactory;
      engine.setNatPunchConservative(_settings.conservativeNatPunch);
      final preStunHost = punchEnabled ? signaling.advertisedStunHost : null;
      final preStunPort = punchEnabled ? signaling.advertisedStunPort : 0;

      final nativeExtSpec = req.extendedDisplay
          ? resolveNativeExtendedDisplaySpec()
          : null;
      final extWidth = req.extendedDisplay
          ? ((req.extendedDisplayWidth > 0
                    ? req.extendedDisplayWidth
                    : nativeExtSpec!.width)
                .clamp(320, OsmiumConstants.maxStreamWidth) &
              ~1)
          : 0;
      final extHeight = req.extendedDisplay
          ? ((req.extendedDisplayHeight > 0
                    ? req.extendedDisplayHeight
                    : nativeExtSpec!.height)
                .clamp(320, OsmiumConstants.maxStreamHeight) &
              ~1)
          : 0;
      final extRefreshHz = req.extendedDisplay
          ? (req.extendedDisplayRefreshRate > 0
                  ? req.extendedDisplayRefreshRate
                  : nativeExtSpec!.refreshRate)
              .clamp(30, OsmiumConstants.maxStreamFps)
          : 0;
      final effectiveSettings = req.extendedDisplay
          ? _settings.copyWith(
              desiredWidth: extWidth,
              desiredHeight: extHeight,
              desiredFps: extRefreshHz,
            )
          : _settings;

      preTransportFuture = _engineOpRunner<(int, String)?>(
        _createTransportOp(engineFactory, preStunHost, preStunPort),
      );
      if (!req.extendedDisplay) {
        preAudioTransportFuture = _engineOpRunner<(int, String)?>(
          _createTransportOp(engineFactory, preStunHost, preStunPort),
        );
      }

      final encrypted = signaling.encryptionRequired || _settings.enableEncryption;
      final reqSent = signaling.sendConnectRequest(
        sessionId: sid,
        targetDeviceId: req.targetDeviceId,
        clientPublicKeyBase64: _keyPair!.publicKeyBase64,
        enableEncryption: encrypted,
        ltoken: ltoken,
        sameAccountConnect: req.sameAccount || req.extendedDisplay,
        viewOnly: req.viewOnly,
        relayOnly: relayOnly,
        extendedDisplay: req.extendedDisplay,
        extendedDisplaySpec: req.extendedDisplay
            ? <String, dynamic>{
                'width': extWidth,
                'height': extHeight,
                'refreshRate': extRefreshHz,
                if (req.extendedDisplayInviteId.isNotEmpty)
                  'inviteId': req.extendedDisplayInviteId,
              }
            : null,
      );
      if (!reqSent) {
        _fail(OsmiumI18n.current.signalingDisconnectedPleaseTryAgain);
        return;
      }

      final challenge = await awaitOrReject(
        challengeComp.future,
        const Duration(seconds: 20),
        allowCaptchaRetry: true,
        allowAuthRetry: true,
      );
      if (aborted()) return;
      if (authRetryNeeded) {
        await _retryAfterAuthRefresh(req, captchaRetried, epoch);
        return;
      }
      final captcha = captchaToSolve;
      if (captcha != null) {
        await _retryAfterCaptcha(req, ltoken, captcha, authRetried, epoch);
        return;
      }
      if (challenge == null) return;
      if (challenge.hostName.isNotEmpty) {
        _hostName = challenge.hostName;
      }

      // A host that asks for the relay cannot be reached directly. Honour the
      // request as older builds did, otherwise the client advertises punch
      // candidates the host will never use and the session strands on a direct
      // attempt before it ever asks for a relay route.
      if (challenge.relayOnly) {
        relayOnly = true;
        punchEnabled = false;
        relayFallbackAllowed = true;
      }

      // Windows rejects any host/controller encryption mismatch before ECDH.
      if (challenge.enableEncryption != encrypted) {
        _fail(OsmiumI18n.current.encryptionMismatchTheHostAndControllerMustBothEn);
        return;
      }

      // Step 4: Derive ECDH + HKDF-SHA256 AES key & HMAC auth tag
      _setPhase(SessionPhase.authenticating, OsmiumI18n.current.verifyingTheSecurityKey);
      final peerPubBytes = base64Decode(challenge.hostPublicKeyBase64);
      final nonceBytes = base64Decode(challenge.hostChallengeNonceBase64);
      final effectiveCode =
          (req.sameAccount &&
              (challenge.sameAccountAuthSecret?.isNotEmpty ?? false))
          ? challenge.sameAccountAuthSecret!
          : DeviceIdentity.normalizeAccessCode(req.accessCode);
      if (effectiveCode.trim().isEmpty) {
        _fail(OsmiumI18n.current.invalidAccessCode);
        return;
      }

      final material = engine.deriveSessionMaterial(
        keyHandle: _keyPair!.handle,
        peerPubSpkiDer: peerPubBytes,
        sessionToken16: sessionToken,
        challengeNonce: nonceBytes,
        accessCode: effectiveCode,
      );
      engine.destroyKeyPair(_keyPair!.handle);
      _keyPair = null;

      if (material == null) {
        _fail(OsmiumI18n.current.keyNegotiationFailed);
        return;
      }

      // Step 5: Claim speculatively pre-gathered UDP transport & STUN candidates, then piggyback
      // directly inside connect_auth for a 2-RTT handshake (zero extra version/bridge RTTs).
      _setPhase(SessionPhase.negotiatingTransport, OsmiumI18n.current.probingForADirectConnection);
      final stunHost = challenge.stunHost.isNotEmpty
          ? challenge.stunHost
          : signaling.advertisedStunHost;
      final stunPort = challenge.stunPort > 0
          ? challenge.stunPort
          : signaling.advertisedStunPort;

      Future<(int, String)?> claimProbe(Future<(int, String)?> probe) async {
        try {
          final res = !punchEnabled
              ? await probe
              : await probe.timeout(const Duration(milliseconds: 3500));
          if (res != null) return res;
        } on TimeoutException {
          unawaited(
            probe.then((late) {
              if (late != null) {
                engine.destroyTransport(Pointer<Void>.fromAddress(late.$1));
              }
            }),
          );
        }
        if (aborted()) return null;
        if (!relayOnly) {
          final local = await _engineOpRunner<(int, String)?>(
            _createLocalTransportOp(engineFactory),
          );
          if (local != null) return local;
        }
        return _engineOpRunner<(int, String)?>(
          _createTransportOp(engineFactory, null, 0),
        );
      }

      var transportRes = await claimProbe(preTransportFuture);
      preTransportFuture = null;

      if (punchEnabled &&
          !relayOnly &&
          !aborted() &&
          transportRes != null &&
          !transportRes.$2.contains('"srflx"') &&
          (stunHost.toLowerCase() != preStunHost?.toLowerCase() ||
              stunPort != preStunPort)) {
        engine.destroyTransport(Pointer<Void>.fromAddress(transportRes.$1));
        transportRes = await claimProbe(
          _engineOpRunner<(int, String)?>(
            _createTransportOp(engineFactory, stunHost, stunPort),
          ),
        );
      }

      if (transportRes == null) {
        if (!aborted()) _fail(OsmiumI18n.current.failedToInitializeTheTransport);
        return;
      }
      final transportPtr = Pointer<Void>.fromAddress(transportRes.$1);
      if (aborted()) {
        engine.destroyTransport(transportPtr);
        return;
      }
      _transportHandle = transportPtr;
      final transportAddr = transportPtr.address;
      final localCandidatesJson = transportRes.$2;

      var localAudioCandidatesJson = '[]';
      if (preAudioTransportFuture != null) {
        final audioTransportRes = await claimProbe(preAudioTransportFuture);
        preAudioTransportFuture = null;
        if (audioTransportRes != null) {
          final audioPtr = Pointer<Void>.fromAddress(audioTransportRes.$1);
          if (aborted()) {
            engine.destroyTransport(audioPtr);
            return;
          }
          _audioTransportHandle = audioPtr;
          if (audioTransportRes.$2.isNotEmpty) {
            localAudioCandidatesJson = audioTransportRes.$2;
          }
        }
      }

      final advertisedCandidatesJson = relayOnly
          ? '[]'
          : (punchEnabled
                ? localCandidatesJson
                : _stripPunchCandidates(localCandidatesJson));
      final advertisedAudioCandidatesJson = relayOnly
          ? '[]'
          : (punchEnabled
                ? localAudioCandidatesJson
                : _stripPunchCandidates(localAudioCandidatesJson));

      final authSent = signaling.sendConnectAuth(
        sessionId: sid,
        targetDeviceId: req.targetDeviceId,
        authTagBase64: challenge.boundAuth
            ? base64Encode(material.bindSignalingAuthTag())
            : material.authTagBase64,
        candidatesJson: advertisedCandidatesJson,
        audioCandidatesJson: advertisedAudioCandidatesJson,
      );
      if (!authSent) {
        _fail(OsmiumI18n.current.signalingDisconnectedPleaseTryAgain);
        return;
      }

      bridgeRetry = Timer.periodic(const Duration(seconds: 4), (_) {
        if (!aborted() && !bridgeComp.isCompleted) {
          signaling.sendBridgeCandidates(
            sessionId: sid,
            candidatesJson: advertisedCandidatesJson,
            audioCandidatesJson: advertisedAudioCandidatesJson,
          );
        }
      });
      final bridge = await awaitOrReject(
        bridgeComp.future,
        const Duration(seconds: 18),
      );
      bridgeRetry.cancel();
      bridgeRetry = null;
      if (bridge == null || aborted()) return;
      _bridgeReached = true;

      engine.setTransportPunchHint(
        transport: transportPtr,
        punchDelayMs: bridge.punchDelayMs,
        samePublicNetwork: bridge.samePublicNetwork,
      );
      if (_audioTransportHandle != null) {
        engine.setTransportPunchHint(
          transport: _audioTransportHandle!,
          punchDelayMs: 0,
          samePublicNetwork: bridge.samePublicNetwork,
        );
      }

      // Launch independent audio channel punching / /relay-audio fallback IN PARALLEL
      // with video punching so audio adds zero latency and never affects video.
      final audioPtr = _audioTransportHandle;
      if (audioPtr != null) {
        final audioAesKey = engine.deriveAudioKey(material.aesKey32);
        if (audioAesKey != null) {
          engine.configureTransportCrypto(
            transport: audioPtr,
            aesKey32: audioAesKey,
            enabled: challenge.enableEncryption,
          );
          engine.setTransportKcpEnabled(transport: audioPtr, enabled: false);
          unawaited(
            _setupAudioTransportAsync(
              epoch: epoch,
              sessionId: sid,
              audioTransport: audioPtr,
              audioSessionToken: audioSessionToken,
              bridge: bridge,
              relayOnly: relayOnly,
              allowRelay: relayFallbackAllowed,
              strictDeadline: relayFallbackAllowed ? null : strictDeadline,
              punchEnabled: punchEnabled,
              engineFactory: engineFactory,
            ),
          );
        }
      }

      var peerCandidates = bridge.candidatesJson.trim();
      if (!punchEnabled) {
        peerCandidates = _stripPunchCandidates(peerCandidates).trim();
      }
      final skipDirectVideo = relayOnly ||
          peerCandidates.isEmpty || peerCandidates == '[]';
      const maxDirectAttempts = 2;
      Future<bool> tryDirectVideo() async {
        var p2p = (false, 0, '');
        for (var attempt = 1;
            !skipDirectVideo && attempt <= maxDirectAttempts;
            attempt++) {
          if (aborted()) return false;
          _setPhase(
            SessionPhase.negotiatingTransport,
            attempt == 1
                ? OsmiumI18n.current.establishingADirectConnection
                : OsmiumI18n.current.directRetry(attempt, maxDirectAttempts),
          );
          if (attempt > 1) {
            signaling.sendBridgeCandidates(
              sessionId: sid,
              candidatesJson: advertisedCandidatesJson,
              audioCandidatesJson: advertisedAudioCandidatesJson,
            );
          }
          final attemptStartMs = DateTime.now().millisecondsSinceEpoch;
          p2p = await _runTransportOp(
            transportAddr,
            _connectPeerOp(
              engineFactory,
              transportAddr,
              sessionToken,
              peerCandidates,
              1800,
            ),
          );
          if (aborted()) return false;
          if (p2p.$1) break;
          final elapsedMs = DateTime.now().millisecondsSinceEpoch - attemptStartMs;
          if (elapsedMs < 200 || relayFallbackComp.isCompleted) break;
        }

        if (aborted()) return false;
        return p2p.$1;
      }

      engine.configureTransportCrypto(
        transport: _transportHandle!,
        aesKey32: material.aesKey32,
        enabled: challenge.enableEncryption,
      );

      Future<bool> switchToRelay() async {
        _setPhase(
          SessionPhase.connectingRelay,
          OsmiumI18n.current.connectingToTheCloudRelay,
        );
        RelayFallbackEvent? allocation;
        var relayToken = bridge.relayToken;
        if (relayToken.trim().isEmpty && !relayFallbackComp.isCompleted) {
          signaling.sendRelayFallback(sessionId: sid);
        }
        var relayPath = bridge.relayPath;
        if (relayToken.trim().isEmpty) {
          try {
            final rf = await signaling.waitForRelayAllocation(
              relayFallbackComp.future,
              sessionId: sid,
              channel: 'video',
              cancelled: aborted,
              showQueue: (queue) {
                if (!aborted()) {
                  _setPhase(SessionPhase.connectingRelay,
                    OsmiumI18n.current.relayQueue(queue.position, queue.total));
                }
              },
            );
            allocation = rf;
            if (rf.relayToken.trim().isNotEmpty) relayToken = rf.relayToken;
            if (rf.relayPath.trim().isNotEmpty) relayPath = rf.relayPath;
          } catch (_) {}
        }
        if (aborted() || relayToken.trim().isEmpty) {
          debugPrint(
            '[OsmiumRelay] no relay token (bridge=${bridge.relayToken.isEmpty}, '
            'allocation=${allocation == null ? 'none' : allocation.routeId}) '
            'session=$sid',
          );
          _relayStage = 'no-token';
          return false;
        }

        _setPhase(SessionPhase.connectingRelay, OsmiumI18n.current.connectingToTheCloudRelay);
        final route = allocation;
        final bool relayOk;
        if (route != null && route.routeId.isNotEmpty) {
          _videoCommunityRelay?.close();
          final connection = _videoCommunityRelay = CommunityRelayConnection(
            signaling,
            (offer, cancelled, lost) => _connectCloudRelay(
              sessionId: sid,
              relayPath: offer.relayPath,
              relayToken: offer.relayToken,
              sessionToken: sessionToken,
              aborted: () => aborted() || cancelled(),
              connectionLost: lost,
              allocation: offer,
            ),
            () {
              _relayPumpTimer?.cancel();
              _relaySilenceTimer?.cancel();
              _videoRelayLocation = '';
              unawaited(_relayWs?.close());
            },
          );
          relayOk = await connection.start(route);
        } else {
          relayOk = await _connectCloudRelay(
            sessionId: sid,
            relayPath: relayPath,
            relayToken: relayToken,
            sessionToken: sessionToken,
            aborted: aborted,
          );
        }
        if (aborted() || !relayOk) {
          if (!aborted() && _relayStage.isEmpty) _relayStage = 'route';
          return false;
        }
        _relayAttempts++;
        return true;
      }

      // Arm the P2P upgrade before the first transport attempt, exactly as
      // before the connection-mode change. Enabling it right after the relay
      // came up started an upgrade attempt on the fresh relay socket and the
      // session never got media.
      engine.configureTransportP2pUpgrade(
        transport: _transportHandle!,
        enabled: !relayOnly,
        stunHost: relayOnly ? null : stunHost,
        stunPort: relayOnly ? 0 : stunPort,
        initialDelayMs: 1000,
        intervalMs: 15000,
      );

      var usedRelay = false;
      final punched = await tryDirectVideo();
      if (aborted()) return;
      if (!punched) {
        if (!relayFallbackAllowed) {
          // Punch-only and direct-only hold for 2 seconds, then behave like Auto.
          final remaining = strictDeadline.difference(DateTime.now());
          if (remaining > Duration.zero) {
            _setPhase(
              SessionPhase.negotiatingTransport,
              OsmiumI18n.current.backToAutoMode(remaining.inSeconds + 1),
            );
            await Future<void>.delayed(remaining);
            if (aborted()) return;
          }
          punchEnabled = true;
          relayFallbackAllowed = true;
          _setPhase(SessionPhase.negotiatingTransport, OsmiumI18n.current.connectionTimedOutBackToAutoMode);
        }
        usedRelay = await switchToRelay();
        if (aborted()) return;
        if (!usedRelay) {
          final base = skipDirectVideo
              ? OsmiumI18n.current.cloudRelayConnectionFailed
              : OsmiumI18n.current.bothDirectAndRelayConnectionsFailed;
          _fail(
            _relayStage.isEmpty || !kDebugMode ? base : '$base [$_relayStage]',
          );
          return;
        }
      }

      if (aborted()) return;

      _setPhase(SessionPhase.startingStream, OsmiumI18n.current.startingHardwareLowLatencyDecoding);
      // Create the native texture in parallel with authentication.
      preSurfaceFuture = platformBridge.createSurface(
        width: effectiveSettings.desiredWidth,
        height: effectiveSettings.desiredHeight,
      );

      engine.setTransportKcpEnabled(
        transport: _transportHandle!,
        enabled: bridge.kcpEnabled && !usedRelay,
      );

      OsmiumSettings authSettingsFor(bool relay) {
        final limit = signaling.relayBitrateLimitKbps(sid);
        return relay && effectiveSettings.streamBitrateKbps > limit
            ? effectiveSettings.copyWith(autoBitrate: false, desiredBitrateKbps: limit)
            : effectiveSettings;
      }
      Future<(int, String)> authenticate({required bool relay}) =>
          _runTransportOp(
            transportAddr,
            _authenticateOp(
              engineFactory,
              transportAddr,
              material.authTag32,
              authSettingsFor(relay),
              relay ? 10000 : (relayFallbackComp.isCompleted ? 2500 : 5000),
            ),
          );

      var authOutcome = await authenticate(relay: usedRelay);
      if (aborted()) return;

      if (authOutcome.$1 == 0 && !usedRelay && relayFallbackAllowed && _relayAttempts == 0) {
        if (await switchToRelay()) {
          usedRelay = true;
          engine.setTransportKcpEnabled(
            transport: _transportHandle!,
            enabled: false,
          );
          if (!aborted()) authOutcome = await authenticate(relay: true);
        }
      }
      if (aborted()) return;
      _reliableAuxTransport = usedRelay || bridge.kcpEnabled;

      if (authOutcome.$1 <= 0) {
        _fail(authOutcome.$2.isNotEmpty ? authOutcome.$2 : OsmiumI18n.current.streamAuthenticationFailed);
        return;
      }

      // Step 12: Claim the prepared texture and start native streaming.
      final surface = await preSurfaceFuture;
      preSurfaceFuture = null;
      if (surface == null || surface.textureId < 0 || aborted()) {
        if (surface != null) {
          unawaited(platformBridge.destroySurface());
        }
        if (!aborted()) _fail(OsmiumI18n.current.failedToInitializeTheVideoCanvas);
        return;
      }

      _textureId = surface.textureId;
      _surfaceHandleId = surface.surfaceHandleId;

      _sessionHandle = engine.startSession(
        transport: _transportHandle!,
        surfaceHandleId: _surfaceHandleId,
        settings: effectiveSettings,
      );
      if (_sessionHandle == null) {
        _fail(OsmiumI18n.current.failedToStartTheDecoder);
        return;
      }
      if (aborted()) return;
      if (usedRelay) _watchVideoRoute(epoch, _transportHandle!);

      if (_audioTransportConnected &&
          !_audioTransportAttached &&
          _audioTransportHandle != null) {
        _audioTransportAttached = true;
        engine.attachAudioTransport(
          session: _sessionHandle,
          audioTransport: _audioTransportHandle,
        );
      }

      // Step 13: Wire Aux / events / stats / native inputs. `session_confirm`
      // is sent from the first-frame callback (red line: the host must not
      // consider the session agreed before it has pushed real video).
      _setupRuntimePipelines();

      unawaited(
        platformBridge.setOrientationLock(
          req.extendedDisplay ? 2 : _orientationMode,
        ),
      );
      _setPhase(
        SessionPhase.streaming,
        req.extendedDisplay ? OsmiumI18n.current.wirelessExtendedDisplayConnected : OsmiumI18n.current.connected,
      );
    } catch (e) {
      if (!aborted()) {
        _fail(OsmiumI18n.current.connectionError(e));
      }
    } finally {
      bridgeRetry?.cancel();
      if (preTransportFuture != null) {
        final orphanTransport = preTransportFuture;
        unawaited(
          orphanTransport.then((res) {
            if (res != null) {
              engine.destroyTransport(Pointer<Void>.fromAddress(res.$1));
            }
          }).catchError((_) {}),
        );
      }
      if (preAudioTransportFuture != null) {
        final orphanAudioTransport = preAudioTransportFuture;
        unawaited(
          orphanAudioTransport.then((res) {
            if (res != null) {
              engine.destroyTransport(Pointer<Void>.fromAddress(res.$1));
            }
          }).catchError((_) {}),
        );
      }
      if (preSurfaceFuture != null) {
        final orphanSurface = preSurfaceFuture;
        unawaited(
          orphanSurface.then((surf) {
            if (surf != null && _textureId == null) {
              unawaited(platformBridge.destroySurface());
            }
          }).catchError((_) {}),
        );
      }
      for (final s in subs) {
        await s.cancel();
      }
    }
  }

  Future<void> _retryAfterAuthRefresh(
    SessionConnectRequest req,
    bool captchaRetried,
    int epoch,
  ) async {
    _setPhase(SessionPhase.requesting, OsmiumI18n.current.refreshingSignInState);
    final freshLtoken = await refreshAuthToken!();
    if (_isStale(epoch)) return;
    if (freshLtoken == null || freshLtoken.trim().isEmpty) {
      _fail(_accountRequiredText);
      return;
    }
    await _connect(
      req,
      ltoken: freshLtoken,
      captchaRetried: captchaRetried,
      authRetried: true,
    );
  }

  Future<void> _retryAfterCaptcha(
    SessionConnectRequest req,
    String ltoken,
    AccountChallengeInfo challenge,
    bool authRetried,
    int epoch,
  ) async {
    _setPhase(SessionPhase.requesting, _captchaRequiredText);
    final solved = await solveCaptcha!(challenge);
    if (_isStale(epoch)) return;
    if (!solved) {
      _fail(OsmiumI18n.current.securityCheckCancelled);
      return;
    }
    await _connect(
      req,
      ltoken: ltoken,
      captchaRetried: true,
      authRetried: authRetried,
    );
  }

  Uri _buildRelayUri({
    required String relayPath,
    required String sessionId,
    required String relayToken,
    String? routeId,
  }) {
    final trimmed = relayPath.trim();
    final query = {
      'sessionId': sessionId,
      'role': 'client',
      if (routeId == null) 'token': relayToken else 'routeId': routeId,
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

  Future<bool> _connectCloudRelay({
    required String sessionId,
    required String relayPath,
    required String relayToken,
    required Uint8List sessionToken,
    required bool Function() aborted,
    void Function(String reason)? connectionLost,
    RelayFallbackEvent? allocation,
  }) async {
    Uri? relayUri;
    WebSocket? opened;
    try {
      relayUri = _buildRelayUri(
        relayPath: relayPath,
        sessionId: sessionId,
        relayToken: relayToken,
        routeId: allocation?.routeId,
      );

      final headers = relayAdmissionHeaders(allocation, relayToken);
      final ws = await openVerifiedRelaySocket(
        relayUri, allocation?.node?.address, () => WebSocket.connect(relayUri.toString(), headers: headers), headers,
      );
      if (aborted() || _transportHandle == null) {
        await ws.close();
        return false;
      }
      opened = ws;
      final transport = _transportHandle!;
      final transportAddr = transport.address;
      _relayWs = ws;
      final inbound = await authenticateRelayNode(signaling, ws, allocation);
      if (aborted() || !identical(_relayWs, ws)) {
        await ws.close();
        return false;
      }

      bool bindNative() {
        if (!_relayBound.contains(transportAddr) &&
            !engine.enableRelay(
              transport: transport,
              sessionToken16: sessionToken,
              label: 'wss-relay',
            )) {
          return false;
        }

        _relayBound.add(transportAddr);
        return true;
      }

      final peerReady = Completer<bool>();
      var mediaAllowed = allocation == null;
      void ended(String reason) {
        if (!peerReady.isCompleted) {
          peerReady.complete(false);
        } else {
          connectionLost?.call(reason);
        }
      }

      var flowControl = false;
      var receivedBytes = 0;
      var lastAckBytes = 0;
      var lastAckMs = 0;
      final ackClock = Stopwatch()..start();
      var lastRxMs = ackClock.elapsedMilliseconds;
      // Media may arrive before the `relay_peer_ready` control frame (a slow
      // host, or a node that never sends it). Treat the first media frame as
      // readiness instead of dropping it, otherwise the route only ever fails
      // on the 12 s peer-ready timeout.
      var mediaStarted = false;
      inbound.listen(
        (dynamic data) {
          if (aborted() || !identical(_relayWs, ws)) return;
          lastRxMs = ackClock.elapsedMilliseconds;
          if (data is String) {
            try {
              final map = jsonDecode(data) as Map<String, dynamic>;
              if (map['type'] == 'relay_peer_ready' &&
                  (allocation == null || map['routeId'] == allocation.routeId)) {
                mediaAllowed = true;
                flowControl = map['flowControl'] == true;
                if (!peerReady.isCompleted) peerReady.complete(bindNative());
              }
            } catch (_) {}
          } else if (data is List<int>) {
            if (!peerReady.isCompleted && data.length >= 10) {
              mediaAllowed = true;
              peerReady.complete(bindNative());
            }
            if (!mediaAllowed) return;
            mediaStarted = true;
            if (_relayBound.contains(transportAddr) &&
                !aborted() && _transportHandle?.address == transportAddr) {
              final bytes = data is Uint8List ? data : Uint8List.fromList(data);
              engine.pushRelayBatch(transport, bytes);
              receivedBytes += bytes.length;
              final now = ackClock.elapsedMilliseconds;
              if (flowControl &&
                  ws.readyState == WebSocket.open &&
                  (lastAckBytes == 0 || now - lastAckMs >= 20 ||
                      receivedBytes - lastAckBytes >= 32 * 1024)) {
                ws.add('{"type":"relay_ack","bytes":$receivedBytes}');
                lastAckBytes = receivedBytes;
                lastAckMs = now;
              }
            }
          }
        },
        onError: (_) => ended('relay_unreachable'),
        onDone: () => ended(
          ws.closeCode == 1000 ? 'transport_closed' : 'relay_unreachable',
        ),
        cancelOnError: true,
      );

      // Start relay outgoing pump immediately so authenticateClient packets flow
      _relayPumpTimer?.cancel();
      _relayPumpTimer = Timer.periodic(const Duration(milliseconds: 2), (_) {
        if (!mediaAllowed || aborted() || !identical(_relayWs, ws)) return;
        _flushRelayOutgoing(ws, transport);
      });

      final ready = await peerReady.future.timeout(
        const Duration(seconds: 12),
        onTimeout: () {
          // The peer has not joined the route yet — usually because the host is
          // still finishing its own direct attempts, which on a long-RTT link
          // easily exceeds this window. Dropping the route here is what broke
          // phone -> relay -> PC: keep the socket, bind the transport and let
          // media flow whenever the host shows up (the pre-route behaviour).
          if (aborted() || !identical(_relayWs, ws)) return false;
          debugPrint(
            '[OsmiumRelay] peer not ready after 12s; keeping route open',
          );
          mediaAllowed = true;
          return bindNative();
        },
      );
      if (!ready || aborted() || !identical(_relayWs, ws)) {
        if (!ready && !aborted()) {
          _relayStage = 'peer';
          _logRelayFailure('peer_ready_timeout', relayUri, sessionId, null);
        }
        if (identical(_relayWs, ws)) {
          _relayPumpTimer?.cancel();
          _relayPumpTimer = null;
          _relaySilenceTimer?.cancel();
          _relaySilenceTimer = null;
          _relayWs = null;
        }
        await ws.close();
        return false;
      }
      _videoRelayLocation = allocation?.node?.location ?? '';
      if (allocation != null) {
        _relaySilenceTimer?.cancel();
        _relaySilenceTimer = Timer.periodic(
          const Duration(milliseconds: 500),
          (timer) {
            if (aborted() || !identical(_relayWs, ws)) {
              timer.cancel();
              return;
            }
            // Once media flows, 4 s of silence means the route stalled. Before
            // the first frame, allow a long grace: the host may still be
            // joining, and on a high-RTT link the handshake alone takes
            // seconds. Replacing the route this early used to kill relays that
            // would have come up a moment later.
            final idleLimitMs = mediaStarted ? 4000 : 15000;
            if (ackClock.elapsedMilliseconds - lastRxMs >= idleLimitMs) {
              timer.cancel();
              debugPrint(
                '[OsmiumRelay] silent for >= ${idleLimitMs}ms; '
                'requesting replacement route',
              );
              unawaited(ws.close());
              ended('media_timeout');
            }
          },
        );
      }
      return true;
    } catch (e) {
      if (opened != null && identical(_relayWs, opened)) {
        _relayPumpTimer?.cancel();
        _relaySilenceTimer?.cancel();
        _relayWs = null;
        unawaited(opened.close());
      }
      _relayStage = 'ws';
      _logRelayFailure('connect', relayUri, sessionId, e);
      return false;
    }
  }

  static void _logRelayFailure(
    String stage,
    Uri? relayUri,
    String sessionId,
    Object? err,
  ) {
    final node = relayUri == null
        ? 'unknown'
        : '${relayUri.scheme}://${relayUri.authority}${relayUri.path}';
    final rawErr = err?.toString() ?? '';
    final sanitizedErr = rawErr.replaceAll(
      RegExp("([?&]token=)[^&\\s\"']+", caseSensitive: false),
      r'$1<redacted>',
    );
    final httpMatch = RegExp(
      r'HTTP status code:\s*(\d{3})',
      caseSensitive: false,
    ).firstMatch(sanitizedErr);
    final sockCode = err is SocketException ? err.osError?.errorCode : null;
    final parts = <String>[
      'stage=$stage',
      'node=$node',
      if (sessionId.isNotEmpty) 'session=$sessionId',
      if (httpMatch != null) 'http=${httpMatch.group(1)}',
      if (sockCode != null) 'sockErr=$sockCode',
    ];
    debugPrint(
      '[OsmiumRelay] failed (${parts.join(', ')})'
      '${sanitizedErr.isNotEmpty ? ': $sanitizedErr' : ''}',
    );
  }

  void _flushRelayOutgoing(WebSocket ws, Pointer<Void> transport) {
    if (ws.readyState != WebSocket.open) return;

    final batch = BytesBuilder(copy: false);
    var count = 0;
    while (count < 48) {
      final pkt = engine.pollRelayOutgoing(transport);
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
  }

  /// Drops NAT-punch candidates so only directly reachable addresses remain.
  static String _stripPunchCandidates(String candidatesJson) {
    final trimmed = candidatesJson.trim();
    if (trimmed.isEmpty || trimmed == '[]') return candidatesJson;
    try {
      final decoded = jsonDecode(trimmed);
      if (decoded is! List) return candidatesJson;
      final kept = decoded.where((entry) {
        if (entry is! Map) return true;
        final type = (entry['type'] ?? '').toString();
        return !type.startsWith('nat-');
      }).toList();
      return kept.length == decoded.length ? candidatesJson : jsonEncode(kept);
    } catch (_) {
      return candidatesJson;
    }
  }

  Future<void> _setupAudioTransportAsync({
    required int epoch,
    required String sessionId,
    required Pointer<Void> audioTransport,
    required Uint8List audioSessionToken,
    required BridgeReadyEvent bridge,
    required bool relayOnly,
    required bool allowRelay,
    required DateTime? strictDeadline,
    required bool punchEnabled,
    required OsmiumEngine Function() engineFactory,
  }) async {
    bool aborted() => _isStale(epoch);
    final audioAddr = audioTransport.address;
    final audioFallbackComp = Completer<RelayFallbackEvent>();
    final fbSub = signaling.relayFallbackStream.listen((e) {
      if (e.sessionId == sessionId &&
          e.channel == 'audio' &&
          !audioFallbackComp.isCompleted) {
        audioFallbackComp.complete(e);
      }
    });

    try {
      var audioConnected = false;
      final audioCandidates = bridge.audioCandidatesJson.trim();
      final directAudioCandidates = punchEnabled
          ? audioCandidates
          : _stripPunchCandidates(audioCandidates).trim();
      final skipDirectAudio = relayOnly ||
          directAudioCandidates.isEmpty || directAudioCandidates == '[]';
      if (!skipDirectAudio) {
        for (var attempt = 1; attempt <= 2; attempt++) {
          if (aborted()) return;
          final res = await _runTransportOp(
            audioAddr,
            _connectPeerOp(
              engineFactory,
              audioAddr,
              audioSessionToken,
              directAudioCandidates,
              1800,
            ),
          );
          if (aborted()) return;
          if (res.$1) {
            audioConnected = true;
            break;
          }
          if (audioFallbackComp.isCompleted) break;
        }
      }

      if (!audioConnected && !aborted()) {
        // Strict modes hold the relay until their window closes, then act like Auto.
        final hold = strictDeadline?.difference(DateTime.now());
        if (hold != null && hold > Duration.zero) {
          final step = const Duration(milliseconds: 250);
          var left = hold;
          while (left > Duration.zero && !aborted()) {
            await Future<void>.delayed(left < step ? left : step);
            left = strictDeadline!.difference(DateTime.now());
          }
        }
      }

      if (!audioConnected && !aborted() && (allowRelay || strictDeadline != null)) {
        RelayFallbackEvent? allocation;
        var arToken = bridge.audioRelayToken;
        if (!skipDirectAudio || arToken.trim().isEmpty) {
          signaling.sendRelayFallback(sessionId: sessionId, channel: 'audio');
        }
        var arPath = bridge.audioRelayPath.isNotEmpty
            ? bridge.audioRelayPath
            : '/relay-audio';
        if (arToken.trim().isEmpty) {
          try {
            final rf = await signaling.waitForRelayAllocation(
              audioFallbackComp.future,
              sessionId: sessionId,
              channel: 'audio',
              cancelled: aborted,
            );
            allocation = rf;
            if (rf.audioRelayToken.trim().isNotEmpty) {
              arToken = rf.audioRelayToken;
            }
            if (rf.audioRelayPath.trim().isNotEmpty) {
              arPath = rf.audioRelayPath;
            }
          } catch (_) {}
        }

        if (!aborted() && arToken.trim().isNotEmpty) {
          final route = allocation;
          if (route != null && route.routeId.isNotEmpty) {
            _audioCommunityRelay?.close();
            final connection = _audioCommunityRelay = CommunityRelayConnection(
              signaling,
              (offer, cancelled, lost) => _connectAudioCloudRelay(
                sessionId: sessionId,
                relayPath: offer.audioRelayPath,
                relayToken: offer.audioRelayToken,
                audioSessionToken: audioSessionToken,
                audioTransport: audioTransport,
                aborted: () => aborted() || cancelled(),
                connectionLost: lost,
              allocation: offer,
              ),
              () {
                _audioRelayPumpTimer?.cancel();
                unawaited(_audioRelayWs?.close());
              },
            );
            audioConnected = await connection.start(route);
          } else {
            audioConnected = await _connectAudioCloudRelay(
              sessionId: sessionId,
              relayPath: arPath,
              relayToken: arToken,
              audioSessionToken: audioSessionToken,
              audioTransport: audioTransport,
              aborted: aborted,
            );
          }
        }
      }

      if (audioConnected &&
          !aborted() &&
          _audioTransportHandle?.address == audioAddr) {
        _audioTransportConnected = true;
        final sess = _sessionHandle;
        if (sess != null && !_audioTransportAttached) {
          _audioTransportAttached = true;
          engine.attachAudioTransport(
            session: sess,
            audioTransport: audioTransport,
          );
        }
      }
    } catch (_) {
      // Independent audio failure NEVER terminates video session!
    } finally {
      await fbSub.cancel();
    }
  }

  Future<bool> _connectAudioCloudRelay({
    required String sessionId,
    required String relayPath,
    required String relayToken,
    required Uint8List audioSessionToken,
    required Pointer<Void> audioTransport,
    required bool Function() aborted,
    void Function(String reason)? connectionLost,
    RelayFallbackEvent? allocation,
  }) async {
    try {
      final relayUri = _buildRelayUri(
        relayPath: relayPath.isNotEmpty ? relayPath : '/relay-audio',
        sessionId: sessionId,
        relayToken: relayToken,
        routeId: allocation?.routeId,
      );

      final headers = relayAdmissionHeaders(allocation, relayToken);
      final ws = await openVerifiedRelaySocket(
        relayUri, allocation?.node?.address, () => WebSocket.connect(relayUri.toString(), headers: headers), headers,
      );
      final audioAddr = audioTransport.address;
      if (aborted() || _audioTransportHandle?.address != audioAddr) {
        await ws.close();
        return false;
      }
      _audioRelayWs = ws;
      final inbound = await authenticateRelayNode(signaling, ws, allocation);
      if (aborted() || !identical(_audioRelayWs, ws)) {
        await ws.close();
        return false;
      }

      if (!_relayBound.contains(audioAddr) &&
          !engine.enableRelay(
            transport: audioTransport,
            sessionToken16: audioSessionToken,
            label: 'wss-audio-relay',
          )) {
        if (identical(_audioRelayWs, ws)) _audioRelayWs = null;
        await ws.close();
        return false;
      }

      _relayBound.add(audioAddr);
      final peerReady = Completer<bool>();
      var mediaAllowed = allocation == null;
      void ended(String reason) {
        if (!peerReady.isCompleted) {
          peerReady.complete(false);
        } else {
          connectionLost?.call(reason);
        }
      }

      inbound.listen(
        (dynamic data) {
          if (aborted() || !identical(_audioRelayWs, ws)) return;
          if (data is String) {
            try {
              final map = jsonDecode(data) as Map<String, dynamic>;
              if (map['type'] == 'relay_peer_ready' &&
                  (allocation == null || map['routeId'] == allocation.routeId) && !peerReady.isCompleted) {
                mediaAllowed = true;
                peerReady.complete(true);
              }
            } catch (_) {}
          } else if (data is List<int>) {
            if (!peerReady.isCompleted && data.length >= 10) {
              mediaAllowed = true;
              peerReady.complete(true);
            }
            if (!mediaAllowed) return;
            if (!aborted() && _audioTransportHandle?.address == audioAddr) {
              final bytes = data is Uint8List ? data : Uint8List.fromList(data);
              engine.pushRelayBatch(audioTransport, bytes);
            }
          }
        },
        onError: (_) => ended('relay_unreachable'),
        onDone: () => ended(
          ws.closeCode == 1000 ? 'transport_closed' : 'relay_unreachable',
        ),
        cancelOnError: true,
      );

      _audioRelayPumpTimer?.cancel();
      _audioRelayPumpTimer = Timer.periodic(const Duration(milliseconds: 5), (_) {
        if (!mediaAllowed || aborted() || !identical(_audioRelayWs, ws)) return;
        _flushRelayOutgoing(ws, audioTransport);
      });

      final ready = await peerReady.future.timeout(
        const Duration(seconds: 12),
        onTimeout: () {
          if (aborted() || !identical(_audioRelayWs, ws)) return false;
          mediaAllowed = true;
          return true;
        },
      );
      if (!ready || aborted() || !identical(_audioRelayWs, ws)) {
        if (identical(_audioRelayWs, ws)) {
          _audioRelayPumpTimer?.cancel();
          _audioRelayPumpTimer = null;
          _audioRelayWs = null;
        }
        await ws.close();
        return false;
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  void _setupRuntimePipelines() {
    _auxChannel?.dispose();
    _portMapping?.dispose();
    _auxChannel = AuxTransferChannel(
      sendRaw: (bytes) => engine.sendAuxData(_sessionHandle, bytes),
      sendUdpTunnel: (bytes) => engine.sendUdpTunnelData(_sessionHandle, bytes),
      getTransportRoute: () => engine.getTransportRoute(_transportHandle),
      reliableUnderlyingTransport: _reliableAuxTransport,
    );
    _portMapping = PortMappingClient(
      channel: _auxChannel!,
      log: (message) => _emitToast(message),
    )..listen();
    _auxChannel!.sendFeatureConfig(
      sharedClipboard: _settings.sharedClipboardEnabled,
      fileTransfer: _settings.fileTransferEnabled,
    );

    _auxClipSub = _auxChannel!.clipboardTextStream.listen((text) {
      if (_settings.sharedClipboardEnabled && text.isNotEmpty) {
        Clipboard.setData(ClipboardData(text: text));
        _emitToast(OsmiumI18n.current.remoteClipboardSynced);
      }
    });

    _auxFilesSub = _auxChannel!.filesReceivedStream.listen((paths) {
      _emitToast(Platform.isIOS
          ? OsmiumI18n.current.savedFilesToOsmiumFolder(paths.length)
          : OsmiumI18n.current.receivedFiles(paths.length));
    });

    _auxWallpaperSub = _auxChannel!.desktopWallpaperStream.listen((bytes) {
      final targetId = _request?.targetDeviceId;
      if (targetId != null && targetId.isNotEmpty && bytes.isNotEmpty) {
        onDesktopWallpaperReceived?.call(targetId, bytes);
      }
    });

    _auxProgressSub = _auxChannel!.progressStream.listen((p) {
      _lastTransferProgress = p;
      notifyListeners();
    });

    _nativeInputSub?.cancel();
    _nativeInputSub = platformBridge.events.listen(_handleNativeInput);

    unawaited(_relayBitrateSub?.cancel());
    _relayBitrateSub = signaling.relayBitrateStream.listen((id) {
      if (_sessionId.toUpperCase() == id && _isVideoOnRelay) {
        _sendVideoParams(onRelay: true, keepSizeAndFps: true);
      }
    });
    _sessionEndSub?.cancel();
    _sessionEndSub = signaling.sessionEndedStream.listen((evt) {
      if (evt.$1 == _sessionId && _phase == SessionPhase.streaming) {
        // Only the host's signaling dropped: a direct UDP session keeps streaming,
        // and the native transport times out on its own if the host is gone.
        if (evt.$2 == SignalingClient.peerOfflineReason && !_isVideoOnRelay) return;
        _handleRemoteEnded(evt.$2);
      }
    });

    _sessionEstablishedSub?.cancel();
    _sessionEstablishedSub = signaling.sessionEstablishedStream.listen((sid) {
      if (sid == _sessionId) {
        _sessionEstablished = true;
        notifyListeners();
      }
    });

    // Poll native events every 16ms
    _eventPollTimer?.cancel();
    _eventPollTimer = Timer.periodic(const Duration(milliseconds: 16), (_) {
      final sess = _sessionHandle;
      if (sess == null) return;
      for (var i = 0; i < 32; i++) {
        final ev = engine.pollEvent(sess);
        if (ev == null) break;
        switch (ev.type) {
          case 1: // FirstFrameRendered
            if (!_hasReceivedFirstFrame) {
              _hasReceivedFirstFrame = true;
              _confirmSessionAfterFirstFrame();
              _requestTextFocus();
              notifyListeners();
            }
            break;
          case 2: // HostStatusJson
            try {
              final map =
                  jsonDecode(utf8.decode(ev.payload)) as Map<String, dynamic>;
              final next = HostSessionStatusDto.fromJson(map);
              final prev = _hostStatus;
              final actionChanged = next.lastAction.isNotEmpty &&
                  ((next.lastActionSeq > 0 &&
                          next.lastActionSeq != prev.lastActionSeq) ||
                      next.lastAction != prev.lastAction);
              final sizeChanged =
                  next.streamWidth != prev.streamWidth ||
                  next.streamHeight != prev.streamHeight;
              _hostStatus = next;
              _virtualSpeaker = next.virtualSpeakerActive;
              if (next.requiresSecureDesktopInput && _pointerCaptureActive) {
                unawaited(togglePointerCapture());
              }
              if (actionChanged) {
                if (next.lastAction == 'VIRTUAL_SPEAKER_ROUTE_FAILED') {
                  _emitToast(OsmiumI18n.current.theHostCouldnTToggleMutePleaseTryAgain);
                } else if (next.lastAction == 'VIRTUAL_AUDIO_ATTACH_FAILED') {
                  _emitToast(OsmiumI18n.current.theHostCouldnTAttachTheVirtualAudioDevicePleaseT);
                } else if (next.lastAction == 'AUDIO_DRIVER_UNAVAILABLE') {
                  _emitToast(OsmiumI18n.current.theHostSVirtualAudioDriverIsnTReadySoItCanTBeEna);
                }
              }
              _restoreProfile();
              if (sizeChanged &&
                  next.streamWidth > 0 &&
                  next.streamHeight > 0) {
                platformBridge.resizeSurface(
                  width: next.streamWidth,
                  height: next.streamHeight,
                );
              }
              notifyListeners();
            } catch (_) {}
            break;
          case 3: // AuxData
            _auxChannel?.handleIncomingPacket(ev.payload);
            break;
          case NativeBindings.kEventUdpTunnelData: // UdpTunnelData (10)
            _auxChannel?.handleIncomingUdpTunnelPacket(ev.payload);
            break;
          case 6: // HostTextFocus
            final next = HostTextFocus.fromBytes(ev.payload);
            if (next == null) break;
            _textFocusAnswered = true;
            if (next != _textFocus) {
              _textFocus = next;
              notifyListeners();
            }
            break;
          case 4: // SessionEnded
            final reason = utf8.decode(ev.payload, allowMalformed: true);
            _handleRemoteEnded(reason.isNotEmpty ? reason : OsmiumI18n.current.connectionLost);
            break;
          case 5: // RelayOutgoingPacket
            final ws = _relayWs;
            if (ws != null &&
                ws.readyState == WebSocket.open &&
                ev.payload.isNotEmpty) {
              final framed = Uint8List(2 + ev.payload.length);
              ByteData.sublistView(framed)
                  .setUint16(0, ev.payload.length, Endian.little);
              framed.setAll(2, ev.payload);
              try {
                ws.add(framed);
              } catch (_) {}
            }
            break;
          case 7: // RequestSurfaceRebind (native watchdog detected stale/missing surface)
            unawaited(_rebindSurfaceForRecovery());
            break;
          case 8: // HostCursorShape
            if (ev.flags != _remoteCursorShape) {
              _remoteCursorShape = ev.flags;
              notifyListeners();
            }
            break;
          case 9: // HostGamepadRumble
            if (!_viewOnly && ev.payload.length == 2) {
              unawaited(platformBridge.setGamepadRumble(ev.payload[0], ev.payload[1]));
            }
            break;
        }
      }
    });

    // Poll stats every 300ms
    _statsTimer?.cancel();
    _statsTimer = Timer.periodic(const Duration(milliseconds: 300), (_) {
      if (_sessionHandle == null || _disposed) return;
      final next = engine.getStats(_sessionHandle);
      final relaySession = _sessionId;
      if (relaySession.isNotEmpty && next.transportRoute == 4 &&
          next.sessionActive && next.bitrateKbps > 0) {
        signaling.reportRelayLoss(relaySession, next.packetLossPercent);
      }
      if (next.firstFrameRendered && !_hasReceivedFirstFrame) {
        _hasReceivedFirstFrame = true;
        _confirmSessionAfterFirstFrame();
        _requestTextFocus();
      }
      _stats = next.transportRoute == 4 && _videoRelayLocation.isNotEmpty
          ? next.withRelayLocation(_videoRelayLocation)
          : next;
      notifyListeners();
    });
  }

  void _watchVideoRoute(int epoch, Pointer<Void> transport) {
    _videoRouteTimer?.cancel();
    const pollInterval = Duration(milliseconds: 250);
    bool? lastOnRelay;
    HostSessionStatusDto? statusAtSwitch;
    var nextRefreshTick = 0;
    _videoRouteTimer = Timer.periodic(pollInterval, (timer) {
      if (_isStale(epoch) ||
          _sessionHandle == null ||
          _transportHandle?.address != transport.address) {
        timer.cancel();
        return;
      }
      final route = engine.getTransportRoute(transport);
      if (route < 1 || route > 4) return;
      final onRelay = route == 4;
      if (onRelay != lastOnRelay) {
        // Authentication started on relay, even if the first poll sees direct.
        if (onRelay != (lastOnRelay ?? true)) statusAtSwitch = _hostStatus;
        lastOnRelay = onRelay;
      } else if (statusAtSwitch == null || timer.tick < nextRefreshTick) {
        return;
      }

      _sendVideoParams(onRelay: onRelay, keepSizeAndFps: true);
      // The endpoints can switch at different times. Continue refreshing after
      // the peer catches up so a lost control packet cannot stick indefinitely.
      final peerRoute = _hostStatus.transportRoute;
      final peerReady =
          statusAtSwitch != null &&
          !identical(_hostStatus, statusAtSwitch) &&
          (peerRoute == 0 || (peerRoute == 4) == onRelay);
      final interval = Duration(seconds: peerReady ? 5 : 1);
      nextRefreshTick =
          timer.tick + interval.inMilliseconds ~/ pollInterval.inMilliseconds;
    });
  }

  void _handleNativeInput(NativeInputEvent event) {
    if (_sessionHandle == null) return;
    switch (event) {
      case NativeSurfaceChangedEvent(:final surfaceHandleId):
        _surfaceHandleId = surfaceHandleId;
        engine.updateSurface(_sessionHandle, surfaceHandleId);
        if (surfaceHandleId != 0) {
          engine.requestIdr(_sessionHandle);
        }
        break;
      case NativePointerDeltaEvent(:final dx, :final dy):
        if (!_viewOnly && _pointerCaptureActive) {
          final sensitivity = _settings.capturedMouseSensitivity;
          final x = dx * sensitivity + _capturedMouseRemainderX;
          final y = dy * sensitivity + _capturedMouseRemainderY;
          final moveX = x.truncate();
          final moveY = y.truncate();
          _capturedMouseRemainderX = x - moveX;
          _capturedMouseRemainderY = y - moveY;
          if (moveX != 0 || moveY != 0) {
            engine.sendMouseMove(
              _sessionHandle,
              absolute: false,
              x: moveX.toDouble(),
              y: moveY.toDouble(),
            );
          }
        }
        break;
      case NativePointerCaptureEvent(:final active):
        if (active && _hostStatus.requiresSecureDesktopInput) {
          unawaited(platformBridge.setPointerCapture(false));
        } else {
          _setPointerCaptureActive(active);
        }
        break;
      case NativePointerButtonEvent(:final button, :final isDown):
        if (!_viewOnly) {
          engine.sendMouseButton(
            _sessionHandle,
            button: button,
            isDown: isDown,
          );
        }
        break;
      case NativePointerWheelEvent(:final dx, :final dy):
        if (!_viewOnly) {
          engine.sendMouseWheel(_sessionHandle, dx: dx, dy: dy);
        }
        break;
      case NativeGamepadEvent():
        if (!_viewOnly) {
          engine.sendGamepad(
            _sessionHandle,
            controllerIndex: event.controllerIndex,
            connected: event.connected,
            buttonsMask: event.buttonsMask,
            leftTrigger: event.leftTrigger,
            rightTrigger: event.rightTrigger,
            leftThumbX: event.leftThumbX,
            leftThumbY: event.leftThumbY,
            rightThumbX: event.rightThumbX,
            rightThumbY: event.rightThumbY,
          );
        }
        break;
    }
  }

  /// Sent only after the first decoded frame, mirroring Windows
  /// `_clientStartedDelegate -> ConfirmClientSessionAsync`.
  /// Asks the host to report text focus, repeating until it answers: the
  /// request can be lost, and hosts that predate it never answer at all.
  void _requestTextFocus() {
    _textFocusTimer?.cancel();
    var tries = 1;
    engine.setTextFocusTracking(_sessionHandle, true);
    _textFocusTimer = Timer.periodic(const Duration(seconds: 2), (timer) {
      if (_disposed || _textFocusAnswered || tries >= 5) {
        timer.cancel();
        return;
      }
      tries++;
      engine.setTextFocusTracking(_sessionHandle, true);
    });
  }

  void _confirmSessionAfterFirstFrame() {
    if (_disposed || _sessionConfirmed) return;
    final sid = _sessionId;
    if (sid.isEmpty) return;
    _sessionConfirmed = true;
    signaling.sendSessionConfirm(sessionId: sid);

    // The signaling socket may still be reconnecting at that moment, so try
    // once more unless the server already reported mutual confirmation.
    Future.delayed(const Duration(seconds: 2), () {
      if (_disposed || _sessionEstablished || _sessionId != sid) return;
      if (_phase != SessionPhase.streaming) return;
      signaling.sendSessionConfirm(sessionId: sid);
    });
  }

  String _formatRemoteEndReason(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty ||
        trimmed == 'Host disconnected' ||
        trimmed.toLowerCase().contains('host ended')) {
      return OsmiumI18n.current.theHostEndedTheSession;
    }
    if (trimmed == 'HOST_CAPTURE_INIT_FAILED') {
      return OsmiumI18n.current.theHostCouldnTStartScreenCapture;
    }
    String codecArg(String s) {
      final idx = s.indexOf(':');
      if (idx < 0 || idx + 1 >= s.length) return '';
      final v = s.substring(idx + 1).trim();
      return v.toUpperCase() == 'AUTO' ? '' : v;
    }

    if (trimmed.startsWith('HOST_HW_ENCODER_UNAVAILABLE')) {
      final c = codecArg(trimmed);
      return c.isEmpty
          ? OsmiumI18n.current.hardwareEncodingIsnTAvailableOnTheHostSwitchToAu
          : OsmiumI18n.current.codecHardwareUnavailable(c);
    }
    if (trimmed.startsWith('HOST_ENCODER_UNSUPPORTED')) {
      final c = codecArg(trimmed);
      return c.isEmpty
          ? OsmiumI18n.current.theHostDoesnTSupportThisEncodingConfiguration
          : OsmiumI18n.current.codecModeUnsupported(c);
    }
    if (trimmed.startsWith('HOST_ENCODER_INIT_FAILED')) {
      final c = codecArg(trimmed);
      return c.isEmpty
          ? OsmiumI18n.current.theHostSVideoEncoderFailedToStart
          : OsmiumI18n.current.codecInitFailed(c);
    }
    return trimmed;
  }

  void _handleRemoteEnded(String reason) {
    // The peer already ended the session; never answer with another end.
    _signalingEndSent = true;
    _cleanupNative(notifySignaling: false);
    final display = _formatRemoteEndReason(reason);
    _phase = SessionPhase.ended;
    _statusText = display;
    _errorMessage = display;
    notifyListeners();
  }

  void _fail(String message) {
    // Once the host created a session handle for us it keeps the slot until it
    // sees session_end; without `failed:true` the retry hits HOST_BUSY.
    if (_bridgeReached &&
        !_signalingEndSent &&
        _sessionId.isNotEmpty &&
        _request != null) {
      _signalingEndSent = true;
      signaling.sendSessionEnd(
        sessionId: _sessionId,
        targetDeviceId: _request!.targetDeviceId,
        reason: message,
        failed: true,
      );
    }
    _cleanupNative(notifySignaling: false);
    _phase = SessionPhase.failed;
    _statusText = message;
    _errorMessage = message;
    notifyListeners();
  }

  // ---------------------------------------------------------------------------
  // Input & Control Actions (called from UI)
  // ---------------------------------------------------------------------------

  void sendAbsoluteMouse(double normX, double normY) {
    if (_viewOnly || _sessionHandle == null) return;
    engine.sendMouseMove(
      _sessionHandle,
      absolute: true,
      x: normX.clamp(0.0, 1.0),
      y: normY.clamp(0.0, 1.0),
    );
  }

  void sendRelativeMouse(double dx, double dy) {
    if (_viewOnly || _sessionHandle == null) return;
    engine.sendMouseMove(_sessionHandle, absolute: false, x: dx, y: dy);
  }

  void sendMouseButton(int button, bool isDown) {
    if (_viewOnly || _sessionHandle == null) return;
    _finishMouseClick(button);
    engine.sendMouseButton(_sessionHandle, button: button, isDown: isDown);
  }

  void sendMouseClick(int button) {
    if (_viewOnly || _sessionHandle == null) return;
    sendMouseButton(button, true);
    _pendingMouseClicks[button] = Timer(
      const Duration(milliseconds: 24),
      () => _finishMouseClick(button),
    );
  }

  void _finishMouseClick(int button) {
    final pending = _pendingMouseClicks.remove(button);
    if (pending == null) return;
    pending.cancel();
    engine.sendMouseButton(_sessionHandle, button: button, isDown: false);
  }

  void sendMouseWheel({int dx = 0, int dy = 0}) {
    if (_viewOnly || _sessionHandle == null) return;
    engine.sendMouseWheel(_sessionHandle, dx: dx, dy: dy);
  }

  int _touchSeq = 0;

  /// Native Windows touch; only for hosts reporting
  /// [HostSessionStatusDto.touchInput].
  void sendTouch(List<TouchContact> contacts) {
    if (_viewOnly || _sessionHandle == null) return;
    _touchSeq = (_touchSeq + 1) & 0xFFFF;
    engine.sendTouch(_sessionHandle, seq: _touchSeq, contacts: contacts);
  }

  void sendKey(WinKeySpec key, bool isDown) {
    if (_viewOnly || _sessionHandle == null) return;
    engine.sendKey(
      _sessionHandle,
      vk: key.vk,
      scan: key.scan,
      isDown: isDown,
      isExtended: key.isExtended,
    );
  }

  void tapKey(WinKeySpec key) {
    sendKey(key, true);
    if (key.vk == WinKeys.backspace.vk) {
      // An IME may deliver multiple deletions in the same edit.
      sendKey(key, false);
    } else {
      Future.delayed(const Duration(milliseconds: 25), () => sendKey(key, false));
    }
  }

  void sendCombo(List<WinKeySpec> keys) {
    if (_viewOnly || _sessionHandle == null || keys.isEmpty) return;
    for (final k in keys) {
      sendKey(k, true);
    }
    Future.delayed(const Duration(milliseconds: 35), () {
      for (final k in keys.reversed) {
        sendKey(k, false);
      }
    });
  }

  void sendUnicodeText(String text) {
    if (_viewOnly || _sessionHandle == null || text.isEmpty) return;
    engine.sendUnicodeText(_sessionHandle, text);
  }

  void applySettings(OsmiumSettings next, {bool updateVideo = false}) {
    _settings = next;
    if (updateVideo) _sendVideoParams(onRelay: _isVideoOnRelay);
    notifyListeners();
  }

  void _sendVideoParams({required bool onRelay, bool keepSizeAndFps = false}) {
    final session = _sessionHandle;
    if (session == null) return;
    final settings = _settings;
    engine.updateVideoParams(
      session,
      width: keepSizeAndFps ? -1 : settings.desiredWidth,
      height: keepSizeAndFps ? -1 : settings.desiredHeight,
      fps: keepSizeAndFps ? 0 : settings.desiredFps,
      bitrateKbps: onRelay
          ? settings.streamBitrateKbps.clamp(
              1,
              signaling.relayBitrateLimitKbps(_sessionId),
            )
          : settings.streamBitrateKbps,
      hdr: settings.enableHdr,
      yuv444: settings.enableYuv444,
    );
  }

  void switchDisplay(int displayIndex) {
    if (_sessionHandle == null || isExtendedDisplay) return;
    engine.switchDisplay(_sessionHandle, displayIndex);
    profile.displayIndex = displayIndex;
    _saveProfile();
    _emitToast(OsmiumI18n.current.switchingDisplay(displayIndex + 1));
  }

  void toggleMute() {
    _audioMuted = !_audioMuted;
    profile.audioMuted = _audioMuted;
    _saveProfile();
    engine.setAudioMute(_sessionHandle, _audioMuted);
    notifyListeners();
  }

  /// Controller-side volume of the host's sound. Moving the slider while
  /// muted also unmutes, otherwise the change would not be audible.
  void setAudioVolume(double volume) {
    final next = volume.clamp(0.0, 1.0).toDouble();
    final changed = (next - _audioVolume).abs() >= 0.005;
    if (!changed && !_audioMuted) return;
    _audioVolume = next;
    profile.audioVolume = next;
    engine.setAudioVolume(_sessionHandle, next);
    if (_audioMuted && next > 0.005) {
      _audioMuted = false;
      profile.audioMuted = false;
      engine.setAudioMute(_sessionHandle, false);
    }
    _saveProfile();
    notifyListeners();
  }

  void toggleVirtualSpeaker() {
    _virtualSpeaker = !_virtualSpeaker;
    profile.virtualSpeaker = _virtualSpeaker;
    _saveProfile();
    engine.setVirtualAudio(
      _sessionHandle,
      virtualSpeaker: _virtualSpeaker,
      virtualMic: _micEnabled,
    );
    notifyListeners();
  }

  Future<void> toggleMicPassthrough() async {
    final session = _sessionHandle;
    final enabled = !_micEnabled;
    if (enabled) {
      final status = await Permission.microphone.request();
      if (!status.isGranted) {
        _emitToast(OsmiumI18n.current.grantMicrophoneAccess);
        return;
      }
      if (_disposed || _sessionHandle != session) return;
      if (!await platformBridge.setMicrophoneAudioSession(true)) {
        _emitToast(OsmiumI18n.current.canTStartTheMicrophone);
        return;
      }
    }
    if (_disposed || _sessionHandle != session) return;
    _micEnabled = enabled;
    profile.micEnabled = _micEnabled;
    _saveProfile();
    engine.setVirtualAudio(
      _sessionHandle,
      virtualSpeaker: _virtualSpeaker,
      virtualMic: _micEnabled,
    );
    engine.setMicCaptureEnabled(_sessionHandle, _micEnabled);
    if (!enabled) unawaited(platformBridge.setMicrophoneAudioSession(false));
    notifyListeners();
  }

  Future<void> togglePointerCapture() async {
    final next = !_pointerCaptureActive;
    if (next && _hostStatus.requiresSecureDesktopInput) return;
    final ok = await platformBridge.setPointerCapture(next);
    if (_disposed || _sessionHandle == null) return;
    if (Platform.isIOS) {
      // UIKit reports the actual lock state through NativePointerCaptureEvent.
      if (next && !ok) _emitToast(OsmiumI18n.current.connectAnExternalMouseThatSupportsCapture);
      return;
    }
    _setPointerCaptureActive(ok);
  }

  void _setPointerCaptureActive(bool active) {
    if (_pointerCaptureActive == active) return;
    _pointerCaptureActive = active;
    _capturedMouseRemainderX = 0;
    _capturedMouseRemainderY = 0;
    engine.setMouseMode(
      _sessionHandle,
      mouseMode: active ? 1 : 0,
      hideHostCursor: false,
    );
    notifyListeners();
  }

  /// Stops (or resumes) sending input while keeping the picture live.
  void toggleViewOnly() {
    if (viewOnlyLocked) return;
    _viewOnly = !_viewOnly;
    notifyListeners();
  }

  Future<void> cycleOrientation() async {
    if (_phase != SessionPhase.streaming || _cancelling) return;
    _orientationMode = (_orientationMode + 1) % 3;
    profile.orientationMode = _orientationMode;
    _saveProfile();
    await platformBridge.setOrientationLock(_orientationMode);
    if (!_disposed) notifyListeners();
  }

  bool get canTogglePrivacyScreen {
    final status = _hostStatus;
    return !_viewOnly &&
        status.allowPrivacyScreen &&
        (!status.requiresSecureDesktopInput || status.privacyScreenActive);
  }

  void togglePrivacyScreen() {
    if (!canTogglePrivacyScreen) return;
    final enable = !_hostStatus.privacyScreenActive;
    profile.privacyScreen = enable;
    _saveProfile();
    // Wire SystemActionId values shared with the Windows host.
    sendSystemAction(enable ? 6 : 7);
  }

  /// Re-applies the last session's choices once video flows: the host's
  /// privacy screen needs an active capture.
  void _restoreProfile() {
    if (_profileRestored || !_hasReceivedFirstFrame || _sessionHandle == null) {
      return;
    }
    _profileRestored = true;
    if (isExtendedDisplay) return;
    final display = profile.displayIndex;
    if (display != null &&
        display != _hostStatus.activeDisplayIndex &&
        _hostStatus.displays.any((d) => d.index == display)) {
      switchDisplay(display);
    }
    if (profile.privacyScreen == true &&
        canTogglePrivacyScreen &&
        !_hostStatus.privacyScreenActive) {
      sendSystemAction(6);
    }
    if (profile.audioMuted == true && !_audioMuted) toggleMute();
    final volume = profile.audioVolume;
    if (volume != null &&
        (volume.clamp(0.0, 1.0) - _audioVolume).abs() > 0.005) {
      _audioVolume = volume.clamp(0.0, 1.0).toDouble();
      engine.setAudioVolume(_sessionHandle, _audioVolume);
    }
    final speaker = profile.virtualSpeaker;
    if (speaker != null && speaker != _virtualSpeaker) toggleVirtualSpeaker();
    if (profile.micEnabled == true && !_micEnabled) {
      unawaited(toggleMicPassthrough());
    }
  }

  void sendSystemAction(int action) {
    engine.sendSystemAction(_sessionHandle, action);
  }

  Future<void> _rebindSurfaceForRecovery() async {
    if (_disposed || _sessionHandle == null) return;
    final handleId = await platformBridge.rebindSurface();
    if (_disposed || _sessionHandle == null || handleId == 0) return;
    _surfaceHandleId = handleId;
    engine.updateSurface(_sessionHandle, handleId);
  }

  void requestIdr() {
    if (_sessionHandle == null) return;
    if (_surfaceHandleId == 0) {
      unawaited(_rebindSurfaceForRecovery());
    }
    engine.requestIdr(_sessionHandle);
  }

  Future<void> pushLocalClipboard() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text ?? '';
    if (text.isEmpty) {
      _emitToast(OsmiumI18n.current.clipboardIsEmpty);
      return;
    }
    _auxChannel?.sendClipboardText(text);
    _emitToast(OsmiumI18n.current.sentToTheRemoteClipboard);
  }

  Future<void> sendFile(File file) async {
    if (_auxChannel == null) return;
    await _auxChannel!.sendFile(file);
  }

  /// Starts one port mapping rule; null means the tunnel is listening.
  Future<String?> startPortMapping(PortMappingRule rule) async {
    final client = _portMapping;
    if (client == null) return OsmiumI18n.current.theRemoteSessionEnded;
    return client.start(rule);
  }

  void stopPortMapping(String ruleId) => _portMapping?.stop(ruleId);

  bool isPortMappingEnabled(String ruleId) =>
      _portMapping?.isEnabled(ruleId) ?? false;

  Future<void> disconnect({
    bool notifySignaling = true,
    bool resetState = true,
  }) async {
    _cancelling = true;
    await _cleanupNative(notifySignaling: notifySignaling);
    if (resetState && !_disposed) {
      _phase = SessionPhase.idle;
      _statusText = '';
      _errorMessage = null;
      notifyListeners();
    }
  }

  Future<void> _cleanupNative({required bool notifySignaling}) async {
    final restoreOrientation = platformBridge.setOrientationLock(0);
    _eventPollTimer?.cancel();
    _eventPollTimer = null;
    _textFocusTimer?.cancel();
    _textFocusTimer = null;
    _textFocusAnswered = false;
    _textFocus = HostTextFocus.none;
    _remoteCursorShape = 32512;
    _statsTimer?.cancel();
    _statsTimer = null;
    _videoCommunityRelay?.close();
    _videoCommunityRelay = null;
    _audioCommunityRelay?.close();
    _audioCommunityRelay = null;
    _relayBound.clear();
    _relayPumpTimer?.cancel();
    _relayPumpTimer = null;
    _relaySilenceTimer?.cancel();
    _relaySilenceTimer = null;
    _videoRouteTimer?.cancel();
    _videoRouteTimer = null;
    _videoRelayLocation = '';
    _audioRelayPumpTimer?.cancel();
    _audioRelayPumpTimer = null;
    _audioTransportConnected = false;
    _audioTransportAttached = false;

    await _nativeInputSub?.cancel();
    _nativeInputSub = null;
    await _sessionEndSub?.cancel();
    _sessionEndSub = null;
    await _relayBitrateSub?.cancel();
    _relayBitrateSub = null;
    await _sessionEstablishedSub?.cancel();
    _sessionEstablishedSub = null;
    await _auxClipSub?.cancel();
    _auxClipSub = null;
    await _auxFilesSub?.cancel();
    _auxFilesSub = null;
    await _auxWallpaperSub?.cancel();
    _auxWallpaperSub = null;
    await _auxProgressSub?.cancel();
    _auxProgressSub = null;

    _portMapping?.dispose();
    _portMapping = null;
    _auxChannel?.dispose();
    _auxChannel = null;

    if (notifySignaling &&
        !_signalingEndSent &&
        _sessionId.isNotEmpty &&
        _request != null) {
      _signalingEndSent = true;
      signaling.sendSessionEnd(
        sessionId: _sessionId,
        targetDeviceId: _request!.targetDeviceId,
        reason: '用户主动断开',
      );
    }

    if (_pointerCaptureActive) {
      _pointerCaptureActive = false;
      await platformBridge.setPointerCapture(false);
    }

    for (final button in _pendingMouseClicks.keys.toList()) {
      _finishMouseClick(button);
    }
    if (_sessionHandle != null) {
      engine.stopSession(_sessionHandle);
      _sessionHandle = null;
    }

    try {
      await _relayWs?.close();
    } catch (_) {}
    _relayWs = null;

    try {
      await _audioRelayWs?.close();
    } catch (_) {}
    _audioRelayWs = null;

    final audioTransport = _audioTransportHandle;
    _audioTransportHandle = null;
    if (audioTransport != null) {
      if (_nativeOpsInFlight.contains(audioTransport.address)) {
        _deferredTransportDestroy[audioTransport.address] = audioTransport;
      } else {
        engine.destroyTransport(audioTransport);
      }
    }

    final transport = _transportHandle;
    _transportHandle = null;
    if (transport != null) {
      // An Isolate.run FFI call may still hold this transport. Defer the
      // destroy until it returns; _runTransportOp performs it from its finally.
      if (_nativeOpsInFlight.contains(transport.address)) {
        _deferredTransportDestroy[transport.address] = transport;
      } else {
        engine.destroyTransport(transport);
      }
    }

    if (_keyPair != null) {
      engine.destroyKeyPair(_keyPair!.handle);
      _keyPair = null;
    }

    if (_textureId != null) {
      _textureId = null;
      _surfaceHandleId = 0;
      await platformBridge.destroySurface();
    }

    await restoreOrientation;
    await platformBridge.setImmersiveMode(false);
    try {
      await WakelockPlus.disable();
    } catch (_) {}
  }

  @override
  void dispose() {
    _disposed = true;
    disconnect(notifySignaling: true, resetState: false);
    super.dispose();
  }
}

class _TimeoutSentinel {
  const _TimeoutSentinel();
}

class _SignalingLostSentinel {
  const _SignalingLostSentinel();
}
