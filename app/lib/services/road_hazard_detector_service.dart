import 'dart:async';
import 'dart:ui';

import 'package:flutter/foundation.dart';
import 'package:image/image.dart' as img;
import 'package:ultralytics_yolo/ultralytics_yolo.dart';

import '../models/road_hazard.dart';

/// Adaptive dual-model inference scheduler balancing primary traffic perception
/// (`yolo26n`) with road-surface hazard perception (`roadguard_yolov8n_int8`).
///
/// Traffic safety remains highest priority: when traffic latency rises above
/// budget, road-hazard execution automatically increases its frame-skip stride
/// rather than building a stale queue or starving traffic tracking.
class AdaptiveInferenceScheduler {
  AdaptiveInferenceScheduler({
    this.roadStrideMin = 2,
    this.roadStrideMax = 6,
    this.trafficBudgetMs = 75,
  });

  final int roadStrideMin;
  final int roadStrideMax;
  final int trafficBudgetMs;

  int _frameCounter = 0;
  int _currentStride = 2;
  int _lastTrafficLatencyMs = 0;
  int _lastRoadLatencyMs = 0;
  final List<DateTime> _trafficTimestamps = [];
  final List<DateTime> _roadTimestamps = [];
  String _trafficDelegate = 'CPU';
  String _roadDelegate = 'CPU';

  int get currentRoadStride => _currentStride;
  int get lastTrafficLatencyMs => _lastTrafficLatencyMs;
  int get lastRoadLatencyMs => _lastRoadLatencyMs;
  String get trafficDelegate => _trafficDelegate;
  String get roadDelegate => _roadDelegate;

  double get trafficFps => _fpsFor(_trafficTimestamps);
  double get roadFps => _fpsFor(_roadTimestamps);

  void recordTrafficInference({
    required int durationMs,
    String? delegate,
    DateTime? now,
  }) {
    final t = now ?? DateTime.now();
    _lastTrafficLatencyMs = durationMs;
    if (delegate != null && delegate.isNotEmpty) {
      _trafficDelegate = delegate;
    }
    _pushTimestamp(_trafficTimestamps, t);

    // Dynamically adjust road-hazard stride based on measured traffic runtime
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
    _lastRoadLatencyMs = durationMs;
    if (delegate != null && delegate.isNotEmpty) {
      _roadDelegate = delegate;
    }
    _pushTimestamp(_roadTimestamps, t);
  }

  bool shouldRunRoadInferenceNext({required bool roadBusy}) {
    _frameCounter++;
    if (roadBusy) return false;
    return _frameCounter % _currentStride == 0;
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
    _currentStride = roadStrideMin;
    _lastTrafficLatencyMs = 0;
    _lastRoadLatencyMs = 0;
    _trafficTimestamps.clear();
    _roadTimestamps.clear();
  }
}

class RoadHazardDetectorService {
  static const String defaultModelAsset =
      'assets/models/roadguard_yolov8n_int8.tflite';

  YOLO? _yolo;
  bool _isLoaded = false;
  bool _isLoading = false;
  bool _isBusy = false;
  String? _lastError;
  String _activeDelegate = 'CPU';
  double confidenceThreshold;
  double iouThreshold;

  /// Restricts road-hazard inference to the lower [roiBottomFraction] of the
  /// frame (forward asphalt region) while mapping output boxes back to [0..1]
  /// full-frame coordinates. Set to 1.0 to evaluate the entire frame.
  double roiBottomFraction;

  RoadHazardDetectorService({
    this.confidenceThreshold = 0.25,
    this.iouThreshold = 0.45,
    this.roiBottomFraction = 0.70,
  });

  bool get isLoaded => _isLoaded;
  bool get isBusy => _isBusy;
  String? get lastError => _lastError;
  String get activeDelegate => _activeDelegate;

  Future<bool> ensureLoaded() async {
    if (_isLoaded && _yolo != null) return true;
    if (_isLoading) return false;
    _isLoading = true;
    try {
      // INT8 models execute reliably on LiteRT CPU/XNNPACK without GPU dequantization overhead.
      final instance = YOLO(
        modelPath: defaultModelAsset,
        task: YOLOTask.detect,
        useGpu: false,
        useMultiInstance: true,
        numItemsThreshold: 12,
      );
      final ok = await instance.loadModel();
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

  /// Crops the forward road ROI (if configured < 1.0) in compressed JPEG bytes
  /// and runs RoadGuard YOLOv8n INT8 detection. Returns normalized full-frame detections.
  Future<({List<RoadHazardDetection> detections, int durationMs, String delegate})>
      detectFromJpeg(
    Uint8List jpegBytes, {
    DateTime? observationTime,
  }) async {
    if (_isBusy) {
      return (detections: const <RoadHazardDetection>[], durationMs: 0, delegate: _activeDelegate);
    }
    _isBusy = true;
    final sw = Stopwatch()..start();
    try {
      final loaded = await ensureLoaded();
      if (!loaded || _yolo == null) {
        return (detections: const <RoadHazardDetection>[], durationMs: 0, delegate: _activeDelegate);
      }

      final now = observationTime ?? DateTime.now();
      var inferenceBytes = jpegBytes;
      var roiTopNormalized = 0.0;
      var roiHeightNormalized = 1.0;

      if (roiBottomFraction > 0.35 && roiBottomFraction < 0.99) {
        final cropped = _cropForwardRoadRoi(jpegBytes, roiBottomFraction);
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
      final res = YOLOResult.fromMap(item);
      if (res.confidence < confidenceThreshold) continue;

      final hazardClass = RoadHazardClassMetadata.fromLabel(res.className) ??
          RoadHazardClassMetadata.fromModelClassIndex(res.classIndex);
      if (hazardClass == null) continue;

      final box = res.normalizedBox;
      final left = box.left.clamp(0.0, 1.0);
      final right = box.right.clamp(0.0, 1.0);
      final top = (roiTopNormalized + box.top * roiHeightNormalized).clamp(0.0, 1.0);
      final bottom =
          (roiTopNormalized + box.bottom * roiHeightNormalized).clamp(0.0, 1.0);
      if (right <= left || bottom <= top) continue;

      detections.add(RoadHazardDetection(
        hazardClass: hazardClass,
        confidence: res.confidence,
        boundingBox: Rect.fromLTRB(left, top, right, bottom),
        observedAt: observationTime,
      ));
    }
    return detections;
  }

  ({Uint8List bytes, double topNorm, double heightNorm})? _cropForwardRoadRoi(
    Uint8List jpegBytes,
    double bottomFraction,
  ) {
    final decoded = img.decodeJpg(jpegBytes);
    if (decoded == null || decoded.width < 64 || decoded.height < 64) {
      return null;
    }
    final topY = ((1.0 - bottomFraction) * decoded.height).round().clamp(0, decoded.height - 32);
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
    await _yolo?.dispose();
    _yolo = null;
    _isLoaded = false;
  }
}
