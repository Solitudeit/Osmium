import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_miuix/miuix.dart';

import 'package:osmium_mobile/core/constants/osmium_constants.dart';
import 'package:osmium_mobile/core/constants/osmium_strings.dart';
import 'package:osmium_mobile/core/models/host_status.dart';
import 'package:osmium_mobile/core/models/osmium_settings.dart';
import 'package:osmium_mobile/core/models/touch_key_layout.dart';
import 'package:osmium_mobile/core/theme/osmium_motion.dart';
import 'package:osmium_mobile/core/theme/osmium_theme.dart';
import 'package:osmium_mobile/services/session/remote_session_controller.dart';
import 'package:osmium_mobile/ui/session/widgets/connect_transition_overlay.dart';
import 'package:osmium_mobile/ui/session/widgets/control_panel_sheet.dart';
import 'package:osmium_mobile/ui/session/widgets/osd_capsule.dart';
import 'package:osmium_mobile/ui/session/widgets/port_mapping_panel.dart';
import 'package:osmium_mobile/ui/shared/file_transfer_panel.dart';
import 'package:osmium_mobile/ui/session/widgets/session_rail.dart';
import 'package:osmium_mobile/ui/session/widgets/session_signals.dart';
import 'package:osmium_mobile/ui/session/widgets/touch_control_layer.dart';
import 'package:osmium_mobile/ui/session/widgets/touch_key_overlay.dart';
import 'package:osmium_mobile/ui/session/widgets/virtual_keyboard_overlay.dart';
import 'package:osmium_mobile/core/i18n/osmium_l10n.dart';

/// The remote session surface.
///
/// Everything here listens to the one [SessionSignals] value it paints, so a
/// 300 ms stats tick repaints the OSD numbers and the panel's latency pill —
/// never the page, the video texture or the touch layer.
class SessionView extends StatefulWidget {
  const SessionView({
    super.key,
    required this.controller,
    required this.signals,
    required this.settings,
    required this.panelOpen,
    required this.keyboardMode,
    required this.onOpenPanel,
    required this.onClosePanel,
    required this.onToggleControlMode,
    required this.onKeyboardModeChanged,
    required this.onSettingsChanged,
    required this.touchButtons,
    required this.touchEnabled,
    required this.touchGameMode,
    required this.touchEditing,
    required this.onTouchButtonsChanged,
    required this.onTouchEditingChanged,
    required this.onOpenTouchEditor,
    this.onEditTouchButton,
    this.onApplyTouchEditing,
    this.touchEditorOpen = false,
    this.onCloseTouchEditor,
    this.touchTapMode = false,
    this.onTapModeChanged,
    required this.onDisconnect,
    required this.onRetry,
    this.portMappingOpen = false,
    this.onOpenPortMapping,
    this.onClosePortMapping,
    this.fileTransferOpen = false,
    this.onOpenFileTransfer,
    this.onCloseFileTransfer,
  });

  final RemoteSessionController controller;
  final SessionSignals signals;
  final OsmiumSettings settings;
  final bool panelOpen;
  final KeyboardOverlayMode keyboardMode;
  final VoidCallback onOpenPanel;
  final VoidCallback onClosePanel;
  final VoidCallback onToggleControlMode;
  final ValueChanged<KeyboardOverlayMode> onKeyboardModeChanged;
  final ValueChanged<OsmiumSettings> onSettingsChanged;

  /// Virtual touch buttons of the active layout (#11).
  final List<TouchButtonSpec> touchButtons;

  /// The layout is opt-in: nothing is drawn until the user enables it.
  final bool touchEnabled;

  /// Right-finger aim/click pad used while a virtual stick moves the player.
  final bool touchGameMode;

  /// True while the buttons can be dragged around.
  final bool touchEditing;
  final ValueChanged<List<TouchButtonSpec>> onTouchButtonsChanged;
  final ValueChanged<bool> onTouchEditingChanged;
  final VoidCallback onOpenTouchEditor;
  final ValueChanged<TouchButtonSpec>? onEditTouchButton;
  final VoidCallback? onApplyTouchEditing;
  final bool touchEditorOpen;
  final VoidCallback? onCloseTouchEditor;
  final bool touchTapMode;
  final ValueChanged<bool>? onTapModeChanged;
  final VoidCallback onDisconnect;
  final VoidCallback onRetry;

  /// Port mapping, a second-level page of the control panel.
  final bool portMappingOpen;
  final VoidCallback? onOpenPortMapping;
  final VoidCallback? onClosePortMapping;

  /// File transfer, a second-level page of the control panel.
  final bool fileTransferOpen;
  final VoidCallback? onOpenFileTransfer;
  final VoidCallback? onCloseFileTransfer;

  @override
  State<SessionView> createState() => _SessionViewState();
}

class _SessionViewState extends State<SessionView>
    with SingleTickerProviderStateMixin {
  static bool _savedRailFolded = false;

  late final AnimationController _videoReveal;
  final ValueNotifier<double> _keyboardBar = ValueNotifier(0);
  final GlobalKey _precisionDockBoundsKey = GlobalKey();
  bool _railFolded = _savedRailFolded;

  // The last host focus the IME came up for, and whether the IME is up only
  // because of it (so focus leaving may take it down again).
  int? _raisedForSerial;
  bool _imeRaisedByFocus = false;
  // Focus hopping between two fields passes through nothing for a poll or
  // two; the IME waits that out instead of flickering.
  Timer? _lowerTimer;
  final Map<PhysicalKeyboardKey, WinKeySpec> _heldPhysicalKeys = {};

  @override
  void initState() {
    super.initState();
    _videoReveal = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 180),
      value: widget.signals.firstFrame.value ? 1 : 0,
    );
    widget.signals.phase.addListener(_onPhaseChanged);
    widget.signals.firstFrame.addListener(_onFirstFrame);
    widget.signals.textFocus.addListener(_onTextFocus);
    HardwareKeyboard.instance.addHandler(_onHardwareKey);
    _onFirstFrame();
  }

  bool _onHardwareKey(KeyEvent event) {
    if (!mounted ||
        widget.panelOpen ||
        widget.portMappingOpen ||
        widget.fileTransferOpen ||
        widget.keyboardMode == KeyboardOverlayMode.systemIme ||
        widget.signals.phase.value != SessionPhase.streaming) {
      return false;
    }
    final spec = WinKeys.fromPhysicalKey(event.physicalKey);
    if (spec == null) return false;
    if (event is KeyDownEvent || event is KeyRepeatEvent) {
      _heldPhysicalKeys[event.physicalKey] = spec;
      widget.controller.sendKey(spec, true);
      return true;
    }
    if (event is KeyUpEvent) {
      _heldPhysicalKeys.remove(event.physicalKey);
      widget.controller.sendKey(spec, false);
      return true;
    }
    return false;
  }

  void _releaseHeldPhysicalKeys() {
    if (_heldPhysicalKeys.isEmpty) return;
    for (final spec in _heldPhysicalKeys.values) {
      widget.controller.sendKey(spec, false);
    }
    _heldPhysicalKeys.clear();
  }

  @override
  void didUpdateWidget(covariant SessionView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if ((widget.panelOpen && !oldWidget.panelOpen) ||
        (widget.keyboardMode == KeyboardOverlayMode.systemIme &&
            oldWidget.keyboardMode != KeyboardOverlayMode.systemIme)) {
      _releaseHeldPhysicalKeys();
    }
    if (oldWidget.settings.autoShowIme && !widget.settings.autoShowIme) {
      _lowerTimer?.cancel();
      final wasAutoRaised = _imeRaisedByFocus;
      _imeRaisedByFocus = false;
      if (wasAutoRaised &&
          widget.keyboardMode == KeyboardOverlayMode.systemIme) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted &&
              !widget.settings.autoShowIme &&
              widget.keyboardMode == KeyboardOverlayMode.systemIme) {
            widget.onKeyboardModeChanged(KeyboardOverlayMode.none);
          }
        });
      }
    }
    if (widget.panelOpen && !oldWidget.panelOpen && _railFolded) {
      _railFolded = false;
      _savedRailFolded = false;
    }
    // Dragging the layout puts its Apply action in the rail, which only helps
    // if the rail is actually unfolded.
    if (widget.touchEditing && !oldWidget.touchEditing && _railFolded) {
      _railFolded = false;
      _savedRailFolded = false;
    }
  }

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(_onHardwareKey);
    _releaseHeldPhysicalKeys();
    widget.signals.phase.removeListener(_onPhaseChanged);
    widget.signals.firstFrame.removeListener(_onFirstFrame);
    widget.signals.textFocus.removeListener(_onTextFocus);
    _lowerTimer?.cancel();
    _videoReveal.dispose();
    _keyboardBar.dispose();
    super.dispose();
  }

  void _onPhaseChanged() {
    if (widget.signals.phase.value != SessionPhase.streaming) {
      _releaseHeldPhysicalKeys();
      // The rail is the only way back into the port page.
      if (widget.portMappingOpen) widget.onClosePortMapping?.call();
    }
    if (mounted) setState(() {});
  }

  void _setRailFolded(bool folded) {
    if (folded && widget.panelOpen) widget.onClosePanel();
    // The editor has no in-panel close button, so folding the rail must not
    // leave it floating with no way back.
    if (folded && widget.touchEditorOpen) widget.onCloseTouchEditor?.call();
    if (folded && widget.portMappingOpen) widget.onClosePortMapping?.call();
    if (_railFolded == folded) return;
    setState(() {
      _railFolded = folded;
      _savedRailFolded = folded;
    });
  }

  void _onFirstFrame() {
    if (!mounted || !widget.signals.firstFrame.value) return;
    if (_videoReveal.value >= 1) return;
    if (OsmiumMotion.reduced(context)) {
      _videoReveal.value = 1;
    } else {
      _videoReveal.forward();
    }
  }

  /// A text field taking focus on the host brings up the phone IME; focus
  /// leaving takes it down again, unless the user has since taken over.
  void _onTextFocus() {
    if (!mounted || !widget.settings.autoShowIme) return;
    final focus = widget.signals.textFocus.value;
    if (focus.active) {
      _lowerTimer?.cancel();
      if (focus.serial == _raisedForSerial) return;
      _raisedForSerial = focus.serial;
      if (widget.keyboardMode != KeyboardOverlayMode.none ||
          widget.panelOpen ||
          widget.signals.phase.value != SessionPhase.streaming) {
        return;
      }
      _imeRaisedByFocus = true;
      widget.onKeyboardModeChanged(KeyboardOverlayMode.systemIme);
    } else if (_imeRaisedByFocus) {
      _lowerTimer?.cancel();
      _lowerTimer = Timer(const Duration(milliseconds: 400), () {
        if (!mounted || !_imeRaisedByFocus) return;
        _imeRaisedByFocus = false;
        if (widget.keyboardMode == KeyboardOverlayMode.systemIme) {
          widget.onKeyboardModeChanged(KeyboardOverlayMode.none);
        }
      });
    }
  }

  void _setKeyboardMode(KeyboardOverlayMode mode) {
    _lowerTimer?.cancel();
    _imeRaisedByFocus = false;
    if (mode != KeyboardOverlayMode.none && widget.panelOpen) {
      widget.onClosePanel();
    }
    // The page drops the port mapping page for us when the IME comes up.
    widget.onKeyboardModeChanged(mode);
  }

  void _cycleOsdLevel() {
    final next = switch (widget.settings.osdLevel) {
      OsdLevel.compact => OsdLevel.standard,
      OsdLevel.standard => OsdLevel.detailed,
      OsdLevel.detailed || OsdLevel.off => OsdLevel.compact,
    };
    OsmiumHaptics.selection();
    widget.onSettingsChanged(widget.settings.copyWith(osdLevel: next));
  }

  @override
  Widget build(BuildContext context) {
    final settings = widget.settings;
    final size = MediaQuery.sizeOf(context);
    final pad = MediaQuery.paddingOf(context);
    final isLandscape = size.width > size.height;
    final phase = widget.signals.phase.value;
    final railVisible =
        phase == SessionPhase.streaming &&
        widget.keyboardMode == KeyboardOverlayMode.none;
    final railExpanded = railVisible && !_railFolded;
    final railRightInset = railExpanded && isLandscape
        ? SessionRail.landscapeWidth
        : 0.0;
    final railBottomInset = railExpanded && !isLandscape
        ? SessionRail.portraitHeight
        : 0.0;
    final railExtent = railExpanded
        ? (isLandscape
              ? SessionRail.landscapeWidth + pad.right
              : SessionRail.portraitHeight + pad.bottom)
        : 0.0;

    // The session glass is always dark; Miuix switches, sliders and glass
    // rows must draw for it whatever the app theme is.
    return MiuixTheme(
      data: MiuixTheme.of(
        context,
      ).copyWith(colors: OsmiumTheme.darkColors(), brightness: Brightness.dark),
      child: Stack(
        fit: StackFit.expand,
        children: [
          // The video and its gesture surface share the area beside the dock.
          Positioned.fill(
            right: isLandscape ? railExtent : 0,
            bottom: isLandscape ? 0 : railExtent,
            child: MediaQuery.removePadding(
              context: context,
              removeRight: railRightInset > 0,
              removeBottom: railBottomInset > 0,
              child: ClipRect(
                child: TouchControlLayer(
                  controller: widget.controller,
                  signals: widget.signals,
                  videoReveal: _videoReveal,
                  controlMode: settings.controlMode,
                  displayMode: settings.displayMode,
                  devicePixelRatio: MediaQuery.devicePixelRatioOf(context),
                  sensitivity: settings.cursorSensitivity,
                  cursorScale: settings.cursorScale,
                  magnifierEnabled: settings.precisionMagnifierEnabled,
                  showPrecisionDock: settings.precisionDockEnabled,
                  precisionDockBoundsKey: _precisionDockBoundsKey,
                  pinchZoomEnabled: settings.pinchZoomEnabled,
                  enableHaptics: settings.enableHaptics,
                  onUserInteraction: () {},
                  keyboardBar: _keyboardBar,
                ),
              ),
            ),
          ),

          // Virtual touch buttons drawn over the picture (#11)
          Positioned.fill(
            right: isLandscape ? railExtent : 0,
            bottom: isLandscape ? 0 : railExtent,
            child: TouchKeyOverlay(
              controller: widget.controller,
              buttons: widget.touchButtons,
              enabled: widget.touchEnabled,
              gameMode: widget.touchGameMode,
              lookSpeed: settings.gameLookSpeed,
              lookSensitivity: settings.gameLookSensitivity,
              displayMode: settings.displayMode,
              devicePixelRatio: MediaQuery.devicePixelRatioOf(context),
              editing: widget.touchEditing,
              onButtonsChanged: widget.onTouchButtonsChanged,
              onEditButton: widget.onEditTouchButton,
              editorOpen: widget.touchEditorOpen,
              onCloseEditor: widget.onCloseTouchEditor,
              tapAsTouch: widget.touchTapMode,
              onTapModeChanged: widget.onTapModeChanged,
            ),
          ),

          // Draggable OSD telemetry capsule, avoiding the docked rail
          _DraggableOsd(
            keyboardBar: _keyboardBar,
            precisionDockBoundsKey: _precisionDockBoundsKey,
            rightInset: railRightInset,
            bottomInset: railBottomInset,
            onTap: _cycleOsdLevel,
            child: RepaintBoundary(
              child: _OsdHost(
                signals: widget.signals,
                level: settings.osdLevel,
              ),
            ),
          ),

          // Frosted control panel docked flush beside/above the primary rail
          RepaintBoundary(
            child: ControlPanelSheet(
              controller: widget.controller,
              signals: widget.signals,
              settings: settings,
              railInset: railExtent,
              visible: widget.panelOpen,
              onSettingsChanged: widget.onSettingsChanged,
              onOpenKeyboard: _setKeyboardMode,
              onClose: widget.onClosePanel,
              onDisconnect: widget.onDisconnect,
              onOpenFileTransfer: widget.onOpenFileTransfer,
              onOpenPortMapping: widget.onOpenPortMapping,
            ),
          ),

          // Second-level page over the control panel: File Transfer
          RepaintBoundary(
            child: SessionFileTransferPanel(
              controller: widget.controller,
              visible: widget.fileTransferOpen,
              onClose: () => widget.onCloseFileTransfer?.call(),
              onBack: () {
                widget.onCloseFileTransfer?.call();
                widget.onOpenPanel();
              },
            ),
          ),

          // Second-level page over the control panel, same glass and dock
          RepaintBoundary(
            child: PortMappingPanel(
              controller: widget.controller,
              visible: widget.portMappingOpen,
              onClose: () => widget.onClosePortMapping?.call(),
              onBack: () {
                widget.onClosePortMapping?.call();
                widget.onOpenPanel();
              },
            ),
          ),

          // Docked primary action rail (right in landscape, bottom in portrait)
          SessionRail(
            visible: railVisible,
            folded: _railFolded,
            onFoldChanged: _setRailFolded,
            actions: [
              SessionRailAction(
                icon: Icons.tune_rounded,
                label: context.l10n.controls,
                active: widget.panelOpen ||
                    widget.portMappingOpen ||
                    widget.fileTransferOpen,
                onTap: widget.panelOpen
                    ? widget.onClosePanel
                    : widget.onOpenPanel,
              ),
              SessionRailAction(
                icon: Icons.keyboard_alt_outlined,
                label: context.l10n.keyboard,
                onTap: () => _setKeyboardMode(KeyboardOverlayMode.systemIme),
              ),
              SessionRailAction(
                icon: Icons.near_me_rounded,
                label: context.l10n.mouse,
                active: settings.controlMode == ControlMode.precisionMouse,
                onTap: widget.onToggleControlMode,
              ),
              SessionRailAction(
                icon: Icons.desktop_windows_outlined,
                label: context.l10n.desktop,
                onTap: () => widget.controller.sendCombo([
                  WinKeys.lWin,
                  WinKeys.byLabel['D']!,
                ]),
              ),
              SessionRailAction(
                icon: Icons.grid_view_rounded,
                label: context.l10n.taskView,
                onTap: () => widget.controller.sendCombo([
                  WinKeys.lWin,
                  WinKeys.tab,
                ]),
              ),
              SessionRailAction(
                icon: Icons.gamepad_outlined,
                label: OsmiumStrings.keys,
                active:
                    widget.touchEditorOpen ||
                    widget.touchEnabled ||
                    widget.touchEditing,
                onTap: widget.onOpenTouchEditor,
              ),
              // While the layout is being dragged the commit sits here, so it
              // never covers the buttons being placed.
              if (widget.touchEditing && widget.onApplyTouchEditing != null)
                SessionRailAction(
                  icon: Icons.check_rounded,
                  label: OsmiumStrings.apply,
                  active: true,
                  onTap: widget.onApplyTouchEditing!,
                ),
            ],
          ),

          // Keyboard overlay (sticky modifiers + system IME / full PC keyboard)
          VirtualKeyboardOverlay(
            mode: widget.keyboardMode,
            opacity: settings.keyboardOpacity,
            controller: widget.controller,
            onModeChanged: _setKeyboardMode,
            visibleHeight: _keyboardBar,
          ),

          // Staged connection transition & error recovery overlay
          RepaintBoundary(
            child: ConnectTransitionOverlay(
              signals: widget.signals,
              onCancel: widget.onDisconnect,
              onRetry: widget.onRetry,
            ),
          ),

          // Floating status toast pill
          Positioned(
            top: pad.top + 54,
            left: 0,
            right: 0,
            child: RepaintBoundary(child: _ToastHost(signals: widget.signals)),
          ),
        ],
      ),
    );
  }
}

/// Lets the OSD be dragged anywhere inside the safe area. The spot is kept as
/// an [Alignment], so it stays put across rotations and a capsule that grows
/// stays pinned to the edge it sits on. While a keyboard is up the capsule
/// rides above it, then settles back.
class _DraggableOsd extends StatefulWidget {
  const _DraggableOsd({
    required this.keyboardBar,
    required this.precisionDockBoundsKey,
    required this.rightInset,
    required this.bottomInset,
    required this.onTap,
    required this.child,
  });

  /// Visible height of the keyboard bar above the system IME.
  final ValueListenable<double> keyboardBar;
  final GlobalKey precisionDockBoundsKey;
  final double rightInset;
  final double bottomInset;
  final VoidCallback onTap;
  final Widget child;

  @override
  State<_DraggableOsd> createState() => _DraggableOsdState();
}

class _DraggableOsdState extends State<_DraggableOsd> {
  // Shared across sessions, like the orb's resting spot.
  static Alignment _alignment = Alignment.bottomRight;
  final GlobalKey _capsuleKey = GlobalKey();
  final PanGestureRecognizer _overlapPan = PanGestureRecognizer();

  @override
  void dispose() {
    _overlapPan.dispose();
    super.dispose();
  }

  void _drag(DragUpdateDetails d, BoxConstraints area, double covered) {
    final box = _capsuleKey.currentContext?.findRenderObject() as RenderBox?;
    final size = box?.size ?? Size.zero;
    final freeW = area.maxWidth - size.width;
    final freeH = area.maxHeight - size.height;
    // Never park it under the keyboard, or dragging back up hits a dead zone.
    final maxY = freeH > 0 ? (1 - 2 * covered / freeH).clamp(-1.0, 1.0) : 1.0;
    setState(() {
      _alignment = Alignment(
        freeW > 0
            ? (_alignment.x + d.delta.dx * 2 / freeW).clamp(-1.0, 1.0)
            : _alignment.x,
        freeH > 0
            ? (_alignment.y + d.delta.dy * 2 / freeH).clamp(-1.0, maxY)
            : _alignment.y,
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    final pad = MediaQuery.paddingOf(context);
    final ime = MediaQuery.viewInsetsOf(context).bottom;
    final right = pad.right + 14 + widget.rightInset;
    final bottom = pad.bottom + 14 + widget.bottomInset;
    return Positioned.fill(
      child: AnimatedPadding(
        duration: OsmiumMotion.durationOr(context, OsmiumMotion.small),
        curve: Curves.easeOutCubic,
        padding: EdgeInsets.fromLTRB(pad.left + 14, pad.top + 10, right, bottom),
        child: ValueListenableBuilder<double>(
          valueListenable: widget.keyboardBar,
          builder: (context, bar, capsule) {
            final keyboard = ime + bar;
            // How far the keyboard (plus a 10dp gap) reaches into the area.
            final covered = keyboard > 0
                ? math.max(0.0, keyboard + 10 - bottom)
                : 0.0;
            return LayoutBuilder(
              builder: (context, area) => CustomSingleChildLayout(
                delegate: _OsdLayout(_alignment, covered),
                child: _OsdDockOverlap(
                  dockKey: widget.precisionDockBoundsKey,
                  onPointerDown: (event) {
                    _overlapPan.onUpdate = (d) => _drag(d, area, covered);
                    _overlapPan.addPointer(event);
                  },
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: widget.onTap,
                    onPanUpdate: (d) => _drag(d, area, covered),
                    child: capsule,
                  ),
                ),
              ),
            );
          },
          child: KeyedSubtree(key: _capsuleKey, child: widget.child),
        ),
      ),
    );
  }
}

class _OsdDockOverlap extends SingleChildRenderObjectWidget {
  const _OsdDockOverlap({
    required this.dockKey,
    required this.onPointerDown,
    required super.child,
  });

  final GlobalKey dockKey;
  final PointerDownEventListener onPointerDown;

  @override
  _OsdDockHitBox createRenderObject(BuildContext context) =>
      _OsdDockHitBox(dockKey, onPointerDown);

  @override
  void updateRenderObject(BuildContext context, _OsdDockHitBox renderObject) {
    renderObject
      ..dockKey = dockKey
      ..onPointerDown = onPointerDown;
  }
}

class _OsdDockHitBox extends RenderProxyBox {
  _OsdDockHitBox(this.dockKey, this.onPointerDown);

  GlobalKey dockKey;
  PointerDownEventListener onPointerDown;

  @override
  bool hitTest(BoxHitTestResult result, {required Offset position}) {
    if (!size.contains(position)) return false;
    final dock = dockKey.currentContext?.findRenderObject();
    if (dock is RenderBox && dock.hasSize &&
        dock.size.contains(dock.globalToLocal(localToGlobal(position)))) {
      // Only an OSD drag competes with the mouse dock's tap in the overlap.
      result.add(BoxHitTestEntry(this, position));
      return false;
    }
    return super.hitTest(result, position: position);
  }

  @override
  void handleEvent(PointerEvent event, BoxHitTestEntry entry) {
    if (event is PointerDownEvent) onPointerDown(event);
  }
}

/// Places the capsule at its [alignment], lifted clear of the bottom
/// [covered] strip.
class _OsdLayout extends SingleChildLayoutDelegate {
  const _OsdLayout(this.alignment, this.covered);

  final Alignment alignment;
  final double covered;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) =>
      constraints.loosen();

  @override
  Offset getPositionForChild(Size size, Size childSize) {
    final freeW = math.max(0.0, size.width - childSize.width);
    final freeH = math.max(0.0, size.height - childSize.height);
    final top = math.min((alignment.y + 1) / 2 * freeH, freeH - covered);
    return Offset((alignment.x + 1) / 2 * freeW, math.max(0.0, top));
  }

  @override
  bool shouldRelayout(_OsdLayout oldDelegate) =>
      oldDelegate.alignment != alignment || oldDelegate.covered != covered;
}

class _OsdHost extends StatelessWidget {
  const _OsdHost({required this.signals, required this.level});

  final SessionSignals signals;
  final OsdLevel level;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<SessionPhase>(
      valueListenable: signals.phase,
      builder: (context, phase, _) {
        final show = phase == SessionPhase.streaming;
        return AnimatedSwitcher(
          duration: OsmiumMotion.durationOr(context, OsmiumMotion.small),
          switchInCurve: Curves.easeOutCubic,
          switchOutCurve: Curves.easeInCubic,
          transitionBuilder: (child, animation) => FadeTransition(
            opacity: animation,
            child: ScaleTransition(
              scale: Tween<double>(begin: 0.9, end: 1).animate(animation),
              child: child,
            ),
          ),
          child: show
              ? ValueListenableBuilder<SessionStatsSnapshot>(
                  key: const ValueKey('osd'),
                  valueListenable: signals.stats,
                  builder: (context, stats, _) =>
                      OsdCapsule(level: level, stats: stats),
                )
              : const SizedBox.shrink(key: ValueKey('osd-empty')),
        );
      },
    );
  }
}

class _ToastHost extends StatelessWidget {
  const _ToastHost({required this.signals});

  final SessionSignals signals;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<String?>(
      valueListenable: signals.toast,
      builder: (context, message, _) {
        return AnimatedSwitcher(
          duration: OsmiumMotion.durationOr(context, OsmiumMotion.small),
          switchInCurve: Curves.easeOutCubic,
          switchOutCurve: Curves.easeInCubic,
          transitionBuilder: (child, animation) => FadeTransition(
            opacity: animation,
            child: SlideTransition(
              position: Tween<Offset>(
                begin: const Offset(0, -0.4),
                end: Offset.zero,
              ).animate(animation),
              child: child,
            ),
          ),
          child: message == null
              ? const SizedBox.shrink(key: ValueKey('toast-empty'))
              : Center(
                  key: ValueKey(message),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(8),
                    child: BackdropFilter(
                      filter: OsmiumGlass.filter(16),
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 6,
                        ),
                        decoration: BoxDecoration(
                          color: const Color(0x800E121B),
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(
                            color: OsmiumColors.sessionGlassBorder,
                            width: 0.75,
                          ),
                        ),
                        child: Text(
                          message,
                          style: const TextStyle(
                            fontFamily: OsmiumTheme.fontFamily,
                            fontSize: 12.5,
                            fontWeight: FontWeight.w500,
                            color: Colors.white,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
        );
      },
    );
  }
}
