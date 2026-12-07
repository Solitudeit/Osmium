import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_miuix/miuix.dart';

import 'package:osmium_mobile/core/models/port_mapping_rule.dart';
import 'package:osmium_mobile/core/theme/osmium_motion.dart';
import 'package:osmium_mobile/core/theme/osmium_theme.dart';
import 'package:osmium_mobile/services/session/device_aux_session_manager.dart';
import 'package:osmium_mobile/services/session/port_mapping_client.dart';
import 'package:osmium_mobile/services/session/remote_session_controller.dart';
import 'package:osmium_mobile/services/storage/port_mapping_store.dart';
import 'package:osmium_mobile/ui/session/widgets/session_panel_widgets.dart';
import 'package:osmium_mobile/ui/session/widgets/session_rail.dart';
import 'package:osmium_mobile/core/i18n/osmium_l10n.dart';

/// Port mapping for the current session: listen on a loopback port here and
/// let the host dial the target on its side, like `ssh -L`.
///
/// This is a second-level page of the "操作" panel: it slides in flush against
/// the rail with the same glass surface, and has no close button of its own —
/// the rail, the dimmed picture or the back button all lead out of it.
class PortMappingPanel extends StatefulWidget {
  const PortMappingPanel({
    super.key,
    required this.controller,
    required this.visible,
    required this.onClose,
    this.onBack,
  });

  final RemoteSessionController controller;

  /// Whether the panel should be on screen; it animates itself in and out.
  final bool visible;

  /// Hide the panel and go back to the picture.
  final VoidCallback onClose;

  /// Return to the "操作" panel this page was opened from.
  final VoidCallback? onBack;

  @override
  State<PortMappingPanel> createState() => _PortMappingPanelState();
}

class _PortMappingPanelState extends State<PortMappingPanel>
    with SingleTickerProviderStateMixin {
  final PortMappingStore _store = PortMappingStore();
  final Set<String> _busy = <String>{};

  late final AnimationController _slide;
  List<PortMappingRule> _rules = const [];
  bool _loading = true;
  String? _error;

  String get _deviceId => widget.controller.targetDeviceId;

  @override
  void initState() {
    super.initState();
    _slide = AnimationController(
      vsync: this,
      duration: OsmiumMotion.pagePush,
      reverseDuration: OsmiumMotion.pagePop,
      value: widget.visible ? 1 : 0,
    );
    _load();
  }

  @override
  void didUpdateWidget(covariant PortMappingPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.visible == oldWidget.visible) return;
    _error = null;
    if (widget.visible) {
      // Someone may have touched the rules while the page was closed.
      _load();
      if (OsmiumMotion.reduced(context)) {
        _slide.value = 1;
      } else {
        _slide.forward();
      }
    } else if (OsmiumMotion.reduced(context)) {
      _slide.value = 0;
    } else {
      _slide.reverse();
    }
  }

  @override
  void dispose() {
    _slide.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final rules = await _store.load(_deviceId);
    if (!mounted) return;
    setState(() {
      _rules = rules;
      _loading = false;
    });
  }

  Future<void> _persist(List<PortMappingRule> rules) async {
    setState(() => _rules = rules);
    await _store.save(_deviceId, rules);
  }

  bool _isRunning(PortMappingRule rule) =>
      widget.controller.isPortMappingEnabled(rule.id);

  Future<void> _toggle(PortMappingRule rule, bool enabled) async {
    setState(() {
      _busy.add(rule.id);
      _error = null;
    });
    String? error;
    if (enabled) {
      error = await widget.controller.startPortMapping(rule);
    } else {
      widget.controller.stopPortMapping(rule.id);
    }
    if (!mounted) return;
    setState(() {
      _busy.remove(rule.id);
      _error = error;
    });
  }

  /// Starts or stops every rule at once; the per-row switches show the result.
  Future<void> _setAll(bool enabled) async {
    final targets = _rules.where((rule) => _isRunning(rule) != enabled).toList();
    for (final rule in targets) {
      await _toggle(rule, enabled);
    }
  }

  Future<void> _addOrEdit([PortMappingRule? existing]) async {
    OsmiumHaptics.selection();
    final result = await showDialog<PortMappingRule>(
      context: context,
      builder: (_) => _RuleDialog(existing: existing, deviceId: _deviceId),
    );
    if (result == null || !mounted) return;
    final rules = List<PortMappingRule>.of(_rules);
    final index = rules.indexWhere((rule) => rule.id == result.id);
    final wasEnabled = existing != null && _isRunning(existing);
    if (wasEnabled) widget.controller.stopPortMapping(existing.id);
    if (index >= 0) {
      rules[index] = result;
    } else {
      rules.add(result);
    }
    await _persist(rules);
    if (wasEnabled) await _toggle(result, true);
  }

  Future<void> _delete(PortMappingRule rule) async {
    await _persist(_rules.where((item) => item.id != rule.id).toList());
    widget.controller.stopPortMapping(rule.id);
  }

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final pad = MediaQuery.paddingOf(context);
    final isLandscape = size.width > size.height;
    final railInset = isLandscape
        ? SessionRail.landscapeWidth + pad.right
        : SessionRail.portraitHeight + pad.bottom;
    final panelWidth = math.min(
      348.0,
      math.max(240.0, size.width - railInset - 40),
    );
    final portraitMaxHeight = math.min(
      size.height * 0.72,
      math.max(200.0, size.height - railInset - pad.top - 16),
    );
    final extent = isLandscape ? panelWidth : portraitMaxHeight;

    return AnimatedBuilder(
      animation: _slide,
      builder: (context, child) {
        final t = _slide.value.clamp(0.0, 1.0);
        if (t <= 0) return const SizedBox.shrink();
        final curve = _slide.status == AnimationStatus.reverse
            ? OsmiumMotion.exitCurve
            : OsmiumMotion.pushCurve;
        final eased = curve.transform(t).clamp(0.0, 1.0);
        final travel = (1 - eased) * extent;
        return IgnorePointer(
          ignoring: t < 0.02,
          child: Stack(
            fit: StackFit.expand,
            children: [
              // Tapping the picture (or anything beside the panel) closes it.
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
                right: isLandscape ? railInset : 0,
                bottom: isLandscape ? 0 : railInset,
                child: ClipRect(
                  child: Align(
                    alignment: isLandscape
                        ? Alignment.centerRight
                        : Alignment.bottomCenter,
                    child: Transform.translate(
                      offset: isLandscape ? Offset(travel, 0) : Offset(0, travel),
                      // Swallows taps so they do not fall through the glass.
                      child: GestureDetector(onTap: () {}, child: child),
                    ),
                  ),
                ),
              ),
            ],
          ),
        );
      },
      child: SessionDarkTheme(
        // The panel is a sibling of the session view, not a child of it, so it
        // needs the dark Miuix theme itself for the switches.
        child: SizedBox(
          width: isLandscape ? panelWidth : double.infinity,
          height: isLandscape ? double.infinity : null,
          child: ConstrainedBox(
            constraints: isLandscape
                ? const BoxConstraints.expand()
                : BoxConstraints(maxHeight: portraitMaxHeight),
            child: SessionPanelShell(
              docked: true,
              isLandscape: isLandscape,
              child: _buildBody(isLandscape, pad),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildBody(bool isLandscape, EdgeInsets pad) {
    return Padding(
      padding: EdgeInsets.fromLTRB(14, isLandscape ? pad.top + 14 : 8, 14, 0),
      child: Column(
        mainAxisSize: isLandscape ? MainAxisSize.max : MainAxisSize.min,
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
          const SizedBox(height: 6),
          Text(
            context.l10n.listensOnlyOn127001AndLetsTheHostConnectToTheTar,
            style: TextStyle(
              fontFamily: OsmiumTheme.fontFamily,
              fontSize: 11.5,
              height: 1.35,
              color: Colors.white.withValues(alpha: 0.44),
            ),
          ),
          const SizedBox(height: 14),
          _buildQuickTiles(),
          const SizedBox(height: 12),
          Container(height: 0.75, color: OsmiumColors.sessionGlassHairline),
          if (isLandscape)
            Expanded(child: _buildScroll(pad, isLandscape))
          else
            Flexible(child: _buildScroll(pad, isLandscape)),
        ],
      ),
    );
  }

  Widget _buildHeader() {
    final running = _rules.where(_isRunning).length;
    return Row(
      children: [
        if (widget.onBack != null) ...[
          SessionIconButton(
            icon: Icons.arrow_back_rounded,
            size: 30,
            iconSize: 17,
            onTap: widget.onBack,
          ),
          const SizedBox(width: 10),
        ],
        Expanded(
          child: Text(
            context.l10n.portMapping,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              fontFamily: OsmiumTheme.fontFamily,
              fontSize: 20,
              fontWeight: FontWeight.w700,
              height: 1.25,
              color: Colors.white,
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
          child: Text(
            context.l10n.portMappingListening(running, _rules.length),
            style: OsmiumTheme.monoStyle(
              fontSize: 10.5,
              fontWeight: FontWeight.w600,
              color: OsmiumColors.accentOnGlass,
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildQuickTiles() {
    final anyRunning = _rules.any(_isRunning);
    final anyStopped = _rules.any((rule) => !_isRunning(rule));
    final busy = _busy.isNotEmpty;
    final tiles = [
      SessionQuickTile(
        icon: Icons.add_rounded,
        label: context.l10n.addRule,
        compact: true,
        onTap: () => _addOrEdit(),
      ),
      SessionQuickTile(
        icon: Icons.play_arrow_rounded,
        label: context.l10n.startAll,
        compact: true,
        active: anyRunning && !anyStopped,
        onTap: busy || !anyStopped ? null : () => _setAll(true),
      ),
      SessionQuickTile(
        icon: Icons.stop_rounded,
        label: context.l10n.stopAll,
        compact: true,
        onTap: busy || !anyRunning ? null : () => _setAll(false),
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

  Widget _buildScroll(EdgeInsets pad, bool isLandscape) {
    return SingleChildScrollView(
      padding: EdgeInsets.only(
        top: 10,
        bottom: (isLandscape ? pad.bottom : 0) + 16,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SessionSectionTitle(context.l10n.rules, first: true),
          if (_error != null) _buildError(),
          SessionGroup(
            padding: const EdgeInsets.fromLTRB(12, 4, 8, 4),
            children: _loading
                ? const [
                    Padding(
                      padding: EdgeInsets.symmetric(vertical: 18),
                      child: Center(
                        child: SizedBox(
                          width: 20,
                          height: 20,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        ),
                      ),
                    ),
                  ]
                : _rules.isEmpty
                ? [_buildEmpty()]
                : [
                    for (var i = 0; i < _rules.length; i++) ...[
                      if (i > 0)
                        Container(
                          height: 0.75,
                          color: OsmiumColors.sessionGlassHairline,
                        ),
                      _buildRuleRow(_rules[i]),
                    ],
                  ],
          ),
        ],
      ),
    );
  }

  Widget _buildError() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 0, 4, 8),
      child: Row(
        children: [
          const Icon(
            Icons.error_outline_rounded,
            size: 15,
            color: OsmiumColors.dangerFgDark,
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              _error!,
              style: TextStyle(
                fontFamily: OsmiumTheme.fontFamily,
                fontSize: 11.5,
                color: OsmiumColors.dangerFgDark,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildEmpty() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 20, 8, 20),
      child: Text(
        context.l10n.noRulesYetAddOneToForwardALocalPortToAnAddressOn,
        textAlign: TextAlign.center,
        style: TextStyle(
          fontFamily: OsmiumTheme.fontFamily,
          fontSize: 11.5,
          height: 1.5,
          color: Colors.white.withValues(alpha: 0.38),
        ),
      ),
    );
  }

  Widget _buildRuleRow(PortMappingRule rule) {
    final enabled = _isRunning(rule);
    final busy = _busy.contains(rule.id);
    final title = rule.name.isEmpty
        ? context.l10n.portMappingLocal(rule.localPort)
        : rule.name;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () => _addOrEdit(rule),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(0, 8, 0, 8),
        child: Row(
          children: [
            Container(
              width: 6,
              height: 6,
              margin: const EdgeInsets.only(right: 9),
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: enabled
                    ? OsmiumColors.accentOnGlass
                    : Colors.white.withValues(alpha: 0.22),
              ),
            ),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontFamily: OsmiumTheme.fontFamily,
                      fontSize: 13.5,
                      fontWeight: FontWeight.w500,
                      height: 1.25,
                      color: Colors.white.withValues(
                        alpha: enabled ? 0.96 : 0.82,
                      ),
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    '被控端 ${rule.targetAddress}:${rule.targetPort} → 本机 :${rule.localPort}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: OsmiumTheme.monoStyle(
                      fontSize: 10.5,
                      color: enabled
                          ? OsmiumColors.accentOnGlass.withValues(alpha: 0.82)
                          : Colors.white.withValues(alpha: 0.38),
                    ),
                  ),
                ],
              ),
            ),
            if (enabled && !rule.isUdp) ...[
              SessionIconButton(
                icon: Icons.open_in_browser_rounded,
                size: 28,
                iconSize: 16,
                onTap: () {
                  final scheme = rule.openScheme.isNotEmpty ? rule.openScheme : 'http';
                  DeviceAuxSessionManager.openUrlExternally(
                    '$scheme://127.0.0.1:${rule.localPort}',
                  );
                },
              ),
              const SizedBox(width: 2),
            ],
            if (enabled) ...[
              SessionIconButton(
                icon: Icons.copy_rounded,
                size: 28,
                iconSize: 15,
                onTap: () {
                  Clipboard.setData(
                    ClipboardData(text: '127.0.0.1:${rule.localPort}'),
                  );
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(
                      content: Text('已复制 127.0.0.1:${rule.localPort}'),
                      duration: const Duration(seconds: 2),
                    ),
                  );
                },
              ),
              const SizedBox(width: 4),
            ],
            if (busy)
              const Padding(
                padding: EdgeInsets.symmetric(horizontal: 6),
                child: SizedBox(
                  width: 40,
                  height: 18,
                  child: Center(
                    child: SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                  ),
                ),
              )
            else
              MiuixSwitch(
                value: enabled,
                onChanged: (value) => _toggle(rule, value),
              ),
            const SizedBox(width: 4),
            SessionIconButton(
              icon: Icons.delete_outline_rounded,
              size: 28,
              iconSize: 16,
              danger: true,
              onTap: () => _delete(rule),
            ),
          ],
        ),
      ),
    );
  }
}

/// Add / edit form. Kept as a small dialog because it is four short fields
/// that should not take the user away from the list of rules.
class _RuleDialog extends StatefulWidget {
  const _RuleDialog({required this.deviceId, this.existing});

  final String deviceId;
  final PortMappingRule? existing;

  @override
  State<_RuleDialog> createState() => _RuleDialogState();
}

class _RuleDialogState extends State<_RuleDialog> {
  late final TextEditingController _name = TextEditingController(
    text: widget.existing?.name ?? '',
  );
  late final TextEditingController _localPort = TextEditingController(
    text: widget.existing?.localPort.toString() ?? '',
  );
  late final TextEditingController _targetAddress = TextEditingController(
    text: widget.existing?.targetAddress ?? '127.0.0.1',
  );
  late final TextEditingController _targetPort = TextEditingController(
    text: widget.existing?.targetPort.toString() ?? '',
  );
  String? _error;

  @override
  void dispose() {
    _name.dispose();
    _localPort.dispose();
    _targetAddress.dispose();
    _targetPort.dispose();
    super.dispose();
  }

  void _submit() {
    final localPort = int.tryParse(_localPort.text.trim()) ?? 0;
    final targetPort = int.tryParse(_targetPort.text.trim()) ?? 0;
    final address = _targetAddress.text.trim();
    if (localPort < 1 || localPort > 65535) {
      setState(() => _error = context.l10n.localPortMustBeBetween1And65535);
      return;
    }
    if (targetPort < 1 || targetPort > 65535) {
      setState(() => _error = context.l10n.targetPortMustBeBetween1And65535);
      return;
    }
    if (!PortMappingClient.isValidTargetAddress(address)) {
      setState(() => _error = context.l10n.targetAddressIsnTAValidIpOrHostname);
      return;
    }
    final existing = widget.existing;
    Navigator.of(context).pop(
      PortMappingRule(
        id: existing?.id ?? DateTime.now().microsecondsSinceEpoch.toString(),
        deviceId: widget.deviceId,
        name: _name.text.trim(),
        localPort: localPort,
        targetAddress: address,
        targetPort: targetPort,
        protocol: existing?.protocol ?? 'tcp',
        bindAddress: existing?.bindAddress ?? '127.0.0.1',
        autoStart: existing?.autoStart ?? false,
        openScheme: existing?.openScheme ?? 'http',
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return SessionDarkTheme(
      child: AlertDialog(
        backgroundColor: const Color(0xFF171C26),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(18),
          side: const BorderSide(
            color: OsmiumColors.sessionGlassBorder,
            width: 0.75,
          ),
        ),
        title: Text(
          widget.existing == null ? context.l10n.newPortMapping : context.l10n.editPortMapping,
          style: const TextStyle(
            fontFamily: OsmiumTheme.fontFamily,
            fontSize: 17,
            fontWeight: FontWeight.w600,
            color: Colors.white,
          ),
        ),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              _field(
                controller: _targetAddress,
                label: '被控端服务地址（本机填 127.0.0.1）',
              ),
              const SizedBox(height: 10),
              _field(
                controller: _targetPort,
                label: '被控端服务端口',
                hint: context.l10n.eG80,
                digits: true,
              ),
              const SizedBox(height: 10),
              _field(
                controller: _localPort,
                label: '映射到本机的访问端口',
                hint: context.l10n.eG8080,
                digits: true,
              ),
              const SizedBox(height: 10),
              _field(
                controller: _name,
                label: context.l10n.nameOptional,
                hint: context.l10n.eGHomeDashboard,
              ),
              if (_error != null)
                Padding(
                  padding: const EdgeInsets.only(top: 12),
                  child: Row(
                    children: [
                      const Icon(
                        Icons.error_outline_rounded,
                        size: 15,
                        color: OsmiumColors.dangerFgDark,
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          _error!,
                          style: TextStyle(
                            fontFamily: OsmiumTheme.fontFamily,
                            fontSize: 11.5,
                            color: OsmiumColors.dangerFgDark,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: Text(
              context.l10n.actionCancel,
              style: TextStyle(
                fontFamily: OsmiumTheme.fontFamily,
                color: Colors.white.withValues(alpha: 0.6),
              ),
            ),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: OsmiumColors.accentOnGlass,
              foregroundColor: const Color(0xFF0A1018),
            ),
            onPressed: _submit,
            child: Text(context.l10n.actionSave),
          ),
        ],
      ),
    );
  }

  Widget _field({
    required TextEditingController controller,
    required String label,
    String? hint,
    bool digits = false,
  }) {
    return TextField(
      controller: controller,
      keyboardType: digits ? TextInputType.number : TextInputType.text,
      inputFormatters: digits ? [FilteringTextInputFormatter.digitsOnly] : null,
      style: TextStyle(
        fontFamily: OsmiumTheme.fontFamily,
        fontSize: 14,
        color: Colors.white,
      ),
      decoration: InputDecoration(
        labelText: label,
        hintText: hint,
        isDense: true,
        labelStyle: TextStyle(
          fontFamily: OsmiumTheme.fontFamily,
          fontSize: 12.5,
          color: Colors.white.withValues(alpha: 0.5),
        ),
        hintStyle: TextStyle(
          fontFamily: OsmiumTheme.fontFamily,
          fontSize: 13,
          color: Colors.white.withValues(alpha: 0.26),
        ),
        filled: true,
        fillColor: Colors.white.withValues(alpha: 0.05),
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 12,
          vertical: 12,
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: const BorderSide(
            color: OsmiumColors.sessionGlassHairline,
            width: 0.75,
          ),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: BorderSide(
            color: OsmiumColors.accentOnGlass.withValues(alpha: 0.7),
            width: 0.9,
          ),
        ),
      ),
    );
  }
}
