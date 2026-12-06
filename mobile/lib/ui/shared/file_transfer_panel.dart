import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:osmium_mobile/core/theme/osmium_motion.dart';
import 'package:osmium_mobile/services/session/aux_channel.dart';
import 'package:osmium_mobile/services/session/device_aux_session_manager.dart';
import 'package:osmium_mobile/services/session/file_workspace_client.dart';
import 'package:osmium_mobile/services/session/remote_session_controller.dart';
import 'package:osmium_mobile/state/app_controller.dart';
import 'package:osmium_mobile/ui/session/widgets/session_rail.dart';

class _ActiveTransferItem {
  _ActiveTransferItem({
    required this.name,
    required this.isUpload,
    required this.totalBytes,
  });

  final String name;
  final bool isUpload;
  final int totalBytes;
  int transferredBytes = 0;
  bool done = false;
  bool failed = false;
  bool cancelled = false;
  String? error;
  String? savedPath;
}

/// Unified bidirectional file browser & transfer controller widget.
/// Pure transfer tool: read-only browse, mkdir, multi-file upload & resumable download.
/// Explicitly NO remote delete, rename, or move actions.
class FileTransferContent extends StatefulWidget {
  const FileTransferContent({
    super.key,
    required this.deviceName,
    required this.channel,
    this.initialSharedUris = const [],
  });

  final String deviceName;
  final AuxTransferChannel channel;
  final List<String> initialSharedUris;

  @override
  State<FileTransferContent> createState() => _FileTransferContentState();
}

class _FileTransferContentState extends State<FileTransferContent> {
  late FileWorkspaceClient _workspace;
  List<RemoteWorkspaceRoot> _roots = const [];
  bool _showingComputer = false;
  String _currentPath = '';
  String _displayPath = '';
  List<RemoteWorkspaceEntry> _entries = const [];
  int? _nextOffset;
  bool _canUpload = true;
  bool _canDownload = true;
  bool _loading = true;
  String? _error;
  String? _notice;
  final List<_ActiveTransferItem> _jobs = <_ActiveTransferItem>[];

  bool get _hasThisPc => _roots.length > 1;

  @override
  void initState() {
    super.initState();
    _workspace = FileWorkspaceClient(widget.channel);
    unawaited(_bootstrap());
  }

  @override
  void didUpdateWidget(covariant FileTransferContent oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.channel, widget.channel)) {
      _workspace.dispose();
      _workspace = FileWorkspaceClient(widget.channel);
      unawaited(_bootstrap());
    }
  }

  @override
  void dispose() {
    _workspace.dispose();
    super.dispose();
  }

  Future<void> _bootstrap() async {
    if (mounted) {
      setState(() {
        _loading = true;
        _error = null;
        _notice = null;
      });
    }
    var hasThisPc = false;
    try {
      final meta = await _workspace.listRootsWithMeta();
      if (!mounted) return;
      hasThisPc = meta.roots.length > 1;
      setState(() {
        _roots = meta.roots;
        _canUpload = meta.canUpload;
        _canDownload = meta.canDownload;
      });
    } catch (_) {
      // Older hosts may not support `roots`; fall back to default Download folder.
    }

    if (hasThisPc && widget.initialSharedUris.isEmpty) {
      if (mounted) {
        setState(() {
          _showingComputer = true;
          _currentPath = '';
          _displayPath = '此电脑';
          _entries = const [];
          _nextOffset = null;
          _loading = false;
        });
      }
      return;
    }

    await _loadFolder('', offset: 0, append: false);
    if (widget.initialSharedUris.isNotEmpty) {
      unawaited(_uploadSharedUris(widget.initialSharedUris));
    }
  }

  void _openThisPc() {
    if (!_hasThisPc || !mounted) return;
    setState(() {
      _showingComputer = true;
      _currentPath = '';
      _displayPath = '此电脑';
      _entries = const [];
      _nextOffset = null;
      _error = null;
      _loading = false;
    });
  }

  Future<void> _loadFolder(
    String path, {
    int offset = 0,
    bool append = false,
  }) async {
    if (!mounted) return;
    setState(() {
      _showingComputer = false;
      _loading = true;
      _error = null;
    });
    try {
      final folder = await _workspace.listRemote(path, offset: offset);
      if (!mounted) return;
      setState(() {
        _showingComputer = false;
        _currentPath = path;
        _displayPath = folder.path;
        _entries = append ? [..._entries, ...folder.entries] : folder.entries;
        _nextOffset = folder.nextOffset;
        _canUpload = folder.canUpload;
        _canDownload = folder.canDownload;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = _friendlyError(e);
      });
    }
  }

  static String _friendlyError(Object e) {
    final raw = e.toString().replaceFirst('Bad state: ', '').trim();
    return switch (raw) {
      'denied' => '对端未开启文件传输权限或当前目录禁止访问',
      'target' => '无法写入目标位置（系统盘根目录等受保护目录请进入子文件夹再上传）',
      'busy' => '对端传输队列繁忙，请稍后重试',
      'timeout' => '连接超时，请检查网络或重试',
      'unsupported' => '对端暂不支持此操作',
      'Transfer cancelled' => '已取消传输',
      'Upload failed' => '上传中断（可重试续传）',
      'Download interrupted' => '下载中断（可重试续传）',
      _ => raw,
    };
  }

  String _joinRemote(String dir, String name) {
    if (dir.isEmpty) return name;
    return dir.endsWith('/') ? '$dir$name' : '$dir/$name';
  }

  bool _isDriveRootPath(String p) {
    final t = p.endsWith('/') ? p.substring(0, p.length - 1) : p;
    return t.length == 2 && t[1] == ':';
  }

  void _goUp() {
    if (_showingComputer) return;
    if (_currentPath.isEmpty || _isDriveRootPath(_currentPath)) {
      if (_hasThisPc) {
        _openThisPc();
      }
      return;
    }
    final trimmed = _currentPath.endsWith('/')
        ? _currentPath.substring(0, _currentPath.length - 1)
        : _currentPath;
    final slash = trimmed.lastIndexOf('/');
    if (slash < 0) {
      if (_hasThisPc) {
        _openThisPc();
      } else {
        unawaited(_loadFolder(''));
      }
      return;
    }
    var parent = trimmed.substring(0, slash);
    if (parent.length == 2 && parent[1] == ':') {
      parent = '$parent/';
    }
    unawaited(_loadFolder(parent));
  }

  Future<void> _pickAndUpload() async {
    if (!_canUpload) return;
    FilePickerResult? result;
    try {
      result = await FilePicker.platform.pickFiles(
        allowMultiple: true,
        withData: false,
      );
    } catch (e) {
      if (mounted) {
        setState(() => _error = '打开系统文件选择器失败：${_friendlyError(e)}');
      }
      return;
    }
    if (result == null || result.files.isEmpty) return;

    final targetDir = _showingComputer ? '' : _currentPath;
    if (_showingComputer && mounted) {
      setState(() {
        _notice = '当前位于「此电脑」，文件将上传至电脑默认 Download 目录';
      });
    }

    final maxParallel = _workspace.effectiveMaxParallel;
    final queue = result.files.toList();
    final active = <Future<void>>[];

    for (final picked in queue) {
      final rawPath = picked.path;
      final identifier = picked.identifier;
      File? resolvedLocalFile;
      if (rawPath != null &&
          rawPath.isNotEmpty &&
          !rawPath.startsWith('content://')) {
        final candidate = File(rawPath);
        if (await candidate.exists()) {
          resolvedLocalFile = candidate;
        }
      }
      final File? localFile = resolvedLocalFile;
      final contentUri = (rawPath != null && rawPath.startsWith('content://'))
          ? rawPath
          : (identifier != null && identifier.startsWith('content://'))
              ? identifier
              : null;
      final memBytes = picked.bytes;

      final initialSize = localFile != null
          ? await localFile.length()
          : (picked.size > 0 ? picked.size : (memBytes?.length ?? 0));

      final job = _ActiveTransferItem(
        name: picked.name,
        isUpload: true,
        totalBytes: initialSize,
      );
      if (mounted) setState(() => _jobs.insert(0, job));

      Future<void> runOne() async {
        try {
          final String dest;
          if (localFile != null) {
            dest = await _workspace.uploadLocalFile(
              file: localFile,
              remoteTargetPath: FileWorkspaceClient.joinRemotePath(
                targetDir,
                picked.name,
              ),
              onProgress: (sent, total) {
                if (!mounted) return;
                setState(() => job.transferredBytes = sent);
              },
              isCancelled: () => job.cancelled,
            );
          } else if (contentUri != null) {
            dest = await _workspace.uploadContentUri(
              contentUri: contentUri,
              remoteFolder: targetDir,
              fileNameOverride: picked.name,
              onProgress: (sent, total) {
                if (!mounted) return;
                setState(() => job.transferredBytes = sent);
              },
              isCancelled: () => job.cancelled,
            );
          } else if (memBytes != null) {
            dest = await _workspace.uploadBytes(
              bytes: memBytes,
              remoteTargetPath: FileWorkspaceClient.joinRemotePath(
                targetDir,
                picked.name,
              ),
              onProgress: (sent, total) {
                if (!mounted) return;
                setState(() => job.transferredBytes = sent);
              },
              isCancelled: () => job.cancelled,
            );
          } else {
            throw StateError('无法读取所选文件，请尝试从本地存储重新选择');
          }
          if (!mounted) return;
          setState(() {
            job.done = true;
            job.transferredBytes = job.totalBytes;
            job.savedPath = dest;
          });
        } catch (e) {
          if (!mounted) return;
          setState(() {
            job.failed = true;
            job.error = _friendlyError(e);
          });
        }
      }

      late final Future<void> f;
      f = runOne().whenComplete(() => active.remove(f));
      active.add(f);
      if (active.length >= maxParallel) {
        await Future.any(active);
      }
    }
    if (active.isNotEmpty) {
      await Future.wait(active);
    }
    if (mounted && !_showingComputer) {
      await _loadFolder(_currentPath);
    }
  }

  Future<void> _uploadSharedUris(List<String> uris) async {
    final targetDir = _showingComputer ? '' : _currentPath;
    for (final uri in uris) {
      final job = _ActiveTransferItem(
        name: uri.split('/').last,
        isUpload: true,
        totalBytes: 0,
      );
      if (mounted) setState(() => _jobs.insert(0, job));
      try {
        final dest = await _workspace.uploadContentUri(
          contentUri: uri,
          remoteFolder: targetDir,
          onProgress: (sent, total) {
            if (!mounted) return;
            setState(() => job.transferredBytes = sent);
          },
          isCancelled: () => job.cancelled,
        );
        if (!mounted) return;
        setState(() {
          job.done = true;
          job.savedPath = dest;
        });
      } catch (e) {
        if (!mounted) return;
        setState(() {
          job.failed = true;
          job.error = _friendlyError(e);
        });
      }
    }
    if (mounted && !_showingComputer) {
      await _loadFolder(_currentPath);
    }
  }

  Future<void> _downloadEntry(RemoteWorkspaceEntry entry) async {
    if (!_canDownload || entry.directory) return;
    final job = _ActiveTransferItem(
      name: entry.name,
      isUpload: false,
      totalBytes: entry.size,
    );
    if (mounted) setState(() => _jobs.insert(0, job));

    try {
      final saved = await _workspace.downloadFile(
        remotePath: _joinRemote(_currentPath, entry.name),
        fileName: entry.name,
        size: entry.size,
        mtimeMs: entry.modifiedMs,
        onProgress: (recv, total) {
          if (!mounted) return;
          setState(() => job.transferredBytes = recv);
        },
        isCancelled: () => job.cancelled,
      );
      if (!mounted) return;
      setState(() {
        job.done = true;
        job.transferredBytes = job.totalBytes;
        job.savedPath = saved;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        job.failed = true;
        job.error = _friendlyError(e);
      });
    }
  }

  Future<void> _promptNewFolder() async {
    if (!_canUpload || _showingComputer) return;
    final ctrl = TextEditingController();
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('新建远程文件夹'),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          decoration: const InputDecoration(hintText: '输入文件夹名称'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(ctrl.text.trim()),
            child: const Text('创建'),
          ),
        ],
      ),
    );
    ctrl.dispose();
    if (name == null || name.isEmpty) return;
    try {
      await _workspace.createRemoteFolder(
        FileWorkspaceClient.joinRemotePath(_currentPath, name),
      );
      await _loadFolder(_currentPath);
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = _friendlyError(e));
    }
  }

  static String _fmtSize(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    if (bytes < 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(1)} GB';
  }

  static String _quickFolderTitle(RemoteWorkspaceRoot r) => switch (r.kind) {
        'download' => '下载 (Download)',
        'desktop' => '桌面',
        'documents' => '文档',
        _ => r.label,
      };

  static IconData _quickFolderIcon(RemoteWorkspaceRoot r) => switch (r.kind) {
        'download' => Icons.download_rounded,
        'desktop' => Icons.desktop_windows_rounded,
        'documents' => Icons.description_outlined,
        _ => Icons.folder_rounded,
      };

  Widget _buildThisPcView(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final quickFolders = _roots
        .where((r) => r.kind != 'drive' && r.kind != 'removable')
        .toList();
    final drives = _roots
        .where((r) => r.kind == 'drive' || r.kind == 'removable')
        .toList();

    return ListView(
      padding: const EdgeInsets.only(top: 4, bottom: 8),
      children: [
        if (quickFolders.isNotEmpty) ...[
          Padding(
            padding: const EdgeInsets.fromLTRB(4, 2, 4, 8),
            child: Text(
              '快捷位置',
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: cs.onSurfaceVariant,
              ),
            ),
          ),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final folder in quickFolders)
                ActionChip(
                  avatar: Icon(_quickFolderIcon(folder), size: 16),
                  label: Text(
                    _quickFolderTitle(folder),
                    style: const TextStyle(fontSize: 12),
                  ),
                  onPressed: () {
                    final target = folder.id == 'download' ? '' : folder.path;
                    unawaited(_loadFolder(target));
                  },
                ),
            ],
          ),
          const SizedBox(height: 14),
        ],
        Padding(
          padding: const EdgeInsets.fromLTRB(4, 2, 4, 8),
          child: Text(
            '设备和驱动器 (${drives.length})',
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w600,
              color: cs.onSurfaceVariant,
            ),
          ),
        ),
        for (final drive in drives) _buildDriveCard(context, drive),
      ],
    );
  }

  Widget _buildDriveCard(BuildContext context, RemoteWorkspaceRoot drive) {
    final cs = Theme.of(context).colorScheme;
    final total = drive.totalBytes;
    final free = drive.freeBytes;
    final used = (total - free).clamp(0, total);
    final ratio = total > 0 ? (used / total).clamp(0.0, 1.0) : 0.0;
    final highUsage = ratio >= 0.90;
    final barColor = highUsage ? cs.error : const Color(0xFF0078D4);
    final isRemovable = drive.kind == 'removable';
    final driveTitle = drive.label.contains('(')
        ? drive.label
        : '本地磁盘 (${drive.label})';

    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      elevation: 0,
      color: cs.surfaceContainerHighest.withValues(alpha: 0.55),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.45)),
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: () => unawaited(_loadFolder(drive.path)),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          child: Row(
            children: [
              Container(
                width: 40,
                height: 40,
                decoration: BoxDecoration(
                  color: barColor.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Icon(
                  isRemovable ? Icons.usb_rounded : Icons.storage_rounded,
                  color: barColor,
                  size: 22,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      driveTitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 5),
                    if (total > 0) ...[
                      ClipRRect(
                        borderRadius: BorderRadius.circular(3),
                        child: LinearProgressIndicator(
                          value: ratio,
                          minHeight: 5,
                          color: barColor,
                          backgroundColor: cs.outlineVariant.withValues(alpha: 0.35),
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        '${_fmtSize(free)} 可用，共 ${_fmtSize(total)}',
                        style: TextStyle(
                          fontSize: 11,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ] else
                      Text(
                        drive.path,
                        style: TextStyle(
                          fontSize: 11,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                  ],
                ),
              ),
              Icon(
                Icons.chevron_right_rounded,
                size: 18,
                color: cs.onSurfaceVariant,
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final isRelay = _workspace.isRelay;
    final cs = Theme.of(context).colorScheme;
    final canGoUp = !_showingComputer &&
        !_loading &&
        (_currentPath.isNotEmpty || _hasThisPc);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (isRelay)
          Container(
            margin: const EdgeInsets.only(bottom: 6),
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            decoration: BoxDecoration(
              color: Colors.amber.withValues(alpha: 0.16),
              borderRadius: BorderRadius.circular(8),
            ),
            child: const Text(
              '当前经云中继传输，已自动限制为单文件并发以保证稳定性',
              style: TextStyle(fontSize: 11),
            ),
          ),
        Row(
          children: [
            if (_hasThisPc)
              IconButton(
                icon: Icon(
                  Icons.computer_rounded,
                  size: 18,
                  color: _showingComputer ? cs.primary : null,
                ),
                tooltip: '此电脑',
                onPressed: _showingComputer ? null : _openThisPc,
                visualDensity: VisualDensity.compact,
              ),
            IconButton(
              icon: const Icon(Icons.arrow_upward_rounded, size: 18),
              tooltip: '上一级',
              onPressed: canGoUp ? _goUp : null,
              visualDensity: VisualDensity.compact,
            ),
            Expanded(
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
                decoration: BoxDecoration(
                  color: cs.surfaceContainerHighest.withValues(alpha: 0.5),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Text(
                  _showingComputer
                      ? '此电脑'
                      : (_displayPath.isEmpty ? 'Download' : _displayPath),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 12),
                ),
              ),
            ),
            if (!_showingComputer)
              IconButton(
                icon: const Icon(Icons.create_new_folder_outlined, size: 18),
                tooltip: '新建文件夹',
                onPressed: _canUpload ? _promptNewFolder : null,
                visualDensity: VisualDensity.compact,
              ),
            IconButton(
              icon: const Icon(Icons.refresh_rounded, size: 18),
              tooltip: '刷新',
              onPressed: _loading
                  ? null
                  : () => _showingComputer
                      ? _bootstrap()
                      : _loadFolder(_currentPath),
              visualDensity: VisualDensity.compact,
            ),
            const SizedBox(width: 2),
            FilledButton.icon(
              onPressed: _canUpload ? _pickAndUpload : null,
              icon: const Icon(Icons.upload_file_rounded, size: 16),
              label: const Text('上传', style: TextStyle(fontSize: 12)),
              style: FilledButton.styleFrom(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                minimumSize: const Size(0, 32),
              ),
            ),
          ],
        ),
        if (_notice != null)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text(
              _notice!,
              style: TextStyle(fontSize: 11, color: cs.primary),
            ),
          ),
        if (_error != null)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text(
              _error!,
              style: TextStyle(color: cs.error, fontSize: 12),
            ),
          ),
        const SizedBox(height: 6),
        Expanded(
          child: _loading && _entries.isEmpty && !_showingComputer
              ? const Center(child: CircularProgressIndicator())
              : _showingComputer
                  ? _buildThisPcView(context)
                  : _entries.isEmpty
                      ? const Center(child: Text('目录为空'))
                      : ListView.builder(
                          itemCount:
                              _entries.length + (_nextOffset != null ? 1 : 0),
                          itemBuilder: (context, idx) {
                            if (idx >= _entries.length) {
                              return TextButton(
                                onPressed: _loading
                                    ? null
                                    : () => _loadFolder(
                                          _currentPath,
                                          offset: _nextOffset!,
                                          append: true,
                                        ),
                                child: const Text('加载更多'),
                              );
                            }
                            final e = _entries[idx];
                            return ListTile(
                              dense: true,
                              contentPadding: const EdgeInsets.symmetric(
                                horizontal: 6,
                              ),
                              leading: Icon(
                                e.directory
                                    ? Icons.folder_rounded
                                    : Icons.insert_drive_file_outlined,
                                color: e.directory
                                    ? const Color(0xFFE8A838)
                                    : cs.onSurfaceVariant,
                              ),
                              title: Text(
                                e.name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                              subtitle: Text(
                                e.directory ? '文件夹' : _fmtSize(e.size),
                                style: const TextStyle(fontSize: 11),
                              ),
                              trailing: e.directory
                                  ? const Icon(
                                      Icons.chevron_right_rounded,
                                      size: 18,
                                    )
                                  : IconButton(
                                      icon: const Icon(
                                        Icons.download_rounded,
                                        size: 18,
                                      ),
                                      tooltip: '下载到手机 /Download/Osmium',
                                      onPressed: _canDownload
                                          ? () => _downloadEntry(e)
                                          : null,
                                    ),
                              onTap: e.directory
                                  ? () => _loadFolder(
                                        _joinRemote(_currentPath, e.name),
                                      )
                                  : () => _downloadEntry(e),
                            );
                          },
                        ),
        ),
        if (_jobs.isNotEmpty) ...[
          const Divider(height: 10),
          ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 150),
            child: ListView.builder(
              shrinkWrap: true,
              itemCount: _jobs.length,
              itemBuilder: (context, idx) {
                final j = _jobs[idx];
                final pct = j.totalBytes > 0
                    ? (j.transferredBytes / j.totalBytes).clamp(0.0, 1.0)
                    : (j.done ? 1.0 : 0.0);
                return Padding(
                  padding: const EdgeInsets.symmetric(vertical: 3),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Icon(
                            j.isUpload
                                ? Icons.upload_rounded
                                : Icons.download_rounded,
                            size: 14,
                            color: j.failed
                                ? cs.error
                                : j.done
                                    ? Colors.green
                                    : cs.primary,
                          ),
                          const SizedBox(width: 4),
                          Expanded(
                            child: Text(
                              j.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(fontSize: 12),
                            ),
                          ),
                          Text(
                            j.done
                                ? '已完成'
                                : j.failed
                                    ? '失败'
                                    : '${(pct * 100).round()}%',
                            style: TextStyle(
                              fontSize: 11,
                              color: j.failed ? cs.error : null,
                            ),
                          ),
                          if (!j.done && !j.failed)
                            IconButton(
                              icon: const Icon(Icons.close_rounded, size: 14),
                              padding: EdgeInsets.zero,
                              constraints: const BoxConstraints(),
                              onPressed: () =>
                                  setState(() => j.cancelled = true),
                            ),
                        ],
                      ),
                      if (j.failed && j.error != null)
                        Padding(
                          padding: const EdgeInsets.only(top: 2),
                          child: Text(
                            j.error!,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 10, color: cs.error),
                          ),
                        )
                      else ...[
                        const SizedBox(height: 2),
                        LinearProgressIndicator(value: pct, minHeight: 3),
                      ],
                    ],
                  ),
                );
              },
            ),
          ),
        ],
      ],
    );
  }
}

/// Standalone full-screen File Transfer page launched from Device Detail
/// without opening a remote desktop video stream.
class DeviceFileTransferPage extends ConsumerStatefulWidget {
  const DeviceFileTransferPage({
    super.key,
    required this.deviceId,
    required this.deviceName,
    this.sameAccount = true,
    this.accessCode,
    this.initialSharedUris = const [],
  });

  final String deviceId;
  final String deviceName;
  final bool sameAccount;
  final String? accessCode;
  final List<String> initialSharedUris;

  @override
  ConsumerState<DeviceFileTransferPage> createState() =>
      _DeviceFileTransferPageState();
}

class _DeviceFileTransferPageState
    extends ConsumerState<DeviceFileTransferPage> {
  MobileAuxSessionLease? _lease;
  bool _connecting = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    unawaited(_acquire());
  }

  Future<void> _acquire() async {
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
      return;
    }
    if (!res.ok || res.lease == null) {
      setState(() {
        _connecting = false;
        _error = res.error == DeviceAuxSessionManager.peerUpgradeRequiredCode
            ? '对端 Osmium 版本过低，请将电脑端更新至最新版本以支持无画面文件传输。'
            : res.error;
      });
      return;
    }
    setState(() {
      _lease = res.lease;
      _connecting = false;
    });
  }

  @override
  void dispose() {
    _lease?.release();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text('文件传输 · ${widget.deviceName}'),
      ),
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: _connecting
              ? const Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      CircularProgressIndicator(),
                      SizedBox(height: 12),
                      Text('正在建立后台文件传输通道...'),
                    ],
                  ),
                )
              : _error != null
                  ? Center(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(_error!, textAlign: TextAlign.center),
                          const SizedBox(height: 12),
                          FilledButton(
                            onPressed: _acquire,
                            child: const Text('重试连接'),
                          ),
                        ],
                      ),
                    )
                  : FileTransferContent(
                      deviceName: widget.deviceName,
                      channel: _lease!.session.auxChannel,
                      initialSharedUris: widget.initialSharedUris,
                    ),
        ),
      ),
    );
  }
}

/// Second-level slide-over File Transfer panel inside the active remote desktop
/// right-hand sidebar ("操作" -> "文件传输"), sharing the active video session's Aux channel.
class SessionFileTransferPanel extends StatefulWidget {
  const SessionFileTransferPanel({
    super.key,
    required this.controller,
    required this.visible,
    required this.onClose,
    this.onBack,
  });

  final RemoteSessionController controller;
  final bool visible;
  final VoidCallback onClose;
  final VoidCallback? onBack;

  @override
  State<SessionFileTransferPanel> createState() =>
      _SessionFileTransferPanelState();
}

class _SessionFileTransferPanelState extends State<SessionFileTransferPanel>
    with SingleTickerProviderStateMixin {
  late final AnimationController _slide;

  @override
  void initState() {
    super.initState();
    _slide = AnimationController(
      vsync: this,
      duration: OsmiumMotion.pagePush,
      reverseDuration: OsmiumMotion.pagePop,
      value: widget.visible ? 1 : 0,
    );
  }

  @override
  void didUpdateWidget(covariant SessionFileTransferPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.visible == oldWidget.visible) return;
    if (widget.visible) {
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

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final pad = MediaQuery.paddingOf(context);
    final isLandscape = size.width > size.height;
    final panelWidth = math.min(size.width * 0.62, 420.0);
    final portraitHeight = math.min(size.height * 0.72, 560.0);
    final railExtent = (isLandscape
            ? SessionRail.landscapeWidth
            : SessionRail.portraitHeight) +
        (isLandscape ? pad.right : pad.bottom);

    return AnimatedBuilder(
      animation: _slide,
      builder: (context, child) {
        if (_slide.value <= 0.001 && !widget.visible) {
          return const SizedBox.shrink();
        }
        final t = Curves.easeOutCubic.transform(_slide.value);
        final aux = widget.controller.auxChannel;
        return Stack(
          children: [
            Positioned.fill(
              child: GestureDetector(
                onTap: widget.onClose,
                child: ColoredBox(
                  color: Colors.black.withValues(alpha: 0.35 * t),
                ),
              ),
            ),
            Positioned(
              right: isLandscape ? railExtent : 0,
              left: isLandscape ? null : 0,
              top: isLandscape ? 0 : null,
              bottom: isLandscape ? 0 : railExtent,
              width: isLandscape ? panelWidth : null,
              height: isLandscape ? null : portraitHeight,
              child: Transform.translate(
                offset: isLandscape
                    ? Offset(panelWidth * (1 - t), 0)
                    : Offset(0, portraitHeight * (1 - t)),
                child: Material(
                  color: Theme.of(context).colorScheme.surface.withValues(alpha: 0.96),
                  elevation: 12,
                  borderRadius: isLandscape
                      ? const BorderRadius.horizontal(left: Radius.circular(18))
                      : const BorderRadius.vertical(top: Radius.circular(18)),
                  child: SafeArea(
                    left: !isLandscape,
                    right: !isLandscape,
                    top: isLandscape,
                    bottom: false,
                    child: Padding(
                      padding: const EdgeInsets.all(12),
                      child: Column(
                        children: [
                          Row(
                            children: [
                              if (widget.onBack != null)
                                IconButton(
                                  icon: const Icon(Icons.arrow_back_rounded, size: 20),
                                  onPressed: widget.onBack,
                                ),
                              Expanded(
                                child: Text(
                                  '文件传输 · ${widget.controller.hostName}',
                                  style: const TextStyle(
                                    fontSize: 15,
                                    fontWeight: FontWeight.w600,
                                  ),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                              IconButton(
                                icon: const Icon(Icons.close_rounded, size: 20),
                                onPressed: widget.onClose,
                              ),
                            ],
                          ),
                          const Divider(height: 8),
                          Expanded(
                            child: aux == null
                                ? const Center(child: Text('会话通道尚未就绪'))
                                : FileTransferContent(
                                    deviceName: widget.controller.hostName,
                                    channel: aux,
                                  ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}
