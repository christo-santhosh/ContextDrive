import 'dart:async';
import 'dart:isolate';
import 'dart:ui';

import 'package:flutter/foundation.dart';
import 'package:image/image.dart' as img;
import 'package:ultralytics_yolo/ultralytics_yolo.dart';

import '../managers/perception_coordinator.dart';
import '../models/road_hazard.dart';

class InferenceScheduleProfile {
  final String name;
  final int maxTrafficFps;
  final int roadStrideMin;
  final int roadStrideMax;
  final double maxRoadFps;
  final int trafficBudgetMs;

  const InferenceScheduleProfile({
    required this.name,
    required this.maxTrafficFps,
    required this.roadStrideMin,
    required this.roadStrideMax,
    required this.maxRoadFps,
    this.trafficBudgetMs = 75,
  });

  /// CARLA stabilization profile:
  /// Traffic capped to ~12 FPS, RoadGuard at ~1–2 FPS (every 6–10 traffic frames).
  static const InferenceScheduleProfile carlaDemo = InferenceScheduleProfile(
    name: 'carla_demo',
    maxTrafficFps: 12,
    roadStrideMin: 6,
    roadStrideMax: 10,
    maxRoadFps: 2.0,
    trafficBudgetMs: 75,
  );

  static const InferenceScheduleProfile physical = InferenceScheduleProfile(
    name: 'physical',
    maxTrafficFps: 15,
    roadStrideMin: 4,
    roadStrideMax: 8,
    maxRoadFps: 3.0,
    trafficBudgetMs: 75,
  );
}

/// Adaptive dual-model inference scheduler balancing primary traffic perception
/// (`yolo26n`) with road-surface hazard perception (`roadguard_yolov8n_int8`).
///
/// Traffic safety remains highest priority: when traffic latency rises above
/// budget or the road detector is busy, road scans are deferred cleanly without
/// queueing stale frames, while guarding against permanent road starvation.
class AdaptiveInferenceScheduler {
  AdaptiveInferenceScheduler({
    InferenceScheduleProfile profile = InferenceScheduleProfile.physical,
    int? roadStrideMin,
    int? roadStrideMax,
    int? trafficBudgetMs,
  })  : _profile = InferenceScheduleProfile(
          name: profile.name,
          maxTrafficFps: profile.maxTrafficFps,
          roadStrideMin: roadStrideMin ?? profile.roadStrideMin,
          roadStrideMax: roadStrideMax ?? profile.roadStrideMax,
          maxRoadFps: profile.maxRoadFps,
          trafficBudgetMs: trafficBudgetMs ?? profile.trafficBudgetMs,
        ) {
    _currentStride = _profile.roadStrideMin;
  }

  InferenceScheduleProfile _profile;
  InferenceScheduleProfile get profile => _profile;

  int get roadStrideMin => _profile.roadStrideMin;
  int get roadStrideMax => _profile.roadStrideMax;
  int get trafficBudgetMs => _profile.trafficBudgetMs;

  void applyProfile(InferenceScheduleProfile next) {
    if (_profile.name == next.name &&
        _profile.maxTrafficFps == next.maxTrafficFps &&
        _profile.roadStrideMin == next.roadStrideMin) {
      return;
    }
    _profile = next;
    _currentStride = _currentStride.clamp(next.roadStrideMin, next.roadStrideMax);
  }

  int _frameCounter = 0;
  int _framesSinceRoadScan = 0;
  int _currentStride = 4;
  int _lastTrafficLatencyMs = 0;
  int _lastRoadLatencyMs = 0;
  int _skippedRoadCount = 0;
  int _skippedTrafficCount = 0;
  String _lastSkipReason = 'initializing';
  DateTime? _lastTrafficAt;
  DateTime? _lastRoadAt;

  final RollingLatencyStats _trafficLatencyStats = RollingLatencyStats();
  final RollingLatencyStats _roadLatencyStats = RollingLatencyStats();
  final RollingLatencyStats _riskEvalLatencyStats = RollingLatencyStats();

  final List<DateTime> _trafficTimestamps = [];
  final List<DateTime> _roadTimestamps = [];
  String _trafficDelegate = 'CPU';
  String _roadDelegate = 'CPU';

  int get currentRoadStride => _currentStride;
  int get lastTrafficLatencyMs => _lastTrafficLatencyMs;
  int get lastRoadLatencyMs => _lastRoadLatencyMs;
  int? get trafficP50Ms => _trafficLatencyStats.p50Ms;
  int? get trafficP95Ms => _trafficLatencyStats.p95Ms;
  int? get roadP50Ms => _roadLatencyStats.p50Ms;
  int? get roadP95Ms => _roadLatencyStats.p95Ms;
  int? get riskEvalP50Ms => _riskEvalLatencyStats.p50Ms;
  int? get riskEvalP95Ms => _riskEvalLatencyStats.p95Ms;
  int? get lastRiskEvalLatencyMs => _riskEvalLatencyStats.latestMs;
  int get skippedRoadCount => _skippedRoadCount;
  int get skippedTrafficCount => _skippedTrafficCount;
  String get lastSkipReason => _lastSkipReason;
  String get trafficDelegate => _trafficDelegate;
  String get roadDelegate => _roadDelegate;

  double get trafficFps => _fpsFor(_trafficTimestamps);
  double get roadFps => _fpsFor(_roadTimestamps);

  bool shouldRunTrafficInference({
    required bool trafficBusy,
    DateTime? now,
  }) {
    if (trafficBusy) {
      _skippedTrafficCount++;
      return false;
    }
    final t = now ?? DateTime.now();
    if (_lastTrafficAt != null && _profile.maxTrafficFps > 0) {
      final minIntervalMs = (1000 / _profile.maxTrafficFps).round();
      if (t.difference(_lastTrafficAt!).inMilliseconds < minIntervalMs) {
        _skippedTrafficCount++;
        return false;
      }
    }
    return true;
  }

  void recordTrafficInference({
    required int durationMs,
    String? delegate,
    DateTime? now,
  }) {
    final t = now ?? DateTime.now();
    _lastTrafficAt = t;
    _lastTrafficLatencyMs = durationMs;
    _trafficLatencyStats.add(durationMs);
    if (delegate != null && delegate.isNotEmpty) {
      _trafficDelegate = delegate;
    }
    _pushTimestamp(_trafficTimestamps, t);

    if (durationMs > trafficBudgetMs * 1.4) {
      _currentStride = (_currentStride + 1).clamp(roadStrideMin, roadStrideMax);
    } else if (durationMs < trafficBudgetMs * 0.85 && _lastRoadLatencyMs < 85) {
      _currentStride = (_currentStride - 1).clamp(roadStrideMin, roadStrideMax);
    }
  }

  void recordRoadInference({
    required int durationMs,
    String? delegate,
    DateTime? now,
  }) {
    final t = now ?? DateTime.now();
    _lastRoadAt = t;
    _framesSinceRoadScan = 0;
    _lastRoadLatencyMs = durationMs;
    _roadLatencyStats.add(durationMs);
    if (delegate != null && delegate.isNotEmpty) {
      _roadDelegate = delegate;
    }
    _pushTimestamp(_roadTimestamps, t);
  }

  void recordRiskEvaluation({required int durationMs}) {
    _riskEvalLatencyStats.add(durationMs);
  }

  bool shouldRunRoadInferenceNext({
    required bool roadBusy,
    DateTime? now,
  }) {
    _frameCounter++;
    _framesSinceRoadScan++;
    if (roadBusy) {
      _skippedRoadCount++;
      _lastSkipReason = 'road_busy';
      return false;
    }

    final t = now ?? DateTime.now();
    if (_lastRoadAt != null && _profile.maxRoadFps > 0) {
      final minRoadMs = (1000 / _profile.maxRoadFps).round();
      if (t.difference(_lastRoadAt!).inMilliseconds < minRoadMs &&
          _framesSinceRoadScan < roadStrideMax * 2) {
        _skippedRoadCount++;
        _lastSkipReason = 'road_fps_cap';
        return false;
      }
    }

    if (_lastTrafficLatencyMs > (trafficBudgetMs * 1.6).round() &&
        _framesSinceRoadScan < roadStrideMax * 2) {
      _skippedRoadCount++;
      _lastSkipReason = 'traffic_over_budget';
      return false;
    }

    if (_frameCounter % _currentStride == 0 ||
        _framesSinceRoadScan >= roadStrideMax * 2) {
      _lastSkipReason = 'scheduled';
      return true;
    }

    _skippedRoadCount++;
    _lastSkipReason = 'stride_wait';
    return false;
  }

  void _pushTimestamp(List<DateTime> list, DateTime now) {
    list.add(now);
    while (list.isNotEmpty && now.difference(list.first).inMilliseconds > 2500) {
      list.removeAt(0);
    }
  }

  double _fpsFor(List<DateTime> list) {
    if (list.length < 2) return 0.0;
    final ms = list.last.difference(list.first).inMilliseconds;
    if (ms <= 20) return 0.0;
    return (list.length - 1) / (ms / 1000.0);
  }

  void reset() {
    _frameCounter = 0;
    _framesSinceRoadScan = 0;
    _currentStride = roadStrideMin;
    _lastTrafficLatencyMs = 0;
    _lastRoadLatencyMs = 0;
    _skippedRoadCount = 0;
    _skippedTrafficCount = 0;
    _lastSkipReason = 'initializing';
    _lastTrafficAt = null;
    _lastRoadAt = null;
    _trafficLatencyStats.clear();
    _roadLatencyStats.clear();
    _riskEvalLatencyStats.clear();
    _trafficTimestamps.clear();
    _roadTimestamps.clear();
  }
}

/// Top-level persistent isolate entry point for RoadGuard ROI cropping so
/// decoding/cropping/encoding runs once per worker instead of spawning per frame.
void _roiWorkerMain(SendPort mainSendPort) {
  final port = ReceivePort();
  mainSendPort.send(port.sendPort);

  port.listen((message) {
    if (message == null) {
      port.close();
      return;
    }
    if (message is! List || message.length < 4) return;
    final int id = message[0] as int;
    final Uint8List jpegBytes = message[1] as Uint8List;
    final double bottomFraction = message[2] as double;
    final SendPort replyPort = message[3] as SendPort;

    try {
      final res = RoadHazardDetectorService.cropForwardRoadRoiSync(
        jpegBytes,
        bottomFraction,
      );
      if (res == null) {
        replyPort.send([id, null]);
      } else {
        replyPort.send([id, res.bytes, res.topNorm, res.heightNorm]);
      }
    } catch (_) {
      replyPort.send([id, null]);
    }
  });
}

class _PersistentRoiWorker {
  Isolate? _isolate;
  SendPort? _workerPort;
  ReceivePort? _responsePort;
  Future<SendPort?>? _starting;
  bool _disposed = false;
  int _nextId = 1;
  final Map<int, Completer<({Uint8List bytes, double topNorm, double heightNorm})?>>
      _pending = {};

  Future<SendPort?> _ensureWorker() async {
    if (_disposed) return null;
    if (_workerPort != null) return _workerPort;
    if (_starting != null) return _starting;

    final completer = Completer<SendPort?>();
    _starting = completer.future;

    final initPort = ReceivePort();
    _responsePort = ReceivePort();

    _responsePort!.listen((msg) {
      if (msg is List && msg.isNotEmpty && msg[0] is int) {
        final id = msg[0] as int;
        final pending = _pending.remove(id);
        if (pending == null || pending.isCompleted) return;
        if (msg.length >= 4 && msg[1] is Uint8List) {
          pending.complete((
            bytes: msg[1] as Uint8List,
            topNorm: msg[2] as double,
            heightNorm: msg[3] as double,
          ));
        } else {
          pending.complete(null);
        }
      }
    });

    try {
      _isolate = await Isolate.spawn(_roiWorkerMain, initPort.sendPort);
      _workerPort = await initPort.first.timeout(const Duration(seconds: 2)) as SendPort;
      initPort.close();
      if (_disposed) {
        _workerPort?.send(null);
        completer.complete(null);
      } else {
        completer.complete(_workerPort);
      }
    } catch (_) {
      initPort.close();
      completer.complete(null);
    } finally {
      _starting = null;
    }
    return completer.future;
  }

  Future<({Uint8List bytes, double topNorm, double heightNorm})?> crop(
    Uint8List jpegBytes,
    double bottomFraction,
  ) async {
    final port = await _ensureWorker();
    if (port == null || _disposed || _responsePort == null) return null;
    final id = _nextId++;
    final completer =
        Completer<({Uint8List bytes, double topNorm, double heightNorm})?>();
    _pending[id] = completer;
    port.send([id, jpegBytes, bottomFraction, _responsePort!.sendPort]);
    return completer.future.timeout(
      const Duration(seconds: 2),
      onTimeout: () {
        _pending.remove(id);
        return null;
      },
    );
  }

  Future<void> dispose() async {
    _disposed = true;
    for (final c in _pending.values) {
      if (!c.isCompleted) c.complete(null);
    }
    _pending.clear();
    _workerPort?.send(null);
    _workerPort = null;
    _responsePort?.close();
    _responsePort = null;
    _isolate?.kill(priority: Isolate.immediate);
    _isolate = null;
  }
}

class RoadHazardDetectorService {
  static const String defaultModelAsset =
      'assets/models/roadguard_yolov8n_int8.tflite';

  YOLO? _yolo;
  bool _isLoaded = false;
  bool _isLoading = false;
  bool _isBusy = false;
  bool _isDisposed = false;
  String? _lastError;
  String _activeDelegate = 'CPU';
  double confidenceThreshold;
  double iouThreshold;

  final _PersistentRoiWorker _roiWorker = _PersistentRoiWorker();

  /// Restricts road-hazard inference to the lower [roiBottomFraction] of the
  /// frame (forward asphalt region) while mapping output boxes back to [0..1]
  /// full-frame coordinates. Set to 1.0 to bypass cropping completely.
  double roiBottomFraction;

  RoadHazardDetectorService({
    this.confidenceThreshold = 0.25,
    this.iouThreshold = 0.45,
    this.roiBottomFraction = 0.70,
  });

  bool get isLoaded => _isLoaded;
  bool get isBusy => _isBusy;
  bool get isDisposed => _isDisposed;
  String? get lastError => _lastError;
  String get activeDelegate => _activeDelegate;

  Future<bool> ensureLoaded() async {
    if (_isDisposed) return false;
    if (_isLoaded && _yolo != null) return true;
    if (_isLoading) return false;
    _isLoading = true;
    try {
      final instance = YOLO(
        modelPath: defaultModelAsset,
        task: YOLOTask.detect,
        useGpu: false,
        useMultiInstance: true,
        numItemsThreshold: 12,
      );
      final ok = await instance.loadModel();
      if (_isDisposed) {
        await instance.dispose();
        return false;
      }
      if (ok) {
        _yolo = instance;
        _isLoaded = true;
        _lastError = null;
      } else {
        _lastError = 'Failed to load RoadGuard INT8 TFLite model.';
      }
      return ok;
    } catch (e) {
      _lastError = '$e';
      debugPrint('RoadHazardDetectorService load error: $e');
      return false;
    } finally {
      _isLoading = false;
    }
  }

  /// Crops the forward road ROI (if configured < 1.0) in a persistent background
  /// worker isolate and runs RoadGuard YOLOv8n INT8 detection.
  Future<({List<RoadHazardDetection> detections, int durationMs, String delegate})>
      detectFromJpeg(
    Uint8List jpegBytes, {
    DateTime? observationTime,
  }) async {
    if (_isDisposed || _isBusy) {
      return (detections: const <RoadHazardDetection>[], durationMs: 0, delegate: _activeDelegate);
    }
    _isBusy = true;
    final sw = Stopwatch()..start();
    try {
      final loaded = await ensureLoaded();
      if (!loaded || _yolo == null || _isDisposed) {
        return (detections: const <RoadHazardDetection>[], durationMs: 0, delegate: _activeDelegate);
      }

      final now = observationTime ?? DateTime.now();
      var inferenceBytes = jpegBytes;
      var roiTopNormalized = 0.0;
      var roiHeightNormalized = 1.0;

      if (roiBottomFraction > 0.35 && roiBottomFraction < 0.99) {
        final cropped = await _roiWorker.crop(jpegBytes, roiBottomFraction);
        if (_isDisposed) {
          return (detections: const <RoadHazardDetection>[], durationMs: 0, delegate: _activeDelegate);
        }
        if (cropped != null) {
          inferenceBytes = cropped.bytes;
          roiTopNormalized = cropped.topNorm;
          roiHeightNormalized = cropped.heightNorm;
        }
      }

      final result = await _yolo!.predict(
        inferenceBytes,
        confidenceThreshold: confidenceThreshold,
        iouThreshold: iouThreshold,
      );
      sw.stop();
      if (_isDisposed) {
        return (detections: const <RoadHazardDetection>[], durationMs: 0, delegate: _activeDelegate);
      }

      final accel = result['accelerator']?.toString();
      if (accel != null && accel.isNotEmpty) {
        _activeDelegate = accel;
      }

      final rawList = result['detections'] as List<dynamic>? ?? const [];
      final detections = parseDetectionMaps(
        rawList,
        observationTime: now,
        confidenceThreshold: confidenceThreshold,
        roiTopNormalized: roiTopNormalized,
        roiHeightNormalized: roiHeightNormalized,
      );

      return (
        detections: detections,
        durationMs: sw.elapsedMilliseconds,
        delegate: _activeDelegate,
      );
    } catch (e) {
      debugPrint('RoadHazardDetectorService inference error: $e');
      return (detections: const <RoadHazardDetection>[], durationMs: 0, delegate: _activeDelegate);
    } finally {
      _isBusy = false;
    }
  }

  /// Parses raw YOLO result maps into [RoadHazardDetection] objects with ROI
  /// coordinate un-mapping. Exposed statically for deterministic unit testing.
  static List<RoadHazardDetection> parseDetectionMaps(
    List<dynamic> rawList, {
    required DateTime observationTime,
    double confidenceThreshold = 0.25,
    double roiTopNormalized = 0.0,
    double roiHeightNormalized = 1.0,
  }) {
    final detections = <RoadHazardDetection>[];
    for (final item in rawList) {
      if (item is! Map) continue;
      final yoloRes = YOLOResult.fromMap(item);
      if (yoloRes.confidence < confidenceThreshold) continue;

      final hazardClass =
          RoadHazardClassMetadata.fromLabel(yoloRes.className) ??
              RoadHazardClassMetadata.fromModelClassIndex(yoloRes.classIndex);
      if (hazardClass == null) continue;

      final box = yoloRes.normalizedBox;
      final left = box.left.clamp(0.0, 1.0).toDouble();
      final right = box.right.clamp(0.0, 1.0).toDouble();
      final top = (roiTopNormalized + box.top * roiHeightNormalized)
          .clamp(0.0, 1.0)
          .toDouble();
      final bottom = (roiTopNormalized + box.bottom * roiHeightNormalized)
          .clamp(0.0, 1.0)
          .toDouble();
      if (right <= left || bottom <= top) continue;

      detections.add(RoadHazardDetection(
        hazardClass: hazardClass,
        confidence: yoloRes.confidence,
        boundingBox: Rect.fromLTRB(left, top, right, bottom),
        observedAt: observationTime,
      ));
    }
    return detections;
  }

  @visibleForTesting
  Future<({Uint8List bytes, double topNorm, double heightNorm})?>
      cropForwardRoadRoiForTesting(
    Uint8List jpegBytes,
    double bottomFraction,
  ) =>
      _roiWorker.crop(jpegBytes, bottomFraction);

  static ({Uint8List bytes, double topNorm, double heightNorm})?
      cropForwardRoadRoiSync(
    Uint8List jpegBytes,
    double bottomFraction,
  ) {
    final decoded = img.decodeJpg(jpegBytes);
    if (decoded == null || decoded.width < 64 || decoded.height < 64) {
      return null;
    }
    final topY = ((1.0 - bottomFraction) * decoded.height)
        .round()
        .clamp(0, decoded.height - 32);
    final cropH = decoded.height - topY;
    final cropped = img.copyCrop(
      decoded,
      x: 0,
      y: topY,
      width: decoded.width,
      height: cropH,
    );
    final encoded = Uint8List.fromList(img.encodeJpg(cropped, quality: 85));
    return (
      bytes: encoded,
      topNorm: topY / decoded.height,
      heightNorm: cropH / decoded.height,
    );
  }

  Future<void> dispose() async {
    _isDisposed = true;
    await _roiWorker.dispose();
    await _yolo?.dispose();
    _yolo = null;
    _isLoaded = false;
  }
}
