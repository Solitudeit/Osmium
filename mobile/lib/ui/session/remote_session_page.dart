import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:osmium_mobile/core/models/account_models.dart';
import 'package:osmium_mobile/core/models/osmium_settings.dart';
import 'package:osmium_mobile/core/models/remote_session_profile.dart';
import 'package:osmium_mobile/core/models/touch_key_layout.dart';
import 'package:osmium_mobile/services/session/remote_session_controller.dart';
import 'package:osmium_mobile/services/storage/touch_layout_store.dart';
import 'package:osmium_mobile/state/app_controller.dart';
import 'package:osmium_mobile/ui/session/widgets/touch_layout_editor.dart';
import 'package:osmium_mobile/ui/auth/captcha_webview_page.dart';
import 'package:osmium_mobile/ui/session/widgets/session_signals.dart';
import 'package:osmium_mobile/ui/session/widgets/session_view.dart';
import 'package:osmium_mobile/ui/session/widgets/virtual_keyboard_overlay.dart';

class RemoteSessionPage extends ConsumerStatefulWidget {
  const RemoteSessionPage({super.key, required this.request});

  final SessionConnectRequest request;

  @override
  ConsumerState<RemoteSessionPage> createState() => _RemoteSessionPageState();
}

class _RemoteSessionPageState extends ConsumerState<RemoteSessionPage> {
  late final AppController _appController;
  late final RemoteSessionController _session;
  late final SessionSignals _signals;
  bool _closing = false;
  bool _panelOpen = false;

  /// Port mapping, a second-level page of the "操作" panel.
  bool _portMappingOpen = false;
  bool _fileTransferOpen = false;
  KeyboardOverlayMode _keyboardMode = KeyboardOverlayMode.none;

  // Virtual touch buttons (#11)
  final TouchLayoutStore _layoutStore = TouchLayoutStore();
  List<TouchLayoutPreset> _touchPresets = defaultTouchLayoutPresets();
  String _touchActiveId = defaultTouchLayoutId;
  bool _touchEditing = false;
  bool _touchEnabled = false;
  bool _touchGameMode = true;
  bool _touchEditorOpen = false;
  String? _focusButtonId;

  @override
  void initState() {
    super.initState();
    final app = ref.read(appControllerProvider);
    _appController = app;
    final deviceId = widget.request.targetDeviceId;
    final profile = app.sessionProfileFor(deviceId);
    _session = RemoteSessionController(
      engine: ref.read(osmiumEngineProvider),
      platformBridge: ref.read(platformBridgeProvider),
      signaling: ref.read(signalingClientProvider),
      initialSettings: profile.apply(app.settings),
      profile: profile,
      onProfileChanged: (p) => app.saveSessionProfile(deviceId, p),
      solveCaptcha: _solveCaptcha,
      refreshAuthToken: app.refreshLtokenForRemoteConnect,
      onDesktopWallpaperReceived: (deviceId, bytes) {
        app.saveDeviceWallpaper(deviceId, bytes);
      },
    );
    _signals = SessionSignals(_session);
    _session.addListener(_onSessionStateChanged);

    unawaited(_loadTouchLayouts());
    scheduleMicrotask(_startConnect);
  }

  void _onSessionStateChanged() {
    if (_session.phase == SessionPhase.ended || _session.phase == SessionPhase.failed) {
      _appController.setRemoteSessionActive(false);
    }
  }

  Future<void> _startConnect() async {
    if (!mounted || _closing) return;
    final app = ref.read(appControllerProvider);
    app.setRemoteSessionActive(true);
    app.recordConnectionHistory(
      deviceId: widget.request.targetDeviceId,
      deviceName: widget.request.targetDeviceName,
      savedAccessCode: widget.request.sameAccount
          ? ''
          : widget.request.accessCode,
      sameAccount: widget.request.sameAccount,
    );
    String ltoken = app.accountService.currentLtoken;
    final sess = app.accountService.session;
    if (app.accountService.isLoggedIn &&
        (ltoken.isEmpty ||
            sess == null ||
            sess.isLtokenExpiringSoon ||
            !app.signaling.isAccountAuthenticated)) {
      ltoken = (await app.refreshLtokenForRemoteConnect()) ??
          app.accountService.currentLtoken;
    } else {
      await app.accountService.ensureAuthenticated();
      ltoken = app.accountService.currentLtoken;
    }
    if (!mounted) return;
    await _session.connect(
      widget.request,
      ltoken: ltoken,
    );
  }

  Future<bool> _solveCaptcha(AccountChallengeInfo challenge) async {
    if (!mounted) return false;
    final result = await Navigator.of(context).push<Map<String, dynamic>>(
      MaterialPageRoute(
        builder: (_) => CaptchaWebViewPage(
          challenge: challenge,
          accountService: ref.read(accountServiceProvider),
        ),
      ),
    );
    return result != null;
  }

  @override
  void dispose() {
    _session.removeListener(_onSessionStateChanged);
    _appController.setRemoteSessionActive(false);
    _signals.dispose();
    _session.dispose();
    super.dispose();
  }

  Future<void> _exitSession() async {
    if (_closing) return;
    _closing = true;
    await _session.disconnect();
    _appController.setRemoteSessionActive(false);
    if (mounted) Navigator.of(context).pop();
  }

  void _updateSettings(OsmiumSettings next) {
    final changed = RemoteSessionProfile.diff(_session.settings, next);
    _session.applySettings(next);
    if (changed.isEmpty) return;
    final app = ref.read(appControllerProvider);
    _session.profile.settings.addAll(changed);
    app.saveSessionProfile(widget.request.targetDeviceId, _session.profile);
    app.updateSettingsFromSession(changed);
    setState(() {});
  }

  Future<void> _loadTouchLayouts() async {
    final loaded = await _layoutStore.load();
    if (!mounted) return;
    setState(() {
      _touchPresets = loaded.presets;
      _touchActiveId = loaded.activeId;
      _touchEnabled = loaded.enabled;
      _touchGameMode = loaded.gameMode;
    });
  }

  List<TouchButtonSpec> get _activeTouchButtons {
    for (final preset in _touchPresets) {
      if (preset.id == _touchActiveId) return preset.buttons;
    }
    return const <TouchButtonSpec>[];
  }

  Future<void> _saveTouchLayouts(
    List<TouchLayoutPreset> presets,
    String activeId, {
    bool? enabled,
    bool? gameMode,
  }) async {
    setState(() {
      _touchPresets = presets;
      _touchActiveId = activeId;
      if (enabled != null) _touchEnabled = enabled;
      if (gameMode != null) _touchGameMode = gameMode;
    });
    await _layoutStore.save(
      presets,
      activeId,
      enabled: _touchEnabled,
      gameMode: _touchGameMode,
    );
  }

  /// Edit-mode changes stay staged in memory until the rail's Apply action is
  /// tapped. Long-press edits outside edit mode are saved immediately.
  void _commitOrStageTouchLayout(List<TouchLayoutPreset> presets) {
    if (!mounted) return;
    if (_touchEditing) {
      setState(() => _touchPresets = presets);
    } else {
      unawaited(
        _saveTouchLayouts(presets, _touchActiveId, enabled: _touchEnabled),
      );
    }
  }

  void _applyTouchEditing() {
    if (!mounted) return;
    setState(() => _touchEditing = false);
    unawaited(_layoutStore.save(
      _touchPresets,
      _touchActiveId,
      enabled: _touchEnabled,
      gameMode: _touchGameMode,
    ));
  }

  void _updateTouchButtons(List<TouchButtonSpec> buttons) {
    final presets = _touchPresets
        .map(
          (p) => p.id == _touchActiveId ? p.copyWith(buttons: buttons) : p,
        )
        .toList();
    _commitOrStageTouchLayout(presets);
  }

  /// The rail's 键位 button is the panel's only toggle: there is no close icon
  /// inside the panel, so a second tap on the same rail button hides it.
  void _toggleTouchEditor() {
    if (!mounted) return;
    setState(() {
      _touchEditorOpen = !_touchEditorOpen;
      _focusButtonId = null;
      if (_touchEditorOpen) {
        _panelOpen = false;
        _keyboardMode = KeyboardOverlayMode.none;
        _portMappingOpen = false;
        _fileTransferOpen = false;
      }
    });
  }

  void _closeTouchEditor() {
    if (!mounted || !_touchEditorOpen) return;
    setState(() {
      _touchEditorOpen = false;
      _focusButtonId = null;
    });
  }

  /// Long press on a button (with the layout editor open, or while the layout
  /// is being dragged) opens the editor's level-2 view for that button.
  void _openButtonEditor(TouchButtonSpec button) {
    if (!mounted) return;
    if (!_touchEditorOpen && !_touchEditing) return;
    setState(() {
      _touchEditorOpen = true;
      _focusButtonId = button.id;
    });
  }

  void _toggleControlMode() {
    final cur = _session.settings;
    final nextMode = cur.controlMode == ControlMode.directTouch
        ? ControlMode.precisionMouse
        : ControlMode.directTouch;
    _updateSettings(cur.copyWith(controlMode: nextMode));
  }

  void _openPanel() {
    setState(() {
      _keyboardMode = KeyboardOverlayMode.none;
      _panelOpen = true;
      _touchEditorOpen = false;
      _portMappingOpen = false;
      _fileTransferOpen = false;
      _focusButtonId = null;
    });
  }

  void _closePanel() {
    if (_panelOpen) setState(() => _panelOpen = false);
  }

  /// Opens the port mapping page; the control panel has already closed itself.
  void _openPortMapping() {
    if (!mounted) return;
    setState(() {
      _panelOpen = false;
      _touchEditorOpen = false;
      _focusButtonId = null;
      _keyboardMode = KeyboardOverlayMode.none;
      _fileTransferOpen = false;
      _portMappingOpen = true;
    });
  }

  void _closePortMapping() {
    if (_portMappingOpen) setState(() => _portMappingOpen = false);
  }

  void _openFileTransfer() {
    if (!mounted) return;
    setState(() {
      _panelOpen = false;
      _touchEditorOpen = false;
      _focusButtonId = null;
      _keyboardMode = KeyboardOverlayMode.none;
      _portMappingOpen = false;
      _fileTransferOpen = true;
    });
  }

  void _closeFileTransfer() {
    if (_fileTransferOpen) setState(() => _fileTransferOpen = false);
  }

  void _setKeyboardMode(KeyboardOverlayMode mode) {
    setState(() {
      if (mode != KeyboardOverlayMode.none) {
        _panelOpen = false;
        _touchEditorOpen = false;
        _portMappingOpen = false;
        _fileTransferOpen = false;
        _focusButtonId = null;
      }
      _keyboardMode = mode;
    });
  }

  @override
  Widget build(BuildContext context) {
    final settings = _session.settings;

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) async {
        if (didPop) return;
        if (_touchEditorOpen) {
          _closeTouchEditor();
          return;
        }
        if (_portMappingOpen) {
          _closePortMapping();
          return;
        }
        if (_fileTransferOpen) {
          _closeFileTransfer();
          return;
        }
        if (_panelOpen) {
          _closePanel();
          return;
        }
        if (_keyboardMode != KeyboardOverlayMode.none) {
          setState(() => _keyboardMode = KeyboardOverlayMode.none);
          return;
        }
        await _exitSession();
      },
      child: Scaffold(
        backgroundColor: Colors.black,
        resizeToAvoidBottomInset: false,
        body: Stack(
          children: [
            SessionView(
              controller: _session,
              signals: _signals,
              settings: settings,
              panelOpen: _panelOpen,
              portMappingOpen: _portMappingOpen,
              onOpenPortMapping: _openPortMapping,
              onClosePortMapping: _closePortMapping,
              fileTransferOpen: _fileTransferOpen,
              onOpenFileTransfer: _openFileTransfer,
              onCloseFileTransfer: _closeFileTransfer,
              keyboardMode: _keyboardMode,
              onOpenPanel: _openPanel,
              onClosePanel: _closePanel,
              onToggleControlMode: _toggleControlMode,
              onKeyboardModeChanged: _setKeyboardMode,
              onSettingsChanged: _updateSettings,
              touchButtons: _activeTouchButtons,
              touchEnabled: _touchEnabled,
              touchGameMode: _touchGameMode,
              touchEditing: _touchEditing,
              onTouchButtonsChanged: _updateTouchButtons,
              onTouchEditingChanged: (v) => setState(() => _touchEditing = v),
              onOpenTouchEditor: _toggleTouchEditor,
              onEditTouchButton: _openButtonEditor,
              onApplyTouchEditing: _applyTouchEditing,
              touchTapMode: _session.settings.touchTapMode,
              onTapModeChanged: (value) {
                if (!mounted) return;
                _updateSettings(
                  _session.settings.copyWith(touchTapMode: value),
                );
              },
              touchEditorOpen: _touchEditorOpen,
              onCloseTouchEditor: _closeTouchEditor,
              onDisconnect: _exitSession,
              onRetry: _startConnect,
            ),
            // Kept mounted so the panel can slide back into the rail when the
            // 键位 rail button is tapped again.
            TouchLayoutEditorSheet(
              visible: _touchEditorOpen,
              presets: _touchPresets,
              activeId: _touchActiveId,
              editing: _touchEditing,
              enabled: _touchEnabled,
              gameMode: _touchGameMode,
              onChanged: (presets, activeId) {
                unawaited(
                  _saveTouchLayouts(presets, activeId, enabled: _touchEnabled),
                );
              },
              onEditingChanged: (editing) {
                if (!mounted) return;
                setState(() => _touchEditing = editing);
              },
              onEnabledChanged: (enabled) {
                if (!mounted) return;
                unawaited(
                  _saveTouchLayouts(
                    _touchPresets,
                    _touchActiveId,
                    enabled: enabled,
                  ),
                );
              },
              onGameModeChanged: (gameMode) {
                if (!mounted) return;
                unawaited(
                  _saveTouchLayouts(
                    _touchPresets,
                    _touchActiveId,
                    gameMode: gameMode,
                  ),
                );
              },
              onClose: _closeTouchEditor,
              onApply: _applyTouchEditing,
              focusButtonId: _focusButtonId,
            ),
          ],
        ),
      ),
    );
  }
}
