import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:osmium_mobile/core/models/port_mapping_rule.dart';
import 'package:osmium_mobile/services/session/device_aux_session_manager.dart';
import 'package:osmium_mobile/services/storage/port_mapping_store.dart';
import 'package:osmium_mobile/state/app_controller.dart';

/// Headless Device Detail Port Forwarding page on Android:
/// - Manages TCP + UDP rules without opening a remote desktop video stream.
/// - Reuses the same `PortMappingStore` as the in-session `PortMappingPanel`.
/// - Supports `127.0.0.1` (local) and `0.0.0.0` (LAN share with D3 Wi-Fi-change auto-stop).
/// - Starts `OsmiumTunnelService` foreground service while rules are active.
class DevicePortMappingPage extends ConsumerStatefulWidget {
  const DevicePortMappingPage({
    super.key,
    required this.deviceId,
    required this.deviceName,
    this.sameAccount = true,
    this.accessCode,
  });

  final String deviceId;
  final String deviceName;
  final bool sameAccount;
  final String? accessCode;

  @override
  ConsumerState<DevicePortMappingPage> createState() =>
      _DevicePortMappingPageState();
}

class _DevicePortMappingPageState extends ConsumerState<DevicePortMappingPage> {
  final PortMappingStore _store = PortMappingStore();
  List<PortMappingRule> _rules = const [];
  final Set<String> _busy = <String>{};
  MobileAuxSessionLease? _lease;
  bool _loading = true;
  bool _connecting = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    final loaded = await _store.load(widget.deviceId);
    if (!mounted) return;
    setState(() {
      _rules = loaded;
      _loading = false;
    });

    // Auto-start rules marked with `autoStart` if any exist.
    final autoRules = loaded.where((r) => r.autoStart).toList();
    if (autoRules.isNotEmpty) {
      await _ensureLease();
      for (final r in autoRules) {
        if (!mounted) break;
        final client = _lease?.session.portMapping;
        if (client != null && !client.isEnabled(r.id)) {
          await _toggleRule(r, true);
        }
      }
    }
  }

  Future<bool> _ensureLease() async {
    if (_lease != null && !_lease!.session.isDisposed) return true;
    setState(() {
      _connecting = true;
      _error = null;
    });
    final mgr = ref.read(deviceAuxSessionManagerProvider);
    final res = await mgr.acquire(
      deviceId: widget.deviceId,
      accessCode: widget.accessCode,
      sameAccountConnect: widget.sameAccount,
    );
    if (!mounted) {
      res.lease?.release();
      return false;
    }
    if (!res.ok || res.lease == null) {
      setState(() {
        _connecting = false;
        _error = res.error == DeviceAuxSessionManager.peerUpgradeRequiredCode
            ? '对端 Osmium Plus 版本过低，请升级电脑端以支持无画面端口转发与 UDP 转发。'
            : res.error;
      });
      return false;
    }
    setState(() {
      _lease = res.lease;
      _connecting = false;
    });
    unawaited(mgr.syncForegroundService());
    return true;
  }

  Future<void> _toggleRule(PortMappingRule rule, bool enable) async {
    if (_busy.contains(rule.id)) return;
    setState(() {
      _busy.add(rule.id);
      _error = null;
    });
    try {
      if (enable) {
        final ok = await _ensureLease();
        if (!ok || _lease == null) return;
        final err = await _lease!.session.portMapping.start(rule);
        if (!mounted) return;
        if (err != null) {
          setState(() => _error = err);
        }
      } else {
        final active = _lease?.session ??
            ref.read(deviceAuxSessionManagerProvider).getActiveSession(widget.deviceId);
        active?.portMapping.stop(rule.id);
      }
      await ref.read(deviceAuxSessionManagerProvider).syncForegroundService();
    } finally {
      if (mounted) {
        setState(() => _busy.remove(rule.id));
      }
    }
  }

  Future<void> _addOrEditRule([PortMappingRule? existing]) async {
    final nameCtrl = TextEditingController(text: existing?.name ?? '');
    final localCtrl = TextEditingController(
      text: existing != null ? '${existing.localPort}' : '',
    );
    final hostCtrl = TextEditingController(
      text: existing?.targetAddress ?? '127.0.0.1',
    );
    final targetCtrl = TextEditingController(
      text: existing != null ? '${existing.targetPort}' : '',
    );
    var protocol = existing?.protocol ?? 'tcp';
    var bindAddress = existing?.bindAddress ?? '127.0.0.1';
    var openScheme = existing?.openScheme ?? 'http';
    var autoStart = existing?.autoStart ?? false;

    final saved = await showDialog<PortMappingRule>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDlgState) => AlertDialog(
          title: Text(existing == null ? '新增端口转发' : '编辑端口转发'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(
                  controller: nameCtrl,
                  decoration: const InputDecoration(labelText: '规则名称'),
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    const Text('协议：'),
                    ChoiceChip(
                      label: const Text('TCP'),
                      selected: protocol == 'tcp',
                      onSelected: (_) => setDlgState(() => protocol = 'tcp'),
                    ),
                    const SizedBox(width: 8),
                    ChoiceChip(
                      label: const Text('UDP'),
                      selected: protocol == 'udp',
                      onSelected: (_) => setDlgState(() => protocol = 'udp'),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                TextField(
                  controller: hostCtrl,
                  decoration: const InputDecoration(
                    labelText: '被控端服务地址（电脑本机填 127.0.0.1）',
                  ),
                ),
                TextField(
                  controller: targetCtrl,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(
                    labelText: '被控端服务端口（如电脑网站端口 80 / 8080）',
                  ),
                ),
                const SizedBox(height: 8),
                DropdownButtonFormField<String>(
                  initialValue: bindAddress == '0.0.0.0' ? '0.0.0.0' : '127.0.0.1',
                  decoration: const InputDecoration(
                    labelText: '映射到手机的监听地址',
                    helperText: '0.0.0.0 供局域网共享，切换 Wi-Fi 时自动停止',
                  ),
                  items: const [
                    DropdownMenuItem(value: '127.0.0.1', child: Text('127.0.0.1（仅本机访问）')),
                    DropdownMenuItem(value: '0.0.0.0', child: Text('0.0.0.0（局域网共享）')),
                  ],
                  onChanged: (v) {
                    if (v != null) setDlgState(() => bindAddress = v);
                  },
                ),
                TextField(
                  controller: localCtrl,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(
                    labelText: '映射到手机的访问端口（访问 127.0.0.1:此端口）',
                  ),
                ),
                const SizedBox(height: 8),
                DropdownButtonFormField<String>(
                  initialValue: openScheme,
                  decoration: const InputDecoration(labelText: '快捷打开方式'),
                  items: const [
                    DropdownMenuItem(value: '', child: Text('不设置')),
                    DropdownMenuItem(value: 'http', child: Text('http://')),
                    DropdownMenuItem(value: 'https', child: Text('https://')),
                  ],
                  onChanged: (v) {
                    if (v != null) setDlgState(() => openScheme = v);
                  },
                ),
                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  value: autoStart,
                  onChanged: (v) => setDlgState(() => autoStart = v == true),
                  title: const Text('进入时自动启动'),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () {
                final lp = int.tryParse(localCtrl.text.trim()) ?? 0;
                final tp = int.tryParse(targetCtrl.text.trim()) ?? 0;
                final host = hostCtrl.text.trim();
                final name = nameCtrl.text.trim();
                if (name.isEmpty ||
                    lp < 1 ||
                    lp > 65535 ||
                    tp < 1 ||
                    tp > 65535 ||
                    host.isEmpty) {
                  return;
                }
                Navigator.of(ctx).pop(
                  PortMappingRule(
                    id: existing?.id ??
                        'pm-${DateTime.now().microsecondsSinceEpoch}',
                    deviceId: widget.deviceId,
                    name: name,
                    localPort: lp,
                    targetAddress: host,
                    targetPort: tp,
                    protocol: protocol,
                    bindAddress: bindAddress,
                    autoStart: autoStart,
                    openScheme: openScheme,
                  ),
                );
              },
              child: const Text('保存'),
            ),
          ],
        ),
      ),
    );
    nameCtrl.dispose();
    localCtrl.dispose();
    hostCtrl.dispose();
    targetCtrl.dispose();

    if (saved == null) return;
    final updated = _rules.toList();
    if (existing != null) {
      final active = _lease?.session ??
          ref.read(deviceAuxSessionManagerProvider).getActiveSession(widget.deviceId);
      active?.portMapping.stop(existing.id);
      final idx = updated.indexWhere((r) => r.id == existing.id);
      if (idx >= 0) {
        updated[idx] = saved;
      } else {
        updated.add(saved);
      }
    } else {
      updated.add(saved);
    }
    await _store.save(widget.deviceId, updated);
    if (!mounted) return;
    setState(() => _rules = updated);
  }

  Future<void> _deleteRule(PortMappingRule rule) async {
    final active = _lease?.session ??
        ref.read(deviceAuxSessionManagerProvider).getActiveSession(widget.deviceId);
    active?.portMapping.stop(rule.id);
    final updated = _rules.where((r) => r.id != rule.id).toList();
    await _store.save(widget.deviceId, updated);
    if (!mounted) return;
    setState(() => _rules = updated);
    await ref.read(deviceAuxSessionManagerProvider).syncForegroundService();
  }

  @override
  void dispose() {
    // Keep lease alive if active rules remain running in background; release only when 0 rules active.
    final active = _lease?.session.portMapping.activeRuleCount ?? 0;
    if (active == 0) {
      _lease?.release();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final mgr = ref.watch(deviceAuxSessionManagerProvider);
    final activeSession = _lease?.session ?? mgr.getActiveSession(widget.deviceId);
    final client = activeSession?.portMapping;

    return Scaffold(
      appBar: AppBar(
        title: Text('端口转发 · ${widget.deviceName}'),
        actions: [
          IconButton(
            icon: const Icon(Icons.add_rounded),
            tooltip: '新增规则',
            onPressed: () => _addOrEditRule(),
          ),
        ],
      ),
      body: SafeArea(
        child: Column(
          children: [
            if (_connecting)
              const LinearProgressIndicator(minHeight: 3),
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 10, 12, 0),
              child: Text(
                '将被控电脑上的端口映射到手机本地使用：开启规则后，直接在手机浏览器访问 http://127.0.0.1:本机端口（后台会自动保活不断连）。',
                style: TextStyle(
                  fontSize: 12,
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
            ),
            if (_error != null)
              Container(
                width: double.infinity,
                margin: const EdgeInsets.all(12),
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: Theme.of(context).colorScheme.errorContainer,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Text(
                  _error!,
                  style: TextStyle(
                    color: Theme.of(context).colorScheme.onErrorContainer,
                    fontSize: 13,
                  ),
                ),
              ),
            Expanded(
              child: _loading
                  ? const Center(child: CircularProgressIndicator())
                  : _rules.isEmpty
                      ? Center(
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              const Text('暂无端口转发规则'),
                              const SizedBox(height: 12),
                              FilledButton.icon(
                                onPressed: () => _addOrEditRule(),
                                icon: const Icon(Icons.add_rounded),
                                label: const Text('新增 TCP / UDP 规则'),
                              ),
                            ],
                          ),
                        )
                      : ListView.separated(
                          padding: const EdgeInsets.all(12),
                          itemCount: _rules.length,
                          separatorBuilder: (_, _) => const SizedBox(height: 8),
                          itemBuilder: (context, idx) {
                            final rule = _rules[idx];
                            final enabled = client?.isEnabled(rule.id) == true;
                            final busy = _busy.contains(rule.id);
                            return Card(
                              child: ListTile(
                                title: Text(rule.name),
                                subtitle: Text(rule.summary),
                                trailing: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    if (enabled &&
                                        !rule.isUdp &&
                                        rule.openScheme.isNotEmpty)
                                      IconButton(
                                        icon: const Icon(Icons.open_in_browser_rounded),
                                        tooltip: '打开 ${rule.openScheme}://127.0.0.1:${rule.localPort}',
                                        onPressed: () => DeviceAuxSessionManager.openUrlExternally(
                                          '${rule.openScheme}://127.0.0.1:${rule.localPort}',
                                        ),
                                      ),
                                    if (enabled)
                                      IconButton(
                                        icon: const Icon(Icons.copy_rounded, size: 18),
                                        tooltip: '复制本机地址',
                                        onPressed: () {
                                          Clipboard.setData(
                                            ClipboardData(text: '127.0.0.1:${rule.localPort}'),
                                          );
                                          ScaffoldMessenger.of(context).showSnackBar(
                                            SnackBar(
                                              content: Text('已复制 127.0.0.1:${rule.localPort}'),
                                            ),
                                          );
                                        },
                                      ),
                                    Switch(
                                      value: enabled,
                                      onChanged: busy
                                          ? null
                                          : (v) => _toggleRule(rule, v),
                                    ),
                                    PopupMenuButton<String>(
                                      onSelected: (v) {
                                        if (v == 'edit') {
                                          unawaited(_addOrEditRule(rule));
                                        } else if (v == 'delete') {
                                          unawaited(_deleteRule(rule));
                                        }
                                      },
                                      itemBuilder: (_) => const [
                                        PopupMenuItem(value: 'edit', child: Text('编辑')),
                                        PopupMenuItem(value: 'delete', child: Text('删除')),
                                      ],
                                    ),
                                  ],
                                ),
                              ),
                            );
                          },
                        ),
            ),
          ],
        ),
      ),
    );
  }
}
