import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter/services.dart';
import 'package:osmium_mobile/services/session/aux_channel.dart';
import 'package:path_provider/path_provider.dart';

class RemoteWorkspaceRoot {
  const RemoteWorkspaceRoot({
    required this.id,
    required this.label,
    required this.path,
    required this.kind,
    this.freeBytes = 0,
    this.totalBytes = 0,
  });

  final String id;
  final String label;
  final String path;
  final String kind;
  final int freeBytes;
  final int totalBytes;

  factory RemoteWorkspaceRoot.fromJson(Map<String, dynamic> j) =>
      RemoteWorkspaceRoot(
        id: (j['id'] ?? '').toString(),
        label: (j['label'] ?? '').toString(),
        path: (j['path'] ?? '').toString(),
        kind: (j['kind'] ?? 'drive').toString(),
        freeBytes: (j['freeBytes'] as num?)?.toInt() ?? 0,
        totalBytes: (j['totalBytes'] as num?)?.toInt() ?? 0,
      );
}

class RemoteWorkspaceEntry {
  const RemoteWorkspaceEntry({
    required this.name,
    required this.directory,
    required this.size,
    required this.modifiedMs,
  });

  final String name;
  final bool directory;
  final int size;
  final int modifiedMs;

  factory RemoteWorkspaceEntry.fromJson(Map<String, dynamic> j) =>
      RemoteWorkspaceEntry(
        name: (j['name'] ?? '').toString(),
        directory: j['directory'] == true,
        size: (j['size'] as num?)?.toInt() ?? 0,
        modifiedMs: (j['modified'] as num?)?.toInt() ?? 0,
      );
}

class RemoteWorkspaceFolder {
  const RemoteWorkspaceFolder({
    required this.path,
    required this.entries,
    required this.nextOffset,
    required this.canUpload,
    required this.canDownload,
    required this.fullDiskBrowse,
  });

  final String path;
  final List<RemoteWorkspaceEntry> entries;
  final int? nextOffset;
  final bool canUpload;
  final bool canDownload;
  final bool fullDiskBrowse;
}

class MobileStorageBridge {
  static const MethodChannel _channel = MethodChannel('com.osmium.mobile/storage');
  static const EventChannel _sharedEvents =
      EventChannel('com.osmium.mobile/shared_files');

  static Stream<List<String>> get sharedFilesStream => _sharedEvents
      .receiveBroadcastStream()
      .map((event) => (event as List<dynamic>).map((e) => e.toString()).toList());

  static Future<List<String>> consumePendingSharedUris() async {
    try {
      final list = await _channel.invokeListMethod<String>('consumePendingSharedUris');
      return list ?? const [];
    } catch (_) {
      return const [];
    }
  }

  static Future<({int handleId, String name, int size, int mtimeMs})?> openContentUri(
    String uri,
  ) async {
    final map = await _channel.invokeMapMethod<String, dynamic>(
      'openContentUri',
      <String, dynamic>{'uri': uri},
    );
    if (map == null) return null;
    return (
      handleId: (map['handleId'] as num).toInt(),
      name: (map['name'] ?? 'file.bin').toString(),
      size: (map['size'] as num?)?.toInt() ?? 0,
      mtimeMs: (map['mtimeMs'] as num?)?.toInt() ?? 0,
    );
  }

  static Future<Uint8List> readContentChunk(int handleId, int offset, int length) async {
    final bytes = await _channel.invokeMethod<Uint8List>(
      'readContentChunk',
      <String, dynamic>{'handleId': handleId, 'offset': offset, 'length': length},
    );
    return bytes ?? Uint8List(0);
  }

  static Future<void> closeContentHandle(int handleId) async {
    try {
      await _channel.invokeMethod<void>(
        'closeContentHandle',
        <String, dynamic>{'handleId': handleId},
      );
    } catch (_) {}
  }

  /// Copies a completed downloaded file into public `/sdcard/Download/Osmium/`
  /// via Android MediaStore Downloads API and returns the final display path/URI.
  static Future<String?> saveToPublicDownloads({
    required String sourceFilePath,
    required String fileName,
  }) async {
    try {
      return await _channel.invokeMethod<String>(
        'saveToPublicDownloads',
        <String, dynamic>{
          'sourceFilePath': sourceFilePath,
          'fileName': fileName,
        },
      );
    } catch (_) {
      return null;
    }
  }
}

class _ResumableFileSink implements WorkspaceIncomingSink {
  _ResumableFileSink({
    required this.partFile,
    required this.finalFile,
    required this.resumeOffset,
    required this.onProgress,
    required this.onCompleted,
  });

  final File partFile;
  final File finalFile;
  final int resumeOffset;
  final void Function(int totalBytes) onProgress;
  final Completer<String?> onCompleted;

  RandomAccessFile? _raf;
  int _written = 0;
  bool _closed = false;

  void openSync() {
    partFile.parent.createSync(recursive: true);
    _raf = partFile.openSync(mode: FileMode.writeOnlyAppend);
    if (resumeOffset > 0) {
      _raf!.truncateSync(resumeOffset);
      _raf!.setPositionSync(resumeOffset);
    } else {
      _raf!.truncateSync(0);
      _raf!.setPositionSync(0);
    }
  }

  @override
  void writeChunk(Uint8List bytes) {
    if (_closed || _raf == null) {
      throw const FileSystemException('Sink closed');
    }
    _raf!.writeFromSync(bytes);
    _written += bytes.length;
    onProgress(resumeOffset + _written);
  }

  @override
  Future<void> commit() async {
    if (_closed) return;
    _closed = true;
    await _raf?.flush();
    await _raf?.close();
    _raf = null;
    if (await finalFile.exists()) {
      await finalFile.delete();
    }
    await partFile.rename(finalFile.path);
    if (!onCompleted.isCompleted) {
      onCompleted.complete(finalFile.path);
    }
  }

  @override
  Future<void> abort({required bool keepPart}) async {
    if (_closed) return;
    _closed = true;
    await _raf?.close();
    _raf = null;
    if (!keepPart && await partFile.exists()) {
      try {
        await partFile.delete();
      } catch (_) {}
    }
    if (!onCompleted.isCompleted) {
      onCompleted.complete(null);
    }
  }
}

class _DownloadGrant {
  _DownloadGrant({
    required this.partFile,
    required this.finalFile,
    required this.wireTotalBytes,
    required this.resumeOffset,
    required this.onProgress,
  });

  final File partFile;
  final File finalFile;
  final int wireTotalBytes;
  final int resumeOffset;
  final void Function(int totalBytes) onProgress;
  final Completer<String?> completed = Completer<String?>();
  bool opened = false;
}

/// Dart FileWorkspace v2 client for Android.
/// Supports roots, byte-budgeted paging, mkdir, resumable upload/download,
/// 64KB chunked content:// streaming, and MediaStore Downloads export.
/// Strictly NO remote delete/rename/move operations.
class FileWorkspaceClient {
  FileWorkspaceClient(this.channel) {
    _ctrlSub = channel.workspaceControlStream.listen(_handleControl);
    channel.openWorkspaceSink = _openIncomingSink;
  }

  static const String partPrefix = '.osmium-incoming-';
  static const String partSuffix = '.part';

  final AuxTransferChannel channel;
  StreamSubscription<Uint8List>? _ctrlSub;
  final Map<int, Completer<Map<String, dynamic>>> _pending = {};
  final Map<int, _DownloadGrant> _grants = {};
  int _nextReqId = 1;
  bool _disposed = false;

  bool get isRelay => channel.transportRoute == 4;
  int get effectiveMaxParallel => isRelay ? 1 : 4;

  static String computePartFilePath(String destPath, int size, int mtimeMs) {
    final f = File(destPath);
    final basis = '${destPath.toLowerCase()}|$size|$mtimeMs';
    final digest = crypto.sha256.convert(utf8.encode(basis)).toString();
    final fp = digest.substring(0, 16);
    return '${f.parent.path}${Platform.pathSeparator}$partPrefix$fp$partSuffix';
  }

  Future<
      ({
        List<RemoteWorkspaceRoot> roots,
        bool canUpload,
        bool canDownload,
        bool fullDiskBrowse,
      })> listRootsWithMeta() async {
    final reply = await _request(<String, dynamic>{'op': 'roots'});
    final raw = (reply['roots'] as List<dynamic>? ?? const []);
    final roots = raw
        .whereType<Map<String, dynamic>>()
        .map(RemoteWorkspaceRoot.fromJson)
        .toList();
    return (
      roots: roots,
      canUpload: reply['canUpload'] != false,
      canDownload: reply['canDownload'] != false,
      fullDiskBrowse: reply['fullDiskBrowse'] == true,
    );
  }

  Future<List<RemoteWorkspaceRoot>> listRoots() async =>
      (await listRootsWithMeta()).roots;

  Future<RemoteWorkspaceFolder> listRemote(String path, {int offset = 0}) async {
    final reply = await _request(<String, dynamic>{
      'op': 'list',
      'path': path,
      'offset': offset,
    });
    final entries = (reply['entries'] as List<dynamic>? ?? const [])
        .whereType<Map<String, dynamic>>()
        .map(RemoteWorkspaceEntry.fromJson)
        .toList();
    return RemoteWorkspaceFolder(
      path: (reply['path'] ?? path).toString(),
      entries: entries,
      nextOffset: (reply['next'] as num?)?.toInt(),
      canUpload: reply['canUpload'] == true,
      canDownload: reply['canDownload'] == true,
      fullDiskBrowse: reply['fullDiskBrowse'] == true,
    );
  }

  Future<void> createRemoteFolder(String path) async {
    await _request(<String, dynamic>{'op': 'mkdir', 'path': path});
  }

  static String sanitizeRemoteFileName(String rawName) {
    var name = rawName.replaceAll(RegExp(r'[\x00-\x1F<>:"/\\|?*]'), '_').trim();
    while (name.endsWith('.') || name.endsWith(' ')) {
      name = name.substring(0, name.length - 1);
    }
    if (name.isEmpty || name == '.' || name == '..') {
      return 'file.bin';
    }
    if (name.toLowerCase().startsWith(partPrefix)) {
      name = '_$name';
    }
    return name;
  }

  static String joinRemotePath(String folder, String name) {
    final safeName = sanitizeRemoteFileName(name);
    if (folder.isEmpty) return safeName;
    return folder.endsWith('/') ? '$folder$safeName' : '$folder/$safeName';
  }

  Future<String> uploadLocalFile({
    required File file,
    required String remoteTargetPath,
    String conflict = 'rename',
    void Function(int sentBytes, int totalBytes)? onProgress,
    bool Function()? isCancelled,
  }) async {
    final size = await file.length();
    final mtimeMs = (await file.lastModified()).millisecondsSinceEpoch;
    final raf = await file.open(mode: FileMode.read);
    try {
      return await _uploadWithReader(
        remoteTargetPath: remoteTargetPath,
        size: size,
        mtimeMs: mtimeMs,
        conflict: conflict,
        readChunk: (offset, length) async {
          await raf.setPosition(offset);
          return raf.read(length);
        },
        onProgress: onProgress,
        isCancelled: isCancelled,
      );
    } finally {
      await raf.close();
    }
  }

  Future<String> uploadBytes({
    required Uint8List bytes,
    required String remoteTargetPath,
    int? mtimeMs,
    String conflict = 'rename',
    void Function(int sentBytes, int totalBytes)? onProgress,
    bool Function()? isCancelled,
  }) {
    return _uploadWithReader(
      remoteTargetPath: remoteTargetPath,
      size: bytes.length,
      mtimeMs: mtimeMs ?? DateTime.now().millisecondsSinceEpoch,
      conflict: conflict,
      readChunk: (offset, length) async {
        final end = (offset + length).clamp(0, bytes.length);
        if (offset >= end) return Uint8List(0);
        return Uint8List.sublistView(bytes, offset, end);
      },
      onProgress: onProgress,
      isCancelled: isCancelled,
    );
  }

  Future<String> uploadContentUri({
    required String contentUri,
    required String remoteFolder,
    String? fileNameOverride,
    String conflict = 'rename',
    void Function(int sentBytes, int totalBytes)? onProgress,
    bool Function()? isCancelled,
  }) async {
    final opened = await MobileStorageBridge.openContentUri(contentUri);
    if (opened == null) {
      throw StateError('Unable to open content URI');
    }
    final chosenName = (fileNameOverride != null && fileNameOverride.trim().isNotEmpty)
        ? fileNameOverride.trim()
        : opened.name;
    final remoteTarget = joinRemotePath(remoteFolder, chosenName);
    try {
      return await _uploadWithReader(
        remoteTargetPath: remoteTarget,
        size: opened.size,
        mtimeMs: opened.mtimeMs,
        conflict: conflict,
        readChunk: (offset, length) =>
            MobileStorageBridge.readContentChunk(opened.handleId, offset, length),
        onProgress: onProgress,
        isCancelled: isCancelled,
      );
    } finally {
      await MobileStorageBridge.closeContentHandle(opened.handleId);
    }
  }

  Future<String> _uploadWithReader({
    required String remoteTargetPath,
    required int size,
    required int mtimeMs,
    required String conflict,
    required AsyncChunkReader readChunk,
    void Function(int sentBytes, int totalBytes)? onProgress,
    bool Function()? isCancelled,
  }) async {
    final id = _nextReqId++;
    final reply = await _requestWithId(id, <String, dynamic>{
      'op': 'upload',
      'path': remoteTargetPath,
      'size': size,
      'mtimeMs': mtimeMs,
      'conflict': conflict,
    });
    final dest = (reply['path'] ?? remoteTargetPath).toString();
    if (reply['skipped'] == true) {
      onProgress?.call(size, size);
      return dest;
    }

    final resumedOffset = ((reply['resumedOffset'] as num?)?.toInt() ?? 0)
        .clamp(0, size);
    final remainingBytes = size - resumedOffset;
    if (resumedOffset > 0) {
      onProgress?.call(resumedOffset, size);
    }

    // Read in 64 KB buffered blocks serialized via an async queue so Dart's
    // RandomAccessFile / JNI content handle never receives overlapping reads.
    var cacheStart = -1;
    Uint8List cacheBuf = Uint8List(0);
    Future<void> readLock = Future<void>.value();
    Future<Uint8List> bufferedRead(int wireOffset, int length) {
      final completer = Completer<Uint8List>();
      readLock = readLock.then((_) async {
        try {
          final absOffset = resumedOffset + wireOffset;
          if (cacheStart >= 0 &&
              absOffset >= cacheStart &&
              absOffset + length <= cacheStart + cacheBuf.length) {
            final rel = absOffset - cacheStart;
            completer.complete(
              Uint8List.fromList(Uint8List.sublistView(cacheBuf, rel, rel + length)),
            );
            return;
          }
          final fetchLen = (size - absOffset).clamp(0, 65536);
          if (fetchLen <= 0) {
            completer.complete(Uint8List(0));
            return;
          }
          cacheBuf = await readChunk(absOffset, fetchLen);
          cacheStart = absOffset;
          final take = length.clamp(0, cacheBuf.length);
          completer.complete(
            Uint8List.fromList(Uint8List.sublistView(cacheBuf, 0, take)),
          );
        } catch (e, st) {
          completer.completeError(e, st);
        }
      });
      return completer.future;
    }

    final ok = await channel.sendWorkspaceFileStream(
      workspaceGrant: id,
      totalBytes: remainingBytes,
      readChunk: bufferedRead,
      onProgress: (sent) => onProgress?.call(resumedOffset + sent, size),
      keepSending: isCancelled == null ? null : () => !isCancelled(),
    );
    if (!ok) {
      final explicitCancel = isCancelled?.call() == true;
      _sendCancel(id, keepPart: !explicitCancel);
      throw StateError(explicitCancel ? 'Transfer cancelled' : 'Upload failed');
    }
    onProgress?.call(size, size);
    return dest;
  }

  Future<String> downloadFile({
    required String remotePath,
    required String fileName,
    required int size,
    int mtimeMs = 0,
    String conflict = 'rename',
    void Function(int receivedBytes, int totalBytes)? onProgress,
    bool Function()? isCancelled,
  }) async {
    final appDir = await getApplicationDocumentsDirectory();
    final stagingDir = Directory('${appDir.path}/OsmiumDownloads');
    if (!await stagingDir.exists()) {
      await stagingDir.create(recursive: true);
    }
    final finalFile = File('${stagingDir.path}/$fileName');
    final partPath = computePartFilePath(finalFile.path, size, mtimeMs);
    final partFile = File(partPath);

    var resumeOffset = 0;
    if (await partFile.exists()) {
      final existingLen = await partFile.length();
      if (existingLen > 0 && existingLen <= size) {
        resumeOffset = existingLen;
      } else if (existingLen > size) {
        await partFile.delete();
      }
    }

    final id = _nextReqId++;
    final wireTotalBytes = size - resumeOffset;
    final grant = _DownloadGrant(
      partFile: partFile,
      finalFile: finalFile,
      wireTotalBytes: wireTotalBytes,
      resumeOffset: resumeOffset,
      onProgress: (total) => onProgress?.call(total, size),
    );
    _grants[id] = grant;
    if (resumeOffset > 0) {
      onProgress?.call(resumeOffset, size);
    }

    try {
      await _requestWithId(id, <String, dynamic>{
        'op': 'download',
        'path': remotePath,
        'size': size,
        'byteOffset': resumeOffset,
        'mtimeMs': mtimeMs,
        'conflict': conflict,
      });

      final localPath = await grant.completed.future
          .timeout(const Duration(minutes: 30));
      if (localPath == null) {
        throw StateError('Download interrupted');
      }
      onProgress?.call(size, size);

      if (Platform.isAndroid) {
        final exported = await MobileStorageBridge.saveToPublicDownloads(
          sourceFilePath: localPath,
          fileName: fileName,
        );
        if (exported != null && exported.isNotEmpty) {
          try {
            await File(localPath).delete();
          } catch (_) {}
          return exported;
        }
      }
      return localPath;
    } catch (_) {
      final explicitCancel = isCancelled?.call() == true;
      _sendCancel(id, keepPart: !explicitCancel);
      rethrow;
    } finally {
      _grants.remove(id);
    }
  }

  WorkspaceIncomingSink? _openIncomingSink(int grantId, int wireTotalBytes) {
    final grant = _grants[grantId];
    if (grant == null || grant.opened || grant.wireTotalBytes != wireTotalBytes) {
      return null;
    }
    grant.opened = true;
    final sink = _ResumableFileSink(
      partFile: grant.partFile,
      finalFile: grant.finalFile,
      resumeOffset: grant.resumeOffset,
      onProgress: grant.onProgress,
      onCompleted: grant.completed,
    );
    sink.openSync();
    return sink;
  }

  Future<Map<String, dynamic>> _request(Map<String, dynamic> body) =>
      _requestWithId(_nextReqId++, body);

  Future<Map<String, dynamic>> _requestWithId(
    int id,
    Map<String, dynamic> body,
  ) async {
    if (_disposed) throw StateError('Workspace client disposed');
    final completer = Completer<Map<String, dynamic>>();
    _pending[id] = completer;
    final payload = <String, dynamic>{'id': id, ...body};
    final ok = channel.sendWorkspaceControl(
      Uint8List.fromList(utf8.encode(jsonEncode(payload))),
    );
    if (!ok) {
      _pending.remove(id);
      throw StateError('Failed to send workspace control packet');
    }
    try {
      final reply = await completer.future.timeout(const Duration(seconds: 15));
      final err = reply['error'];
      if (err != null && err.toString().isNotEmpty) {
        throw StateError(err.toString());
      }
      return reply;
    } finally {
      _pending.remove(id);
    }
  }

  void _sendCancel(int id, {required bool keepPart}) {
    if (_disposed) return;
    final bytes = Uint8List.fromList(
      utf8.encode(jsonEncode({'id': id, 'op': 'cancel', 'keepPart': keepPart})),
    );
    channel.sendWorkspaceControl(bytes);
  }

  void _handleControl(Uint8List bytes) {
    if (_disposed) return;
    try {
      final map = jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
      final id = (map['id'] as num?)?.toInt() ?? 0;
      if (map['op'] == 'reply' && _pending.containsKey(id)) {
        _pending[id]!.complete(map);
      }
    } catch (_) {}
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    channel.openWorkspaceSink = null;
    unawaited(_ctrlSub?.cancel());
    for (final c in _pending.values) {
      if (!c.isCompleted) c.completeError(StateError('Closed'));
    }
    _pending.clear();
    for (final g in _grants.values) {
      if (!g.completed.isCompleted) g.completed.complete(null);
    }
    _grants.clear();
  }
}
