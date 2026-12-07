import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:osmium_mobile/core/i18n/osmium_l10n.dart';
import 'package:path_provider/path_provider.dart';

enum AuxTransferType {
  clipboardText(1),
  clipboardImage(2),
  fileBatch(3),
  desktopWallpaper(4),
  portMapping(6),
  fileWorkspaceControl(7),
  fileWorkspaceData(8);

  const AuxTransferType(this.wireValue);
  final int wireValue;

  static AuxTransferType? fromWire(int v) => switch (v) {
    1 => AuxTransferType.clipboardText,
    2 => AuxTransferType.clipboardImage,
    3 => AuxTransferType.fileBatch,
    4 => AuxTransferType.desktopWallpaper,
    6 => AuxTransferType.portMapping,
    7 => AuxTransferType.fileWorkspaceControl,
    8 => AuxTransferType.fileWorkspaceData,
    _ => null,
  };
}

class AuxTransferProgressEvent {
  const AuxTransferProgressEvent({
    required this.isOutgoing,
    required this.type,
    required this.summaryName,
    required this.transferredBytes,
    required this.totalBytes,
    required this.completed,
    this.failed = false,
    this.message = '',
  });

  final bool isOutgoing;
  final AuxTransferType type;
  final String summaryName;
  final int transferredBytes;
  final int totalBytes;
  final bool completed;
  final bool failed;
  final String message;

  double get progress =>
      totalBytes <= 0 ? 0.0 : (transferredBytes / totalBytes).clamp(0.0, 1.0);
}

/// Streaming sink for incoming FileWorkspaceData transfers so large files
/// never buffer in RAM (keeps memory <= 2 MB regardless of file size).
abstract class WorkspaceIncomingSink {
  void writeChunk(Uint8List bytes);
  Future<void> commit();
  Future<void> abort({required bool keepPart});
}

/// Streaming chunk reader for outgoing transfers.
typedef AsyncChunkReader = Future<Uint8List> Function(int offset, int length);

class _OutgoingTransfer {
  _OutgoingTransfer({
    required this.id,
    required this.type,
    this.payload,
    this.streamReader,
    required this.totalBytes,
    required this.itemCount,
    required this.summaryName,
    required this.totalChunks,
    this.workspaceGrant = 0,
    this.onProgress,
    this.completer,
    this.keepSending,
  }) : createdMs = DateTime.now().millisecondsSinceEpoch,
       lastActivityMs = DateTime.now().millisecondsSinceEpoch;

  final int id;
  final AuxTransferType type;
  final Uint8List? payload;
  final AsyncChunkReader? streamReader;
  final int totalBytes;
  final int itemCount;
  final String summaryName;
  final int totalChunks;
  final int workspaceGrant;
  final void Function(int sentBytes)? onProgress;
  final Completer<bool>? completer;
  final bool Function()? keepSending;

  bool startAccepted = false;
  int baseSeq = 0;
  int nextSendSeq = 0;
  int createdMs;
  int lastStartSendMs = 0;
  int lastActivityMs;
  final Map<int, int> inFlightLastSentMs = {};
  final Map<int, Uint8List> windowCache = {};
  bool prefetchRunning = false;
  final Set<int> acked = {};

  void complete(bool ok) {
    windowCache.clear();
    if (completer != null && !completer!.isCompleted) {
      completer!.complete(ok);
    }
  }
}

class _IncomingTransfer {
  _IncomingTransfer({
    required this.id,
    required this.type,
    required this.totalBytes,
    required this.totalChunks,
    required this.itemCount,
    required this.summaryName,
    this.workspaceSink,
  }) : lastActivityMs = DateTime.now().millisecondsSinceEpoch;

  final int id;
  final AuxTransferType type;
  final int totalBytes;
  final int totalChunks;
  final int itemCount;
  final String summaryName;
  final WorkspaceIncomingSink? workspaceSink;

  int baseSeq = 0;
  int receivedBytes = 0;
  int lastActivityMs;
  int lastAckSentMs = 0;
  bool ackDirty = false;
  int chunksSinceAck = 0;
  final Map<int, Uint8List> outOfOrder = {};
  final BytesBuilder assembled = BytesBuilder(copy: false);
}

class AuxTransferChannel {
  AuxTransferChannel({
    required bool Function(Uint8List data) sendRaw,
    bool Function(Uint8List data)? sendUdpTunnel,
    int Function()? getTransportRoute,
    bool reliableUnderlyingTransport = false,
  }) : _startRetransmitMs = reliableUnderlyingTransport ? 600 : 200,
       _chunkRetransmitMs = reliableUnderlyingTransport ? 600 : 140,
       _maxBurst = reliableUnderlyingTransport ? 20 : 10,
       // ignore: prefer_initializing_formals
       _sendRaw = sendRaw,
       // ignore: prefer_initializing_formals
       _sendUdpTunnel = sendUdpTunnel,
       // ignore: prefer_initializing_formals
       _getTransportRoute = getTransportRoute {
    _pumpTimer = Timer.periodic(
      const Duration(milliseconds: 20),
      (_) => _pump(),
    );
  }

  static const int _kindFeatureConfig = 1;
  static const int _kindFeatureConfigAck = 2;
  static const int _kindTransferStart = 10;
  static const int _kindTransferStartAck = 11;
  static const int _kindTransferChunk = 12;
  static const int _kindTransferAck = 13;
  static const int _kindTransferCancel = 14;

  static const int chunkSize = 1160;
  static const int _windowSize = 128;
  static const int maxPortPacketBytes = 16 * 1024 + 5;

  /// Matches C# `AuxTransferChannel.GetChunkCount`: 0 bytes => 0 chunks.
  static int chunkCountForBytes(int totalBytes) =>
      totalBytes <= 0 ? 0 : ((totalBytes - 1) ~/ chunkSize) + 1;

  static final List<int> _crc32Table = _buildCrc32Table();

  late final bool Function(Uint8List data) _sendRaw;
  final bool Function(Uint8List data)? _sendUdpTunnel;
  final int Function()? _getTransportRoute;
  final int _startRetransmitMs;
  final int _chunkRetransmitMs;
  final int _maxBurst;
  Timer? _pumpTimer;
  int _nextId = 1;
  int _configSeq = 0;
  int _ackedConfigSeq = 0;
  Uint8List? _pendingConfigPacket;
  int _lastConfigSendMs = 0;
  bool _disposed = false;

  final Map<int, _OutgoingTransfer> _outgoing = {};
  final Map<int, _IncomingTransfer> _incoming = {};

  final _clipboardTextCtrl = StreamController<String>.broadcast();
  final _filesReceivedCtrl = StreamController<List<String>>.broadcast();
  final _desktopWallpaperCtrl = StreamController<Uint8List>.broadcast();
  final _portPacketCtrl = StreamController<Uint8List>.broadcast();
  final _workspaceControlCtrl = StreamController<Uint8List>.broadcast();
  final _udpTunnelCtrl = StreamController<Uint8List>.broadcast();
  final _progressCtrl = StreamController<AuxTransferProgressEvent>.broadcast();

  WorkspaceIncomingSink? Function(int grantId, int wireTotalBytes)?
      openWorkspaceSink;

  Stream<String> get clipboardTextStream => _clipboardTextCtrl.stream;
  Stream<List<String>> get filesReceivedStream => _filesReceivedCtrl.stream;
  Stream<Uint8List> get desktopWallpaperStream => _desktopWallpaperCtrl.stream;
  Stream<Uint8List> get portPacketStream => _portPacketCtrl.stream;
  Stream<Uint8List> get workspaceControlStream => _workspaceControlCtrl.stream;
  Stream<Uint8List> get udpTunnelStream => _udpTunnelCtrl.stream;
  Stream<AuxTransferProgressEvent> get progressStream => _progressCtrl.stream;

  int get transportRoute => _getTransportRoute?.call() ?? 0;
  bool get _isRelayRoute => transportRoute == 4;
  int get _effectiveWindowSize => _isRelayRoute ? 24 : _windowSize;
  int get _effectiveMaxBurst => _isRelayRoute ? 6 : _maxBurst;
  int get _effectiveStartRetransmitMs => _isRelayRoute ? 1500 : _startRetransmitMs;
  int get _effectiveChunkRetransmitMs => _isRelayRoute ? 4000 : _chunkRetransmitMs;
  int get _effectiveIdleTimeoutMs => _isRelayRoute ? 35000 : 18000;

  bool sendUdpTunnelPacket(Uint8List data) {
    if (_disposed || data.isEmpty) return false;
    return _sendUdpTunnel?.call(data) ?? false;
  }

  void handleIncomingUdpTunnelPacket(Uint8List packet) {
    if (_disposed || packet.isEmpty) return;
    if (!_udpTunnelCtrl.isClosed) {
      _udpTunnelCtrl.add(packet);
    }
  }

  /// Sends one port mapping packet (5..16389 bytes).
  bool sendPortPacket(Uint8List packet) {
    if (_disposed || packet.length < 5 || packet.length > maxPortPacketBytes) {
      return false;
    }
    _startOutgoingMemory(AuxTransferType.portMapping, packet, 1, 'port');
    return true;
  }

  /// Sends one FileWorkspace v2 JSON control message (5..16389 bytes).
  bool sendWorkspaceControl(Uint8List packet) {
    if (_disposed || packet.length < 5 || packet.length > maxPortPacketBytes) {
      return false;
    }
    _startOutgoingMemory(AuxTransferType.fileWorkspaceControl, packet, 1, '');
    return true;
  }

  /// Streams a workspace file payload using bounded chunk reads (<= 64 KB window in RAM).
  Future<bool> sendWorkspaceFileStream({
    required int workspaceGrant,
    required int totalBytes,
    required AsyncChunkReader readChunk,
    void Function(int sentBytes)? onProgress,
    bool Function()? keepSending,
  }) {
    if (_disposed || workspaceGrant == 0 || totalBytes < 0) {
      return Future<bool>.value(false);
    }
    final completer = Completer<bool>();
    final id = _nextId;
    _nextId += 2;
    final totalChunks = chunkCountForBytes(totalBytes);
    final tr = _OutgoingTransfer(
      id: id,
      type: AuxTransferType.fileWorkspaceData,
      streamReader: readChunk,
      totalBytes: totalBytes,
      itemCount: 1,
      summaryName: '',
      totalChunks: totalChunks,
      workspaceGrant: workspaceGrant,
      onProgress: onProgress,
      completer: completer,
      keepSending: keepSending,
    );
    _outgoing[id] = tr;
    _sendTransferStart(tr);
    tr.lastStartSendMs = DateTime.now().millisecondsSinceEpoch;
    return completer.future;
  }

  void sendFeatureConfig({
    required bool sharedClipboard,
    required bool fileTransfer,
    int maxFileMb = 4096,
    int maxClipMb = 16,
  }) {
    if (_disposed) return;
    _configSeq++;
    final bd = ByteData(12);
    bd.setUint8(0, _kindFeatureConfig);
    bd.setUint32(1, _configSeq, Endian.little);
    bd.setUint8(5, sharedClipboard ? 1 : 0);
    bd.setUint8(6, fileTransfer ? 1 : 0);
    bd.setUint8(7, 2); // Bidirectional
    bd.setUint16(8, maxFileMb.clamp(1, 8192), Endian.little);
    bd.setUint16(10, maxClipMb.clamp(1, 64), Endian.little);
    final packet = bd.buffer.asUint8List();
    _pendingConfigPacket = packet;
    _lastConfigSendMs = DateTime.now().millisecondsSinceEpoch;
    _sendRaw(packet);
  }

  void sendClipboardText(String text) {
    if (_disposed || text.isEmpty) return;
    final bytes = Uint8List.fromList(utf8.encode(text));
    _startOutgoingMemory(AuxTransferType.clipboardText, bytes, 1, 'clipboard.txt');
  }

  /// Legacy single-file quick-send upgraded to streaming RandomAccessFile I/O (no OOM).
  Future<void> sendFile(File file) async {
    if (_disposed || !await file.exists()) return;
    final fileSize = await file.length();
    final name = file.uri.pathSegments.isNotEmpty
        ? file.uri.pathSegments.last
        : 'file.bin';
    final manifestJson = jsonEncode({
      'entries': [
        {'relativePath': name, 'size': fileSize, 'isDirectory': false},
      ],
    });
    final manifestBytes = Uint8List.fromList(utf8.encode(manifestJson));
    final header = Uint8List(4 + manifestBytes.length);
    ByteData.sublistView(header).setUint32(0, manifestBytes.length, Endian.little);
    header.setAll(4, manifestBytes);
    final totalBytes = header.length + fileSize;

    final raf = await file.open(mode: FileMode.read);
    final completer = Completer<bool>();
    final id = _nextId;
    _nextId += 2;
    final totalChunks = chunkCountForBytes(totalBytes);
    final tr = _OutgoingTransfer(
      id: id,
      type: AuxTransferType.fileBatch,
      streamReader: (offset, length) async {
        final out = Uint8List(length);
        var written = 0;
        if (offset < header.length) {
          final hdrTake = (header.length - offset).clamp(0, length);
          out.setRange(0, hdrTake, header, offset);
          written += hdrTake;
        }
        if (written < length) {
          final fileOff = (offset + written) - header.length;
          await raf.setPosition(fileOff);
          final need = length - written;
          final chunk = await raf.read(need);
          out.setRange(written, written + chunk.length, chunk);
          written += chunk.length;
        }
        return written == length ? out : Uint8List.sublistView(out, 0, written);
      },
      totalBytes: totalBytes,
      itemCount: 1,
      summaryName: name,
      totalChunks: totalChunks,
      completer: completer,
    );
    _outgoing[id] = tr;
    _sendTransferStart(tr);
    tr.lastStartSendMs = DateTime.now().millisecondsSinceEpoch;
    _progressCtrl.add(
      AuxTransferProgressEvent(
        isOutgoing: true,
        type: AuxTransferType.fileBatch,
        summaryName: name,
        transferredBytes: 0,
        totalBytes: totalBytes,
        completed: false,
      ),
    );
    try {
      await completer.future;
    } finally {
      await raf.close();
    }
  }

  void _startOutgoingMemory(
    AuxTransferType type,
    Uint8List payload,
    int itemCount,
    String summary,
  ) {
    final id = _nextId;
    _nextId += 2;
    final totalChunks = chunkCountForBytes(payload.length);
    final tr = _OutgoingTransfer(
      id: id,
      type: type,
      payload: payload,
      totalBytes: payload.length,
      itemCount: itemCount,
      summaryName: summary,
      totalChunks: totalChunks,
    );
    _outgoing[id] = tr;
    _sendTransferStart(tr);
    tr.lastStartSendMs = DateTime.now().millisecondsSinceEpoch;
  }

  void handleIncomingPacket(Uint8List data) {
    if (_disposed || data.isEmpty) return;
    final kind = data[0];
    switch (kind) {
      case _kindFeatureConfig:
        if (data.length >= 12) {
          final seq = ByteData.sublistView(data).getUint32(1, Endian.little);
          final ack = ByteData(6)
            ..setUint8(0, _kindFeatureConfigAck)
            ..setUint32(1, seq, Endian.little)
            ..setUint8(5, 1);
          _sendRaw(ack.buffer.asUint8List());
        }
        break;
      case _kindFeatureConfigAck:
        if (data.length >= 6) {
          final seq = ByteData.sublistView(data).getUint32(1, Endian.little);
          if (seq > _ackedConfigSeq) {
            _ackedConfigSeq = seq;
          }
          if (_ackedConfigSeq >= _configSeq) {
            _pendingConfigPacket = null;
          }
        }
        break;
      case _kindTransferStart:
        _handleTransferStart(data);
        break;
      case _kindTransferStartAck:
        _handleTransferStartAck(data);
        break;
      case _kindTransferChunk:
        _handleTransferChunk(data);
        break;
      case _kindTransferAck:
        _handleTransferAck(data);
        break;
      case _kindTransferCancel:
        if (data.length >= 6) {
          final id = ByteData.sublistView(data).getUint32(1, Endian.little);
          final out = _outgoing.remove(id);
          out?.complete(false);
          final inc = _incoming.remove(id);
          if (inc?.workspaceSink != null) {
            unawaited(inc!.workspaceSink!.abort(keepPart: true));
          }
        }
        break;
    }
  }

  void _handleTransferStart(Uint8List data) {
    if (data.length < 24) return;
    final bd = ByteData.sublistView(data);
    final id = bd.getUint32(1, Endian.little);
    final type = AuxTransferType.fromWire(data[5]);
    final totalBytes = bd.getInt64(6, Endian.little);
    final totalChunks = bd.getUint32(14, Endian.little);
    final itemCount = bd.getInt32(18, Endian.little);
    final summaryLen = bd.getUint16(22, Endian.little);
    if (type == null || 24 + summaryLen > data.length || totalBytes < 0) {
      _sendStartAck(id, false, 4);
      return;
    }

    final expectedChunks = chunkCountForBytes(totalBytes) & 0xFFFFFFFF;
    if (totalChunks != expectedChunks) {
      _sendStartAck(id, false, 4);
      return;
    }

    final requestOffset = 24 + summaryLen;
    var workspaceGrant = 0;
    if (type == AuxTransferType.fileWorkspaceData) {
      if (data.length != requestOffset + 4) {
        _sendStartAck(id, false, 4);
        return;
      }
      workspaceGrant = bd.getUint32(requestOffset, Endian.little);
    }

    if (type == AuxTransferType.desktopWallpaper &&
        (totalBytes <= 0 || totalBytes > 4 * 1024 * 1024)) {
      _sendStartAck(id, false, 2);
      return;
    }
    if ((type == AuxTransferType.portMapping ||
            type == AuxTransferType.fileWorkspaceControl) &&
        (totalBytes < 5 || totalBytes > maxPortPacketBytes)) {
      _sendStartAck(id, false, 2);
      return;
    }

    if (_incoming.containsKey(id)) {
      _sendStartAck(id, true, 0);
      return;
    }

    WorkspaceIncomingSink? sink;
    if (type == AuxTransferType.fileWorkspaceData) {
      sink = openWorkspaceSink?.call(workspaceGrant, totalBytes);
      if (sink == null) {
        _sendStartAck(id, false, 1);
        return;
      }
    }

    final summary = summaryLen > 0
        ? utf8.decode(data.sublist(24, 24 + summaryLen), allowMalformed: true)
        : '';
    final inc = _IncomingTransfer(
      id: id,
      type: type,
      totalBytes: totalBytes,
      totalChunks: totalChunks,
      itemCount: itemCount,
      summaryName: summary,
      workspaceSink: sink,
    );
    _incoming[id] = inc;
    _sendStartAck(id, true, 0);

    // 0-byte / already-resumed transfer parity with C# AuxTransferChannel.cs:1040.
    if (totalChunks == 0) {
      _sendTransferAck(id, 0, 0, 0, complete: true);
      _incoming.remove(id);
      unawaited(_finalizeIncoming(inc));
    }
  }

  void _handleTransferStartAck(Uint8List data) {
    if (data.length < 7) return;
    final bd = ByteData.sublistView(data);
    final id = bd.getUint32(1, Endian.little);
    final accepted = data[5] != 0;
    final tr = _outgoing[id];
    if (tr == null) return;
    tr.lastActivityMs = DateTime.now().millisecondsSinceEpoch;
    if (!accepted) {
      _outgoing.remove(id);
      tr.complete(false);
      if (tr.type == AuxTransferType.fileBatch) {
        _progressCtrl.add(
          AuxTransferProgressEvent(
            isOutgoing: true,
            type: tr.type,
            summaryName: tr.summaryName,
            transferredBytes: 0,
            totalBytes: tr.totalBytes,
            completed: false,
            failed: true,
            message: OsmiumI18n.current.theHostRefusedTheTransfer,
          ),
        );
      }
      return;
    }
    tr.startAccepted = true;
    if (tr.totalChunks == 0) {
      _outgoing.remove(id);
      tr.onProgress?.call(tr.totalBytes);
      tr.complete(true);
    }
  }

  void _handleTransferChunk(Uint8List data) {
    if (data.length < 14) return;
    final bd = ByteData.sublistView(data);
    final id = bd.getUint32(1, Endian.little);
    final chunkIndex = bd.getUint32(5, Endian.little);
    final expectedCrc = bd.getUint32(9, Endian.little);
    final payload = Uint8List.sublistView(data, 13);
    if (_crc32(payload) != expectedCrc) return;

    final inc = _incoming[id];
    if (inc == null) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    inc.lastActivityMs = now;

    if (chunkIndex >= inc.baseSeq && chunkIndex < inc.baseSeq + _windowSize) {
      inc.outOfOrder.putIfAbsent(chunkIndex, () => Uint8List.fromList(payload));
      while (inc.outOfOrder.containsKey(inc.baseSeq)) {
        final next = inc.outOfOrder.remove(inc.baseSeq)!;
        if (inc.workspaceSink != null) {
          try {
            inc.workspaceSink!.writeChunk(next);
          } catch (_) {
            _incoming.remove(id);
            unawaited(inc.workspaceSink!.abort(keepPart: true));
            return;
          }
        } else {
          inc.assembled.add(next);
        }
        inc.baseSeq++;
        inc.receivedBytes += next.length;
      }
    }

    inc.ackDirty = true;
    inc.chunksSinceAck++;

    if (inc.baseSeq >= inc.totalChunks) {
      _sendTransferAck(id, inc.totalChunks, 0, 0, complete: true);
      _incoming.remove(id);
      unawaited(_finalizeIncoming(inc));
    } else if (inc.chunksSinceAck >= 6 || now - inc.lastAckSentMs >= 25) {
      final sack = _buildSackMask(inc);
      _sendTransferAck(id, inc.baseSeq, sack.low, sack.high, complete: false);
      inc.ackDirty = false;
      inc.chunksSinceAck = 0;
      inc.lastAckSentMs = now;
    }
  }

  void _handleTransferAck(Uint8List data) {
    if (data.length < 18) return;
    final bd = ByteData.sublistView(data);
    final id = bd.getUint32(1, Endian.little);
    final baseSeq = bd.getUint32(5, Endian.little);
    final sackLow = bd.getUint32(9, Endian.little);
    final sackHigh = bd.getUint32(13, Endian.little);
    final complete = (data[17] & 0x01) != 0;

    final tr = _outgoing[id];
    if (tr == null) return;
    tr.lastActivityMs = DateTime.now().millisecondsSinceEpoch;
    tr.startAccepted = true;

    if (baseSeq > tr.baseSeq) {
      for (var seq = tr.baseSeq; seq < baseSeq; seq++) {
        tr.inFlightLastSentMs.remove(seq);
        tr.windowCache.remove(seq);
        tr.acked.remove(seq);
      }
      tr.baseSeq = baseSeq;
    }

    // SACK mask covers BaseSeq+1 .. BaseSeq+64 (matches C# BuildSackMaskLocked).
    for (var bit = 0; bit < 32; bit++) {
      if ((sackLow & (1 << bit)) != 0) tr.acked.add(baseSeq + 1 + bit);
      if ((sackHigh & (1 << bit)) != 0) tr.acked.add(baseSeq + 33 + bit);
    }

    if (complete || tr.baseSeq >= tr.totalChunks) {
      _outgoing.remove(id);
      tr.onProgress?.call(tr.totalBytes);
      tr.complete(true);
      if (tr.type == AuxTransferType.fileBatch) {
        _progressCtrl.add(
          AuxTransferProgressEvent(
            isOutgoing: true,
            type: tr.type,
            summaryName: tr.summaryName,
            transferredBytes: tr.totalBytes,
            totalBytes: tr.totalBytes,
            completed: true,
          ),
        );
      }
    } else {
      final transferred = (tr.baseSeq * chunkSize).clamp(0, tr.totalBytes);
      tr.onProgress?.call(transferred);
      if (tr.type == AuxTransferType.fileBatch) {
        _progressCtrl.add(
          AuxTransferProgressEvent(
            isOutgoing: true,
            type: tr.type,
            summaryName: tr.summaryName,
            transferredBytes: transferred,
            totalBytes: tr.totalBytes,
            completed: false,
          ),
        );
      }
    }
  }

  Future<void> _finalizeIncoming(_IncomingTransfer inc) async {
    if (inc.type == AuxTransferType.fileWorkspaceData) {
      try {
        await inc.workspaceSink?.commit();
      } catch (_) {
        await inc.workspaceSink?.abort(keepPart: true);
      }
      return;
    }

    final bytes = inc.assembled.takeBytes();
    if (inc.type == AuxTransferType.clipboardText) {
      final text = utf8.decode(bytes, allowMalformed: true);
      if (text.isNotEmpty) {
        _clipboardTextCtrl.add(text);
      }
    } else if (inc.type == AuxTransferType.desktopWallpaper) {
      if (bytes.isNotEmpty && bytes.length == inc.totalBytes) {
        _desktopWallpaperCtrl.add(bytes);
      }
    } else if (inc.type == AuxTransferType.portMapping) {
      if (bytes.length >= 5) {
        _portPacketCtrl.add(bytes);
      }
    } else if (inc.type == AuxTransferType.fileWorkspaceControl) {
      if (bytes.length >= 5) {
        _workspaceControlCtrl.add(bytes);
      }
    } else if (inc.type == AuxTransferType.fileBatch && bytes.length >= 4) {
      try {
        final manifestLen = ByteData.sublistView(bytes)
            .getUint32(0, Endian.little);
        if (4 + manifestLen <= bytes.length) {
          final manifest = jsonDecode(
            utf8.decode(bytes.sublist(4, 4 + manifestLen)),
          ) as Map<String, dynamic>;
          final entries = (manifest['entries'] as List<dynamic>? ?? const []);
          final dir = await getApplicationDocumentsDirectory();
          final outDir = Directory('${dir.path}/OsmiumReceived');
          if (!await outDir.exists()) await outDir.create(recursive: true);

          var offset = 4 + manifestLen;
          final savedPaths = <String>[];
          for (final item in entries.whereType<Map<String, dynamic>>()) {
            final rel = (item['relativePath'] ?? 'file.bin')
                .toString()
                .replaceAll('\\', '/');
            final safeName = rel.split('/').last;
            final size = (item['size'] as num?)?.toInt() ?? 0;
            final isDir = item['isDirectory'] == true;
            if (isDir || offset + size > bytes.length) continue;
            final outFile = File('${outDir.path}/$safeName');
            await outFile.writeAsBytes(bytes.sublist(offset, offset + size));
            savedPaths.add(outFile.path);
            offset += size;
          }
          if (savedPaths.isNotEmpty) {
            _filesReceivedCtrl.add(savedPaths);
            _progressCtrl.add(
              AuxTransferProgressEvent(
                isOutgoing: false,
                type: AuxTransferType.fileBatch,
                summaryName: inc.summaryName,
                transferredBytes: inc.totalBytes,
                totalBytes: inc.totalBytes,
                completed: true,
              ),
            );
          }
        }
      } catch (_) {}
    }
  }

  void _pump() {
    if (_disposed) return;
    final now = DateTime.now().millisecondsSinceEpoch;

    if (_pendingConfigPacket != null &&
        _ackedConfigSeq < _configSeq &&
        now - _lastConfigSendMs >= 400) {
      _lastConfigSendMs = now;
      _sendRaw(_pendingConfigPacket!);
    }

    final expiredOut = <int>[];
    for (final tr in _outgoing.values.toList()) {
      if (!_outgoing.containsKey(tr.id)) continue;
      if (tr.keepSending != null && !tr.keepSending!()) {
        expiredOut.add(tr.id);
        continue;
      }

      if (!tr.startAccepted) {
        if (now - tr.createdMs >= (_isRelayRoute ? 15000 : 8000)) {
          expiredOut.add(tr.id);
        } else if (now - tr.lastStartSendMs >= _effectiveStartRetransmitMs) {
          tr.lastStartSendMs = now;
          _sendTransferStart(tr);
        }
        continue;
      }

      if (now - tr.lastActivityMs >= _effectiveIdleTimeoutMs) {
        expiredOut.add(tr.id);
        continue;
      }

      var burst = 0;
      final winSize = _effectiveWindowSize;
      final maxBurst = _effectiveMaxBurst;
      final retransmitMs = _effectiveChunkRetransmitMs;
      final winEnd = (tr.baseSeq + winSize).clamp(0, tr.totalChunks);

      for (var seq = tr.baseSeq;
          seq < tr.nextSendSeq && burst < maxBurst && _outgoing.containsKey(tr.id);
          seq++) {
        if (tr.acked.contains(seq)) continue;
        final last = tr.inFlightLastSentMs[seq] ?? 0;
        if (now - last >= retransmitMs) {
          if (_trySendTransferChunk(tr, seq, now)) {
            burst++;
          }
        }
      }

      while (tr.nextSendSeq < winEnd &&
          burst < maxBurst &&
          _outgoing.containsKey(tr.id)) {
        final seq = tr.nextSendSeq;
        if (_trySendTransferChunk(tr, seq, now)) {
          tr.nextSendSeq++;
          burst++;
        } else {
          break;
        }
      }
    }
    for (final id in expiredOut) {
      final removed = _outgoing.remove(id);
      removed?.complete(false);
    }

    final expiredIn = <int>[];
    for (final inc in _incoming.values.toList()) {
      if (!_incoming.containsKey(inc.id)) continue;
      if (now - inc.lastActivityMs >= (_isRelayRoute ? 40000 : 20000)) {
        expiredIn.add(inc.id);
        continue;
      }
      if (inc.ackDirty && now - inc.lastAckSentMs >= 30) {
        final sack = _buildSackMask(inc);
        _sendTransferAck(
          inc.id,
          inc.baseSeq,
          sack.low,
          sack.high,
          complete: false,
        );
        inc.ackDirty = false;
        inc.chunksSinceAck = 0;
        inc.lastAckSentMs = now;
      }
    }
    for (final id in expiredIn) {
      final inc = _incoming.remove(id);
      if (inc?.workspaceSink != null) {
        unawaited(inc!.workspaceSink!.abort(keepPart: true));
      }
    }
  }

  void _sendTransferStart(_OutgoingTransfer tr) {
    final nameBytes = utf8.encode(tr.summaryName);
    final hasGrant = tr.workspaceGrant != 0;
    final buf = Uint8List(24 + nameBytes.length + (hasGrant ? 4 : 0));
    final bd = ByteData.sublistView(buf);
    bd.setUint8(0, _kindTransferStart);
    bd.setUint32(1, tr.id, Endian.little);
    bd.setUint8(5, tr.type.wireValue);
    bd.setInt64(6, tr.totalBytes, Endian.little);
    bd.setUint32(14, tr.totalChunks & 0xFFFFFFFF, Endian.little);
    bd.setInt32(18, tr.itemCount, Endian.little);
    bd.setUint16(22, nameBytes.length, Endian.little);
    if (nameBytes.isNotEmpty) {
      buf.setAll(24, nameBytes);
    }
    if (hasGrant) {
      bd.setUint32(24 + nameBytes.length, tr.workspaceGrant, Endian.little);
    }
    _sendRaw(buf);
  }

  void _sendStartAck(int id, bool accepted, int reason) {
    final bd = ByteData(7)
      ..setUint8(0, _kindTransferStartAck)
      ..setUint32(1, id, Endian.little)
      ..setUint8(5, accepted ? 1 : 0)
      ..setUint8(6, reason);
    _sendRaw(bd.buffer.asUint8List());
  }

  bool _trySendTransferChunk(_OutgoingTransfer tr, int seq, int now) {
    Uint8List? slice;
    if (tr.payload != null) {
      final start = seq * chunkSize;
      final end = (start + chunkSize).clamp(0, tr.totalBytes);
      slice = Uint8List.sublistView(tr.payload!, start, end);
    } else {
      slice = tr.windowCache[seq];
      if (slice == null) {
        _prefetchStreamChunk(tr, seq);
        return false;
      }
    }

    tr.inFlightLastSentMs[seq] = now;
    final crc = _crc32(slice);
    final buf = Uint8List(13 + slice.length);
    final bd = ByteData.sublistView(buf);
    bd.setUint8(0, _kindTransferChunk);
    bd.setUint32(1, tr.id, Endian.little);
    bd.setUint32(5, seq & 0xFFFFFFFF, Endian.little);
    bd.setUint32(9, crc, Endian.little);
    buf.setAll(13, slice);
    _sendRaw(buf);
    return true;
  }

  void _prefetchStreamChunk(_OutgoingTransfer tr, int startSeq) {
    final reader = tr.streamReader;
    if (reader == null || tr.prefetchRunning) return;
    tr.prefetchRunning = true;
    unawaited(() async {
      try {
        final winEnd = (tr.baseSeq + _effectiveWindowSize).clamp(0, tr.totalChunks);
        final batchEnd = (startSeq + 32).clamp(0, winEnd);
        var loadedAny = false;
        for (var seq = startSeq; seq < batchEnd; seq++) {
          if (_disposed || !_outgoing.containsKey(tr.id)) return;
          if (tr.acked.contains(seq) || tr.windowCache.containsKey(seq)) {
            continue;
          }
          final start = seq * chunkSize;
          final len = (tr.totalBytes - start).clamp(0, chunkSize);
          final bytes = await reader(start, len);
          if (_disposed || !_outgoing.containsKey(tr.id)) return;
          tr.windowCache[seq] = bytes;
          loadedAny = true;
        }
        if (loadedAny && !_disposed && _outgoing.containsKey(tr.id)) {
          scheduleMicrotask(_pump);
        }
      } catch (_) {
        final removed = _outgoing.remove(tr.id);
        removed?.complete(false);
      } finally {
        tr.prefetchRunning = false;
      }
    }());
  }

  ({int low, int high}) _buildSackMask(_IncomingTransfer inc) {
    var low = 0;
    var high = 0;
    for (final seq in inc.outOfOrder.keys) {
      final bit = seq - inc.baseSeq - 1;
      if (bit >= 0 && bit < 32) {
        low |= (1 << bit);
      } else if (bit >= 32 && bit < 64) {
        high |= (1 << (bit - 32));
      }
    }
    return (low: low, high: high);
  }

  void _sendTransferAck(
    int id,
    int baseSeq,
    int sackLow,
    int sackHigh, {
    required bool complete,
  }) {
    final bd = ByteData(18)
      ..setUint8(0, _kindTransferAck)
      ..setUint32(1, id, Endian.little)
      ..setUint32(5, baseSeq & 0xFFFFFFFF, Endian.little)
      ..setUint32(9, sackLow & 0xFFFFFFFF, Endian.little)
      ..setUint32(13, sackHigh & 0xFFFFFFFF, Endian.little)
      ..setUint8(17, complete ? 1 : 0);
    _sendRaw(bd.buffer.asUint8List());
  }

  static List<int> _buildCrc32Table() {
    final table = List<int>.filled(256, 0);
    for (var i = 0; i < 256; i++) {
      var c = i;
      for (var j = 0; j < 8; j++) {
        c = (c & 1) != 0 ? (0xEDB88320 ^ (c >>> 1)) : (c >>> 1);
      }
      table[i] = c & 0xFFFFFFFF;
    }
    return table;
  }

  static int _crc32(Uint8List data) {
    var c = 0xFFFFFFFF;
    for (var i = 0; i < data.length; i++) {
      c = _crc32Table[(c ^ data[i]) & 0xFF] ^ (c >>> 8);
    }
    return (c ^ 0xFFFFFFFF) & 0xFFFFFFFF;
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _pumpTimer?.cancel();
    for (final tr in _outgoing.values) {
      tr.complete(false);
    }
    _outgoing.clear();
    for (final inc in _incoming.values) {
      if (inc.workspaceSink != null) {
        unawaited(inc.workspaceSink!.abort(keepPart: true));
      }
    }
    _incoming.clear();
    unawaited(_clipboardTextCtrl.close());
    unawaited(_filesReceivedCtrl.close());
    unawaited(_desktopWallpaperCtrl.close());
    unawaited(_portPacketCtrl.close());
    unawaited(_workspaceControlCtrl.close());
    unawaited(_udpTunnelCtrl.close());
    unawaited(_progressCtrl.close());
  }
}
