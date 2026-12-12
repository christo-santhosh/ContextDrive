import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';

enum CarlaStreamStatus {
  idle,         // Server not started
  listening,    // Server running, waiting for Python sender to connect
  connected,    // Connected and receiving frames
  stale,        // Connected but no frame received past cameraStaleThreshold
  disconnected, // Socket closed or lost connection
}

class CarlaVideoFrame {
  final int protocolVersion;
  final String scenarioRunId;
  final int sequenceNumber;
  final double simulationTime;
  final int simulationFrame;
  final int width;
  final int height;
  final String format;
  final Uint8List imageBytes;
  final DateTime receivedAt;
  final int sourceGeneration;

  CarlaVideoFrame({
    required this.protocolVersion,
    required this.scenarioRunId,
    required this.sequenceNumber,
    required this.simulationTime,
    required this.simulationFrame,
    required this.width,
    required this.height,
    required this.format,
    required this.imageBytes,
    required this.receivedAt,
    this.sourceGeneration = 1,
  });

  int frameAgeMsAt([DateTime? now]) =>
      ((now ?? DateTime.now()).difference(receivedAt).inMilliseconds).clamp(0, 86400000);

  bool isStaleAt([DateTime? now]) =>
      (now ?? DateTime.now()).difference(receivedAt) >
      CarlaCameraStreamService.cameraStaleThreshold;

  bool get isStale => isStaleAt();
}

/// Incremental TCP receiver for CARLA virtual camera frames streamed over USB (ADB reverse).
///
/// Framing specification (`CDVF` v1):
/// [0..3]   Magic bytes: 'C', 'D', 'V', 'F' (0x43, 0x44, 0x56, 0x46)
/// [4..5]   Protocol Version: uint16 big-endian (1)
/// [6..9]   Meta Length: uint32 big-endian
/// [10..13] Image Length: uint32 big-endian
/// [14..14+MetaLength-1] UTF-8 JSON Metadata
/// [14+MetaLength..14+MetaLength+ImageLength-1] Binary Image Payload (JPEG)
class CarlaCameraStreamService extends ChangeNotifier {
  static const int defaultPort = 8088;
  static const Duration cameraStaleThreshold = Duration(milliseconds: 1000);
  static const List<int> magicBytes = [0x43, 0x44, 0x56, 0x46]; // "CDVF"
  static const int headerSize = 14;
  static const int maxMetaSize = 65536; // 64 KB
  static const int maxImageSize = 2097152; // 2 MB safe upper bound per JPEG frame
  static const int maxBufferCapacity = headerSize + maxMetaSize + maxImageSize + 65536;

  ServerSocket? _server;
  Socket? _activeClient;
  bool _isRunning = false;
  bool get isRunning => _isRunning;

  CarlaStreamStatus _status = CarlaStreamStatus.idle;
  CarlaStreamStatus get status => _status;

  String _statusMessage = 'Idle';
  String get statusMessage => _statusMessage;

  int _port = defaultPort;
  int get port => _port;

  CarlaVideoFrame? _latestFrame;
  CarlaVideoFrame? get latestFrame => _latestFrame;

  int _framesReceived = 0;
  int get framesReceived => _framesReceived;

  int _framesDropped = 0;
  int get framesDropped => _framesDropped;

  int _framesMalformed = 0;
  int get framesMalformed => _framesMalformed;

  int _framesSuperseded = 0;
  int get framesSuperseded => _framesSuperseded;

  double _currentFps = 0.0;
  double get currentFps => _currentFps;

  String? _currentRunId;
  String? get currentRunId => _currentRunId;

  int _sourceGeneration = 1;
  int get sourceGeneration => _sourceGeneration;

  int? _lastSequenceNumber;
  DateTime? _lastFrameReceivedAt;
  bool _latestFrameConsumed = true;
  final List<DateTime> _frameTimestamps = [];
  Timer? _watchdogTimer;

  // Incremental ring/compacting receive buffer (avoids copying on every chunk)
  Uint8List _rxBuf = Uint8List(65536);
  int _rxStart = 0;
  int _rxEnd = 0;

  void markLatestFrameConsumed() {
    _latestFrameConsumed = true;
  }

  Future<void> start({int port = defaultPort}) async {
    if (_isRunning) return;
    _port = port;
    try {
      _server = await ServerSocket.bind(InternetAddress.anyIPv4, port);
      _isRunning = true;
      _status = CarlaStreamStatus.listening;
      _statusMessage = 'Listening for CARLA camera on port $port';
      _framesReceived = 0;
      _framesDropped = 0;
      _framesMalformed = 0;
      _framesSuperseded = 0;
      _currentFps = 0.0;
      _latestFrame = null;
      _latestFrameConsumed = true;
      _currentRunId = null;
      _lastSequenceNumber = null;
      _lastFrameReceivedAt = null;
      _sourceGeneration++;
      _resetRxBuffer();
      _frameTimestamps.clear();

      _watchdogTimer?.cancel();
      _watchdogTimer = Timer.periodic(
        const Duration(milliseconds: 250),
        (_) => checkWatchdog(),
      );

      _server!.listen(_handleClientConnection, onError: (e) {
        debugPrint('CarlaCameraStreamService server error: $e');
      });

      notifyListeners();
    } catch (e) {
      _status = CarlaStreamStatus.idle;
      _statusMessage = 'Failed to bind port $port: $e';
      _isRunning = false;
      notifyListeners();
    }
  }

  Future<void> stop() async {
    _watchdogTimer?.cancel();
    _watchdogTimer = null;
    await _activeClient?.close();
    _activeClient = null;
    await _server?.close();
    _server = null;
    _isRunning = false;
    _status = CarlaStreamStatus.idle;
    _statusMessage = 'Idle';
    _latestFrame = null;
    _latestFrameConsumed = true;
    _resetRxBuffer();
    _frameTimestamps.clear();
    notifyListeners();
  }

  void resetSession() {
    _sourceGeneration++;
    _currentRunId = null;
    _lastSequenceNumber = null;
    _latestFrame = null;
    _latestFrameConsumed = true;
    _lastFrameReceivedAt = null;
    _resetRxBuffer();
    _frameTimestamps.clear();
    _currentFps = 0.0;
    notifyListeners();
  }

  void _resetRxBuffer() {
    _rxStart = 0;
    _rxEnd = 0;
  }

  void _handleClientConnection(Socket client) {
    _activeClient?.destroy();
    _activeClient = client;
    _sourceGeneration++;
    _currentRunId = null;
    _lastSequenceNumber = null;
    _resetRxBuffer();
    _status = CarlaStreamStatus.connected;
    _statusMessage = 'Connected to CARLA video streamer';
    notifyListeners();

    client.listen(
      (Uint8List chunk) {
        _handleIncomingData(chunk);
      },
      onError: (e) {
        debugPrint('Client socket error: $e');
        _handleClientDisconnect();
      },
      onDone: () {
        _handleClientDisconnect();
      },
    );
  }

  void _handleClientDisconnect() {
    _activeClient?.destroy();
    _activeClient = null;
    _resetRxBuffer();
    if (_isRunning) {
      _status = CarlaStreamStatus.listening;
      _statusMessage = 'Listening for CARLA camera on port $_port';
    } else {
      _status = CarlaStreamStatus.idle;
      _statusMessage = 'Idle';
    }
    notifyListeners();
  }

  void checkWatchdog({DateTime? currentTime}) {
    if (!_isRunning && _activeClient == null && _lastFrameReceivedAt == null) return;

    final now = currentTime ?? DateTime.now();
    final prevStatus = _status;

    if (_lastFrameReceivedAt != null) {
      final elapsedMs = now.difference(_lastFrameReceivedAt!).inMilliseconds;
      if (elapsedMs > cameraStaleThreshold.inMilliseconds) {
        _status = CarlaStreamStatus.stale;
        _statusMessage = 'Camera stream stale (>${cameraStaleThreshold.inSeconds}s)';
      } else {
        _status = CarlaStreamStatus.connected;
        _statusMessage = 'Streaming (${_currentFps.toStringAsFixed(1)} FPS)';
      }
    } else if (_activeClient == null) {
      if (_status != CarlaStreamStatus.listening && _isRunning) {
        _status = CarlaStreamStatus.listening;
        _statusMessage = 'Listening on port $_port';
      }
    } else {
      _status = CarlaStreamStatus.connected;
      _statusMessage = 'Connected (awaiting initial frame)';
    }

    if (prevStatus != _status) {
      notifyListeners();
    }
  }

  void _handleIncomingData(Uint8List chunk, {DateTime? currentTime}) {
    _appendChunk(chunk);
    _parseBuffer(currentTime: currentTime);
  }

  @visibleForTesting
  void parseBytes(Uint8List bytes, {DateTime? currentTime}) {
    _appendChunk(bytes);
    _parseBuffer(currentTime: currentTime);
  }

  void _appendChunk(Uint8List chunk) {
    if (chunk.isEmpty) return;
    final unread = _rxEnd - _rxStart;
    final needed = unread + chunk.length;

    if (needed > maxBufferCapacity) {
      // Defensive reset if stream becomes hopelessly backed up / corrupted.
      _framesDropped++;
      _resetRxBuffer();
      if (chunk.length > maxBufferCapacity) return;
    }

    if (_rxBuf.length - _rxEnd < chunk.length) {
      // Compact unread prefix to index 0 first before reallocating.
      if (_rxStart > 0 && unread > 0) {
        _rxBuf.setRange(0, unread, _rxBuf, _rxStart);
      }
      _rxStart = 0;
      _rxEnd = unread;

      if (_rxBuf.length - _rxEnd < chunk.length) {
        var newCap = _rxBuf.length * 2;
        while (newCap < _rxEnd + chunk.length) {
          newCap *= 2;
        }
        newCap = newCap.clamp(_rxEnd + chunk.length, maxBufferCapacity);
        final nextBuf = Uint8List(newCap);
        if (unread > 0) {
          nextBuf.setRange(0, unread, _rxBuf, 0);
        }
        _rxBuf = nextBuf;
      }
    }

    _rxBuf.setRange(_rxEnd, _rxEnd + chunk.length, chunk);
    _rxEnd += chunk.length;
  }

  void _parseBuffer({DateTime? currentTime}) {
    while (_rxEnd - _rxStart >= headerSize) {
      // Find magic bytes directly via read offset
      int magicIndex = -1;
      for (int i = _rxStart; i <= _rxEnd - 4; i++) {
        if (_rxBuf[i] == magicBytes[0] &&
            _rxBuf[i + 1] == magicBytes[1] &&
            _rxBuf[i + 2] == magicBytes[2] &&
            _rxBuf[i + 3] == magicBytes[3]) {
          magicIndex = i;
          break;
        }
      }

      if (magicIndex == -1) {
        // Keep trailing <= 3 bytes in case "CDVF" splits across chunks
        final unread = _rxEnd - _rxStart;
        final keep = unread > 3 ? 3 : unread;
        if (keep > 0) {
          _rxBuf.setRange(0, keep, _rxBuf, _rxEnd - keep);
        }
        _rxStart = 0;
        _rxEnd = keep;
        return;
      }

      if (magicIndex > _rxStart) {
        _rxStart = magicIndex;
      }

      if (_rxEnd - _rxStart < headerSize) {
        return;
      }

      final bd = ByteData.sublistView(_rxBuf, _rxStart, _rxStart + headerSize);
      final version = bd.getUint16(4, Endian.big);
      final metaLen = bd.getUint32(6, Endian.big);
      final imgLen = bd.getUint32(10, Endian.big);

      if (version != 1 || metaLen > maxMetaSize || imgLen > maxImageSize) {
        _framesDropped++;
        _framesMalformed++;
        _rxStart += 4; // Skip invalid magic prefix and resync
        continue;
      }

      final totalPacketSize = headerSize + metaLen + imgLen;
      if (_rxEnd - _rxStart < totalPacketSize) {
        // Wait for remaining payload bytes
        return;
      }

      final metaSlice = Uint8List.sublistView(
        _rxBuf,
        _rxStart + headerSize,
        _rxStart + headerSize + metaLen,
      );
      final imgCopy = Uint8List(imgLen);
      imgCopy.setRange(0, imgLen, _rxBuf, _rxStart + headerSize + metaLen);

      _rxStart += totalPacketSize;
      _processExtractedFrame(metaSlice, imgCopy, currentTime: currentTime);
    }

    if (_rxStart >= _rxEnd) {
      _resetRxBuffer();
    }
  }

  void _processExtractedFrame(
    Uint8List metaBytes,
    Uint8List imgBytes, {
    DateTime? currentTime,
  }) {
    final now = currentTime ?? DateTime.now();
    try {
      final metaStr = utf8.decode(metaBytes);
      final Map<String, dynamic> meta = jsonDecode(metaStr);

      final runId = meta['scenarioRunId'] as String? ?? 'unknown';
      final seq = (meta['sequenceNumber'] as num?)?.toInt() ?? 0;
      final simTime = (meta['simulationTime'] as num?)?.toDouble() ?? 0.0;
      final simFrame = (meta['simulationFrame'] as num?)?.toInt() ?? 0;
      final width = (meta['width'] as num?)?.toInt() ?? 640;
      final height = (meta['height'] as num?)?.toInt() ?? 480;
      final format = (meta['format'] as String?) ?? 'jpeg';
      final protoVer = (meta['protocolVersion'] as num?)?.toInt() ?? 1;

      if (_currentRunId == null || _currentRunId != runId) {
        _currentRunId = runId;
        _lastSequenceNumber = seq;
      } else if (_lastSequenceNumber != null && seq <= _lastSequenceNumber!) {
        _framesDropped++;
        return;
      } else {
        _lastSequenceNumber = seq;
      }

      _framesReceived++;
      if (!_latestFrameConsumed && _latestFrame != null) {
        _framesSuperseded++;
      }
      _latestFrameConsumed = false;

      _lastFrameReceivedAt = now;
      _frameTimestamps.add(now);
      while (_frameTimestamps.isNotEmpty &&
          now.difference(_frameTimestamps.first).inMilliseconds > 2000) {
        _frameTimestamps.removeAt(0);
      }
      if (_frameTimestamps.length > 1) {
        final elapsedSec = now.difference(_frameTimestamps.first).inMilliseconds / 1000.0;
        if (elapsedSec > 0.05) {
          _currentFps = (_frameTimestamps.length - 1) / elapsedSec;
        }
      }

      _latestFrame = CarlaVideoFrame(
        protocolVersion: protoVer,
        scenarioRunId: runId,
        sequenceNumber: seq,
        simulationTime: simTime,
        simulationFrame: simFrame,
        width: width,
        height: height,
        format: format,
        imageBytes: imgBytes,
        receivedAt: now,
        sourceGeneration: _sourceGeneration,
      );

      _status = CarlaStreamStatus.connected;
      _statusMessage = 'Streaming (${_currentFps.toStringAsFixed(1)} FPS)';
      notifyListeners();
    } catch (e) {
      _framesDropped++;
      _framesMalformed++;
      debugPrint('Error parsing extracted frame: $e');
    }
  }

  @override
  void dispose() {
    _watchdogTimer?.cancel();
    _watchdogTimer = null;
    _activeClient?.destroy();
    _activeClient = null;
    _server?.close();
    _server = null;
    super.dispose();
  }
}
