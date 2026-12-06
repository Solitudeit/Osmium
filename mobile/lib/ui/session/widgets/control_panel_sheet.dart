import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/physics.dart';
import 'package:flutter_miuix/miuix.dart';

import 'package:osmium_mobile/core/constants/osmium_constants.dart';
import 'package:osmium_mobile/core/constants/osmium_strings.dart';
import 'package:osmium_mobile/core/models/host_status.dart';
import 'package:osmium_mobile/core/models/osmium_settings.dart';
import 'package:osmium_mobile/core/theme/osmium_motion.dart';
import 'package:osmium_mobile/core/theme/osmium_theme.dart';
import 'package:osmium_mobile/services/session/aux_channel.dart';
import 'package:osmium_mobile/services/session/remote_session_controller.dart';
import 'package:osmium_mobile/ui/session/widgets/session_panel_widgets.dart';
import 'package:osmium_mobile/ui/session/widgets/session_signals.dart';
import 'package:osmium_mobile/ui/session/widgets/virtual_keyboard_overlay.dart';
import 'package:osmium_mobile/core/i18n/osmium_l10n.dart';

/// Frosted session secondary menu docked flush against the [SessionRail].
/// Slides out from the right rail in landscape and up from the bottom rail in portrait.
class ControlPanelSheet extends StatefulWidget {
  static const Key surfaceKey = ValueKey('control-panel-surface');

  const ControlPanelSheet({
    super.key,
    required this.controller,
    required this.signals,
    required this.settings,
    required this.onSettingsChanged,
    required this.onOpenKeyboard,
    required this.onClose,
    required this.onDisconnect,
    this.onOpenFileTransfer,
    this.onOpenPortMapping,
    this.railInset = 0,
    this.visible = true,
  });

  final RemoteSessionController controller;
  final SessionSignals signals;

  /// Thickness occupied by the adjacent docked [SessionRail] along its edge
  /// (width in landscape, height in portrait, including safe-area inset).
  final double railInset;

  /// Kept mounted while false so the sheet can spring away instead of vanishing.
  final bool visible;
  final OsmiumSettings settings;
  final ValueChanged<OsmiumSettings> onSettingsChanged;
  final ValueChanged<KeyboardOverlayMode> onOpenKeyboard;
  final VoidCallback onClose;
  final VoidCallback onDisconnect;

  /// Switches to the file transfer page inside the right-hand sidebar.
  final VoidCallback? onOpenFileTransfer;

  /// Switches to the port mapping page, which is another second-level page of
  /// this panel rather than a modal sheet.
  final VoidCallback? onOpenPortMapping;

  @override
  State<ControlPanelSheet> createState() => _ControlPanelSheetState();
}

class _ControlPanelSheetState extends State<ControlPanelSheet>
    with TickerProviderStateMixin {
  late final AnimationController _slide;
  late final AnimationController _dragSpring;
  double _dragExtent = 0;

  /// A restart or shutdown waiting to be confirmed.
  _PendingPower? _confirm;

  /// Set by a long press on the 声音 tile; the level strip then sits under the
  /// tiles until it is long-pressed again or the panel closes.
  bool _volumeOpen = false;

  @override
  void initState() {
    super.initState();
    _slide =
        AnimationController(
          vsync: this,
          duration: OsmiumMotion.pagePush,
          reverseDuration: OsmiumMotion.pagePop,
          value: widget.visible ? 1 : 0,
        )..addStatusListener((status) {
          if (status == AnimationStatus.dismissed &&
              mounted &&
              _dragExtent > 0) {
            setState(() => _dragExtent = 0);
          }
        });
    _dragSpring = AnimationController.unbounded(vsync: this, value: 0)
      ..addListener(() {
        if (mounted) setState(() => _dragExtent = _dragSpring.value);
      });
  }

  @override
  void didUpdateWidget(covariant ControlPanelSheet oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.visible == oldWidget.visible) return;
    _confirm = null;
    _volumeOpen = false;
    if (widget.visible) {
      // Reopening: drop any leftover drag offset and come back up.
      _dragSpring.stop();
      setState(() => _dragExtent = 0);
      if (OsmiumMotion.reduced(context)) {
        _slide.value = 1;
      } else {
        _slide.forward();
      }
    } else if (OsmiumMotion.reduced(context)) {
      setState(() => _dragExtent = 0);
      _slide.value = 0;
    } else {
      // Keep the drag offset so a drag-dismiss continues downwards smoothly.
      _slide.reverse();
    }
  }

  @override
  void dispose() {
    _slide.dispose();
    _dragSpring.dispose();
    super.dispose();
  }

  double _panelWidth(Size size) =>
      math.min(348.0, math.max(240.0, size.width - widget.railInset - 40));

  double _portraitMaxHeight(Size size, EdgeInsets pad) => math.min(
    size.height * 0.72,
    math.max(200.0, size.height - widget.railInset - pad.top - 16),
  );

  double get _dismissExtent {
    final size = MediaQuery.sizeOf(context);
    final pad = MediaQuery.paddingOf(context);
    return size.width > size.height
        ? _panelWidth(size)
        : _portraitMaxHeight(size, pad);
  }

  void _onDragUpdate(DragUpdateDetails details) {
    final delta = details.primaryDelta ?? 0;
    // Only the dismiss direction resists; the other way is rubber-banded.
    setState(() {
      _dragExtent = _dragExtent + delta > 0 ? _dragExtent + delta : 0;
    });
  }

  void _onDragEnd(DragEndDetails details) {
    final velocity = details.primaryVelocity ?? 0;
    if (_dragExtent > _dismissExtent * 0.24 || velocity > 700) {
      widget.onClose();
      return;
    }
    if (OsmiumMotion.reduced(context)) {
      setState(() => _dragExtent = 0);
      return;
    }
    _dragSpring.animateWith(
      SpringSimulation(OsmiumMotion.sheetExit, _dragExtent, 0, velocity * 0.35),
    );
  }

  Future<void> _pickAndSendFile() async {
    final result = await FilePicker.platform.pickFiles();
    final path = result?.files.single.path;
    if (path == null || path.isEmpty) return;
    await widget.controller.sendFile(File(path));
    if (mounted) widget.onClose();
  }

  void _openFileTransfer() {
    widget.onClose();
    if (widget.onOpenFileTransfer != null) {
      widget.onOpenFileTransfer!();
    } else {
      unawaited(_pickAndSendFile());
    }
  }

  void _openPortMapping() {
    // The page replaces this panel instead of stacking a modal over it.
    widget.onClose();
    widget.onOpenPortMapping?.call();
  }

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final pad = MediaQuery.paddingOf(context);
    final isLandscape = size.width > size.height;
    final panelWidth = _panelWidth(size);
    final portraitMaxHeight = _portraitMaxHeight(size, pad);
    final extent = isLandscape ? panelWidth : portraitMaxHeight;

    return AnimatedBuilder(
      animation: Listenable.merge([_slide, _dragSpring]),
      builder: (context, child) {
        final t = _slide.value.clamp(0.0, 1.0);
        if (t == 0 && _dragExtent <= 0) return const SizedBox.shrink();
        final curve = _slide.status == AnimationStatus.reverse
            ? OsmiumMotion.exitCurve
            : OsmiumMotion.pushCurve;
        final eased = curve.transform(t).clamp(0.0, 1.0);
        final offset = (1 - eased) * extent;
        final dx = isLandscape ? offset + _dragExtent : 0.0;
        final dy = isLandscape ? 0.0 : offset + _dragExtent;
        return IgnorePointer(
          ignoring: t < 0.02 && _dragExtent <= 0,
          child: Stack(
            fit: StackFit.expand,
            children: [
              GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: widget.onClose,
                child: ColoredBox(
                  color: Colors.black.withValues(alpha: 0.36 * eased),
                ),
              ),
              Positioned(
                top: 0,
                left: 0,
                right: isLandscape ? widget.railInset : 0,
                bottom: isLandscape ? 0 : widget.railInset,
                child: ClipRect(
                  child: Align(
                    alignment: isLandscape
                        ? Alignment.centerRight
                        : Alignment.bottomCenter,
                    child: Transform.translate(
                      offset: Offset(dx, dy),
                      child: GestureDetector(
                        onTap: () {},
                        onHorizontalDragUpdate: isLandscape
                            ? _onDragUpdate
                            : null,
                        onHorizontalDragEnd: isLandscape ? _onDragEnd : null,
                        onVerticalDragUpdate: isLandscape
                            ? null
                            : _onDragUpdate,
                        onVerticalDragEnd: isLandscape ? null : _onDragEnd,
                        child: child,
                      ),
                    ),
                  ),
                ),
              ),
              AnimatedSwitcher(
                duration: OsmiumMotion.durationOr(context, OsmiumMotion.small),
                switchInCurve: Curves.easeOutCubic,
                switchOutCurve: Curves.easeInCubic,
                transitionBuilder: (child, animation) => FadeTransition(
                  opacity: animation,
                  child: ScaleTransition(
                    scale: Tween<double>(begin: 0.94, end: 1).animate(animation),
                    child: child,
                  ),
                ),
                child: switch (_confirm) {
                  null => const SizedBox.shrink(),
                  final pending => _PowerConfirm(
                    key: ValueKey(pending),
                    pending: pending,
                    hostName: widget.signals.hostName.value,
                    onCancel: () => setState(() => _confirm = null),
                    onConfirm: () {
                      if (_confirm != pending) return;
                      OsmiumHaptics.confirm();
                      widget.controller.sendSystemAction(pending.code);
                      setState(() => _confirm = null);
                      widget.onClose();
                    },
                  ),
                },
              ),
            ],
          ),
        );
      },
      child: ListenableBuilder(
        listenable: widget.signals.revision,
        builder: (context, _) {
          final scrollView = SingleChildScrollView(
            padding: EdgeInsets.only(
              top: 10,
              bottom: (isLandscape ? pad.bottom : 0) + 14,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SessionSectionTitle(context.l10n.controls, first: true),
                _buildControlGroup(),
                SessionSectionTitle(context.l10n.display),
                _buildDisplayGroup(),
                SessionSectionTitle(context.l10n.audioTransfer),
                _buildAudioTransferGroup(),
                SessionSectionTitle(context.l10n.system),
                _buildSystemGroup(),
              ],
            ),
          );

          return SizedBox(
            width: isLandscape ? panelWidth : double.infinity,
            height: isLandscape ? double.infinity : null,
            child: ConstrainedBox(
              constraints: isLandscape
                  ? const BoxConstraints.expand()
                  : BoxConstraints(maxHeight: portraitMaxHeight),
              child: SessionPanelShell(
                surfaceKey: ControlPanelSheet.surfaceKey,
                docked: true,
                isLandscape: isLandscape,
                child: Padding(
                  padding: EdgeInsets.fromLTRB(
                    14,
                    isLandscape ? pad.top + 14 : 8,
                    14,
                    0,
                  ),
                  child: Column(
                    mainAxisSize: isLandscape
                        ? MainAxisSize.max
                        : MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (!isLandscape) ...[
                        Center(
                          child: Container(
                            width: 32,
                            height: 4,
                            decoration: BoxDecoration(
                              color: Colors.white.withValues(alpha: 0.24),
                              borderRadius: BorderRadius.circular(2),
                            ),
                          ),
                        ),
                        const SizedBox(height: 12),
                      ],
                      _buildHeader(),
                      const SizedBox(height: 14),
                      _buildQuickTiles(),
                      if (_volumeOpen) ...[
                        const SizedBox(height: 10),
                        _buildVolumeGroup(),
                      ],
                      const SizedBox(height: 12),
                      Container(
                        height: 0.75,
                        color: OsmiumColors.sessionGlassHairline,
                      ),
                      if (isLandscape)
                        Expanded(child: scrollView)
                      else
                        Flexible(child: scrollView),
                    ],
                  ),
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _buildHeader() {
    return Row(
      children: [
        Expanded(
          child: ValueListenableBuilder<String>(
            valueListenable: widget.signals.hostName,
            builder: (context, name, _) => Text(
              name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontFamily: OsmiumTheme.fontFamily,
                fontSize: 16,
                fontWeight: FontWeight.w600,
                height: 1.25,
                color: Colors.white,
              ),
            ),
          ),
        ),
        const SizedBox(width: 10),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
          decoration: BoxDecoration(
            color: OsmiumColors.accentOnGlass.withValues(alpha: 0.14),
            borderRadius: BorderRadius.circular(7),
            border: Border.all(
              color: OsmiumColors.accentOnGlass.withValues(alpha: 0.28),
              width: 0.75,
            ),
          ),
          child: ValueListenableBuilder<SessionStatsSnapshot>(
            valueListenable: widget.signals.stats,
            builder: (context, stats, _) => Text(
              '${stats.routeLabel} ${stats.rttMs}ms',
              style: OsmiumTheme.monoStyle(
                fontSize: 10.5,
                fontWeight: FontWeight.w600,
                color: OsmiumColors.accentOnGlass,
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildQuickTiles() {
    final ctrl = widget.controller;
    final tiles = [
      SessionQuickTile(
        icon: Icons.logout_rounded,
        label: context.l10n.endSession,
        danger: true,
        onTap: widget.onDisconnect,
      ),
      SessionQuickTile(
        icon: Icons.screen_rotation_rounded,
        label: switch (ctrl.orientationMode) {
          1 => context.l10n.portrait,
          2 => context.l10n.landscape,
          _ => context.l10n.languageSystem,
        },
        active: ctrl.orientationMode != 0,
        onTap: ctrl.cycleOrientation,
      ),
      SessionQuickTile(
        icon: ctrl.audioMuted
            ? Icons.volume_off_rounded
            : Icons.volume_up_rounded,
        label: context.l10n.sound,
        active: !ctrl.audioMuted,
        onTap: ctrl.toggleMute,
        // Long press is the mute button's second job: the volume level.
        onLongPress: () => setState(() => _volumeOpen = !_volumeOpen),
      ),
      SessionQuickTile(
        icon: ctrl.viewOnly
            ? Icons.visibility_rounded
            : Icons.visibility_outlined,
        label: context.l10n.viewOnly,
        active: ctrl.viewOnly,
        onTap: ctrl.viewOnlyLocked ? null : ctrl.toggleViewOnly,
      ),
      SessionQuickTile(
        icon: Icons.refresh_rounded,
        label: context.l10n.refreshPicture,
        onTap: () {
          ctrl.requestIdr();
          widget.onClose();
        },
      ),
    ];
    return Row(
      children: [
        for (var i = 0; i < tiles.length; i++) ...[
          if (i > 0) const SizedBox(width: 8),
          Expanded(child: tiles[i]),
        ],
      ],
    );
  }

  /// Revealed by a long press on the 声音 tile: the controller-side level,
  /// not the host's own mixer.
  Widget _buildVolumeGroup() {
    final ctrl = widget.controller;
    return SessionGroup(
      padding: const EdgeInsets.fromLTRB(12, 2, 12, 6),
      children: [
        SessionSliderRow(
          label: OsmiumStrings.volume,
          valueText: ctrl.audioMuted
              ? OsmiumStrings.muted
              : '${(ctrl.audioVolume * 100).round()}%',
          value: ctrl.audioVolume,
          min: 0,
          max: 1,
          onChanged: ctrl.setAudioVolume,
        ),
      ],
    );
  }

  Widget _buildControlGroup() {
    final s = widget.settings;
    final ctrl = widget.controller;
    final isDirect = s.controlMode == ControlMode.directTouch;

    return SessionGroup(
      children: [
        Padding(
          padding: EdgeInsets.symmetric(vertical: 8),
          child: SessionSegmented(
            height: 38,
            labels: [context.l10n.screenTouch, context.l10n.mousePointer],
            icons: const [Icons.touch_app_rounded, Icons.near_me_rounded],
            selected: isDirect ? 0 : 1,
            onSelect: (i) => widget.onSettingsChanged(
              s.copyWith(
                controlMode: i == 0
                    ? ControlMode.directTouch
                    : ControlMode.precisionMouse,
              ),
            ),
          ),
        ),
        SessionSliderRow(
          label: OsmiumStrings.lookSpeed,
          valueText: '${s.gameLookSpeed.toStringAsFixed(2)}x',
          value: s.gameLookSpeed,
          min: 0.4,
          max: 3.0,
          onChanged: (v) =>
              widget.onSettingsChanged(s.copyWith(gameLookSpeed: v)),
        ),
        SessionSliderRow(
          label: OsmiumStrings.lookSensitivity,
          valueText: '${s.gameLookSensitivity.toStringAsFixed(2)}x',
          value: s.gameLookSensitivity,
          min: 0.4,
          max: 2.5,
          onChanged: (v) =>
              widget.onSettingsChanged(s.copyWith(gameLookSensitivity: v)),
        ),
        if (!isDirect) ...[
          SessionSliderRow(
            label: context.l10n.pointerSpeed,
            valueText: '${s.cursorSensitivity.toStringAsFixed(2)}x',
            value: s.cursorSensitivity,
            min: 0.4,
            max: 2.5,
            onChanged: (v) =>
                widget.onSettingsChanged(s.copyWith(cursorSensitivity: v)),
          ),
          SessionSliderRow(
            label: context.l10n.pointerSize,
            valueText: '${(s.cursorScale * 100).round()}%',
            value: s.cursorScale,
            min: OsmiumSettings.minCursorScale,
            max: OsmiumSettings.maxCursorScale,
            onChanged: (v) =>
                widget.onSettingsChanged(s.copyWith(cursorScale: v)),
          ),
          SessionToggleRow(
            label: context.l10n.magnifier,
            value: s.precisionMagnifierEnabled,
            onChanged: (v) => widget.onSettingsChanged(
              s.copyWith(precisionMagnifierEnabled: v),
            ),
          ),
          SessionToggleRow(
            label: context.l10n.bottomMouseBar,
            value: s.precisionDockEnabled,
            onChanged: (v) =>
                widget.onSettingsChanged(s.copyWith(precisionDockEnabled: v)),
          ),
        ],
        SessionToggleRow(
          label: context.l10n.pinchToZoom,
          value: s.pinchZoomEnabled,
          onChanged: (v) =>
              widget.onSettingsChanged(s.copyWith(pinchZoomEnabled: v)),
        ),
        SessionToggleRow(
          label: context.l10n.autoShowKeyboard,
          value: s.autoShowIme,
          onChanged: (v) =>
              widget.onSettingsChanged(s.copyWith(autoShowIme: v)),
        ),
        SessionToggleRow(
          label: context.l10n.captureExternalMouse,
          value: ctrl.pointerCaptureActive,
          onChanged: (_) => ctrl.togglePointerCapture(),
        ),
        if (ctrl.pointerCaptureActive)
          SessionSliderRow(
            label: context.l10n.externalMouseSensitivity,
            valueText: '${s.capturedMouseSensitivity.toStringAsFixed(2)}x',
            value: s.capturedMouseSensitivity,
            min: 0.4,
            max: 2.5,
            onChanged: (v) => widget.onSettingsChanged(
              s.copyWith(capturedMouseSensitivity: v),
            ),
          ),
        Padding(
          padding: const EdgeInsets.only(top: 4, bottom: 8),
          child: Row(
            children: [
              Expanded(
                child: SessionGroupButton(
                  icon: Icons.keyboard_alt_outlined,
                  label: context.l10n.ime,
                  onTap: () {
                    widget.onClose();
                    widget.onOpenKeyboard(KeyboardOverlayMode.systemIme);
                  },
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: SessionGroupButton(
                  icon: Icons.keyboard_rounded,
                  label: context.l10n.pcKeyboard,
                  onTap: () {
                    widget.onClose();
                    widget.onOpenKeyboard(KeyboardOverlayMode.pcFull);
                  },
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildDisplayGroup() {
    final s = widget.settings;
    final ctrl = widget.controller;
    final displays = ctrl.hostStatus.displays;
    const resolutions = [
      (1280, 720, '720P'),
      (1920, 1080, '1080P'),
      (2560, 1440, '2K'),
      (3840, 2160, '4K'),
      (5120, 2880, '5K'),
      (7680, 4320, '8K'),
    ];
    const fps = OsmiumConstants.fpsPresets;

    void applyVideo(OsmiumSettings next) {
      widget.onSettingsChanged(next);
      ctrl.applySettings(next, updateVideo: true);
    }

    return SessionGroup(
      children: [
        if (displays.length > 1)
          _LabeledRow(
            label: context.l10n.display2,
            child: SessionSegmented(
              labels: [for (final d in displays) '${d.index + 1}'],
              selected: displays.indexWhere(
                (d) => d.index == ctrl.hostStatus.activeDisplayIndex,
              ),
              onSelect: (i) => ctrl.switchDisplay(displays[i].index),
            ),
          ),
        _LabeledRow(
          label: OsmiumStrings.screenRatio,
          child: SessionSegmented(
            labels: OsmiumStrings.displayModes,
            selected: DisplayMode.values.indexOf(s.displayMode),
            onSelect: (i) => widget.onSettingsChanged(
              s.copyWith(displayMode: DisplayMode.values[i]),
            ),
          ),
        ),
        _LabeledRow(
          label: context.l10n.streamResolution,
          child: SessionSegmented(
            mono: true,
            labels: [for (final r in resolutions) r.$3],
            selected: resolutions.indexWhere(
              (r) => s.desiredWidth == r.$1 && s.desiredHeight == r.$2,
            ),
            onSelect: (i) => applyVideo(
              s.copyWith(
                desiredWidth: resolutions[i].$1,
                desiredHeight: resolutions[i].$2,
              ),
            ),
          ),
        ),
        _LabeledRow(
          label: context.l10n.frameRate,
          child: SessionSegmented(
            mono: true,
            labels: [for (final f in fps) '$f'],
            selected: fps.indexOf(s.desiredFps),
            onSelect: (i) => applyVideo(s.copyWith(desiredFps: fps[i])),
          ),
        ),
        SessionToggleRow(
          label: context.l10n.autoBitrate,
          value: s.autoBitrate,
          onChanged: (v) => applyVideo(
            s.copyWith(
              autoBitrate: v,
              desiredBitrateKbps: v
                  ? null
                  : s.streamBitrateKbps.clamp(2000, s.maxBitrateKbps),
            ),
          ),
        ),
        SessionToggleRow(
          label: context.l10n.unlock500MbpsCap,
          value: s.unlockBitrate,
          onChanged: (v) {
            final cap = v
                ? OsmiumSettings.unlockedMaxBitrateKbps
                : OsmiumSettings.defaultMaxBitrateKbps;
            applyVideo(
              s.copyWith(
                unlockBitrate: v,
                desiredBitrateKbps: s.desiredBitrateKbps.clamp(2000, cap),
              ),
            );
          },
        ),
        if (!s.autoBitrate)
          SessionSliderRow(
            label: context.l10n.bitrate,
            valueText:
                '${(s.desiredBitrateKbps.clamp(2000, s.maxBitrateKbps) / 1000).toStringAsFixed(0)} Mbps',
            value: (s.desiredBitrateKbps / 1000.0).clamp(2.0, s.maxBitrateMbps),
            min: 2.0,
            max: s.maxBitrateMbps,
            onChanged: (v) =>
                applyVideo(s.copyWith(desiredBitrateKbps: v.round() * 1000)),
          ),
        SessionToggleRow(
          label: 'HDR',
          value: s.enableHdr,
          onChanged: (v) => applyVideo(s.copyWith(enableHdr: v)),
        ),
        SessionToggleRow(
          label: 'YUV 4:4:4',
          value: s.enableYuv444,
          onChanged: (v) => applyVideo(s.copyWith(enableYuv444: v)),
        ),
        _LabeledRow(
          label: 'OSD',
          child: SessionSegmented(
            labels: [context.l10n.off, context.l10n.compact, context.l10n.standard, context.l10n.detailed],
            selected: OsdLevel.values.indexOf(s.osdLevel),
            onSelect: (i) => widget.onSettingsChanged(
              s.copyWith(osdLevel: OsdLevel.values[i]),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildAudioTransferGroup() {
    final ctrl = widget.controller;

    return SessionGroup(
      children: [
        SessionToggleRow(
          label: context.l10n.microphone,
          value: ctrl.micEnabled,
          onChanged: (_) => ctrl.toggleMicPassthrough(),
        ),
        SessionToggleRow(
          label: context.l10n.virtualAudioDevice,
          value: ctrl.virtualSpeaker,
          onChanged: (_) => ctrl.toggleVirtualSpeaker(),
        ),
        Padding(
          padding: const EdgeInsets.only(top: 4, bottom: 8),
          child: Row(
            children: [
              Expanded(
                child: SessionGroupButton(
                  icon: Icons.content_paste_go_rounded,
                  label: context.l10n.sendClipboard,
                  onTap: () {
                    ctrl.pushLocalClipboard();
                    widget.onClose();
                  },
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: SessionGroupButton(
                  icon: Icons.folder_copy_rounded,
                  label: context.l10n.sendFile,
                  onTap: _openFileTransfer,
                ),
              ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: SessionGroupButton(
            icon: Icons.alt_route_rounded,
            label: context.l10n.portMapping,
            onTap: _openPortMapping,
          ),
        ),
        ValueListenableBuilder<AuxTransferProgressEvent?>(
          valueListenable: widget.signals.transfer,
          builder: (context, progress, _) {
            return AnimatedSize(
              duration: OsmiumMotion.durationOr(context, OsmiumMotion.small),
              curve: MiuixMotion.standardDecelerate,
              alignment: Alignment.topCenter,
              child: progress == null
                  ? const SizedBox(width: double.infinity)
                  : Padding(
                      padding: const EdgeInsets.only(bottom: 10),
                      child: _TransferProgress(progress: progress),
                    ),
            );
          },
        ),
      ],
    );
  }

  Widget _buildSystemGroup() {
    final ctrl = widget.controller;

    Widget action(
      IconData icon,
      String label,
      VoidCallback onTap, {
      bool danger = false,
    }) => Expanded(
      child: SessionQuickTile(
        icon: icon,
        label: label,
        danger: danger,
        compact: true,
        onTap: onTap,
      ),
    );

    void sendAndClose(int code) {
      ctrl.sendSystemAction(code);
      widget.onClose();
    }

    return SessionGroup(
      padding: const EdgeInsets.all(8),
      children: [
        if (ctrl.hostStatus.allowPrivacyScreen) ...[
          SessionQuickTile(
            icon: Icons.privacy_tip_outlined,
            label: context.l10n.privacyScreen,
            compact: true,
            active: ctrl.hostStatus.privacyScreenActive,
            onTap: ctrl.canTogglePrivacyScreen
                ? ctrl.togglePrivacyScreen
                : null,
          ),
          const SizedBox(height: 8),
        ],
        Row(
          children: [
            action(
              Icons.security_rounded,
              'Ctrl+Alt+Del',
              () => sendAndClose(1),
            ),
            const SizedBox(width: 8),
            action(Icons.analytics_outlined, context.l10n.taskManager, () => sendAndClose(2)),
            const SizedBox(width: 8),
            action(Icons.lock_outline_rounded, context.l10n.lock, () => sendAndClose(3)),
          ],
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            action(
              Icons.restart_alt_rounded,
              context.l10n.restartHost,
              () => setState(() => _confirm = _PendingPower.restart),
              danger: true,
            ),
            const SizedBox(width: 8),
            action(
              Icons.power_settings_new_rounded,
              context.l10n.shutDown,
              () => setState(() => _confirm = _PendingPower.shutdown),
              danger: true,
            ),
          ],
        ),
      ],
    );
  }
}

enum _PendingPower {
  restart(4, Icons.restart_alt_rounded),
  shutdown(5, Icons.power_settings_new_rounded);

  const _PendingPower(this.code, this.icon);

  /// System action code sent to the host.
  final int code;
  final IconData icon;

  String get verb => switch (this) {
    _PendingPower.restart => OsmiumI18n.current.restart,
    _PendingPower.shutdown => OsmiumI18n.current.powerOff,
  };

  String get action => switch (this) {
    _PendingPower.restart => OsmiumI18n.current.restart,
    _PendingPower.shutdown => OsmiumI18n.current.shutDown,
  };
}

/// Second step before a restart or shutdown reaches the host.
class _PowerConfirm extends StatelessWidget {
  const _PowerConfirm({
    super.key,
    required this.pending,
    required this.hostName,
    required this.onCancel,
    required this.onConfirm,
  });

  final _PendingPower pending;
  final String hostName;
  final VoidCallback onCancel;
  final VoidCallback onConfirm;

  @override
  Widget build(BuildContext context) {
    final target = hostName.isEmpty ? context.l10n.remoteHost : hostName;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onCancel,
      child: ColoredBox(
        color: Colors.black.withValues(alpha: 0.32),
        child: Center(
          child: GestureDetector(
            onTap: () {},
            child: SizedBox(
              width: 296,
              child: SessionPanelShell(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(20, 24, 20, 18),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Icon(
                        pending.icon,
                        size: 30,
                        color: OsmiumColors.dangerFgDark,
                      ),
                      const SizedBox(height: 12),
                      Text(
                        '${pending.verb} $target？',
                        textAlign: TextAlign.center,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontFamily: OsmiumTheme.fontFamily,
                          fontSize: 16,
                          fontWeight: FontWeight.w600,
                          height: 1.35,
                          color: Colors.white,
                        ),
                      ),
                      const SizedBox(height: 22),
                      Row(
                        children: [
                          Expanded(
                            child: _ConfirmButton(
                              label: context.l10n.actionCancel,
                              onTap: onCancel,
                            ),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: _ConfirmButton(
                              key: const ValueKey('power-confirm'),
                              label: pending.action,
                              danger: true,
                              onTap: onConfirm,
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _ConfirmButton extends StatelessWidget {
  const _ConfirmButton({
    super.key,
    required this.label,
    required this.onTap,
    this.danger = false,
  });

  final String label;
  final VoidCallback onTap;
  final bool danger;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Container(
        height: 44,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: danger
              ? OsmiumColors.dangerFgDark.withValues(alpha: 0.9)
              : Colors.white.withValues(alpha: 0.09),
          borderRadius: BorderRadius.circular(12),
          border: danger
              ? null
              : Border.all(
                  color: OsmiumColors.sessionGlassHairline,
                  width: 0.75,
                ),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontFamily: OsmiumTheme.fontFamily,
            fontSize: 14,
            fontWeight: FontWeight.w600,
            color: danger ? Colors.white : Colors.white.withValues(alpha: 0.9),
          ),
        ),
      ),
    );
  }
}

class _LabeledRow extends StatelessWidget {
  const _LabeledRow({required this.label, required this.child});

  final String label;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 7),
      child: Row(
        children: [
          SizedBox(
            width: 50,
            child: Text(
              label,
              style: TextStyle(
                fontFamily: OsmiumTheme.fontFamily,
                fontSize: 13.5,
                color: Colors.white.withValues(alpha: 0.86),
              ),
            ),
          ),
          Expanded(child: child),
        ],
      ),
    );
  }
}

class _TransferProgress extends StatelessWidget {
  const _TransferProgress({required this.progress});

  final AuxTransferProgressEvent progress;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.18),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: OsmiumColors.sessionGlassHairline,
          width: 0.75,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  progress.summaryName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontFamily: OsmiumTheme.fontFamily,
                    fontSize: 12.5,
                    color: Colors.white,
                  ),
                ),
              ),
              Text(
                progress.failed
                    ? context.l10n.failed
                    : progress.completed
                    ? context.l10n.completed
                    : '${(progress.progress * 100).round()}%',
                style: OsmiumTheme.monoStyle(
                  fontSize: 11.5,
                  color: progress.failed
                      ? OsmiumColors.dangerFgDark
                      : OsmiumColors.accentOnGlass,
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          ClipRRect(
            borderRadius: BorderRadius.circular(2),
            child: LinearProgressIndicator(
              value: progress.progress,
              minHeight: 4,
              backgroundColor: Colors.white12,
              valueColor: const AlwaysStoppedAnimation(
                OsmiumColors.accentOnGlass,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

