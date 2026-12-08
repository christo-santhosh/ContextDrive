import 'dart:collection';
import 'dart:ui';

import 'detected_object.dart';

enum ProximityCategory { far, medium, near, veryNear, unknown }
enum ClosingRate { closing, stable, separating, unknown }

/// Bounded fixed-capacity FIFO ring buffer matching TempoRisk's O(1) memory design.
class RingBuffer<T> {
  RingBuffer(this.capacity) : assert(capacity > 0);

  final int capacity;
  final ListQueue<T> _queue = ListQueue<T>();

  void add(T value) {
    if (_queue.length >= capacity) {
      _queue.removeFirst();
    }
    _queue.addLast(value);
  }

  List<T> toList({bool growable = false}) => _queue.toList(growable: growable);
  int get length => _queue.length;
  bool get isEmpty => _queue.isEmpty;
  bool get isNotEmpty => _queue.isNotEmpty;
  T get first => _queue.first;
  T get last => _queue.last;

  T operator [](int index) => _queue.elementAt(index);

  void clear() => _queue.clear();
}

class TrackedObject {
  static const int historyCapacity = 10;
  static const double mediumAreaThreshold = 0.05;
  static const double nearAreaThreshold = 0.15;
  static const double veryNearAreaThreshold = 0.40;
  static const double approachAreaThreshold = 0.025;
  static const double closingGrowthPerSecond = 0.15;

  final int trackId;
  final RoadObjectType type;
  final String trackingGroup;
  String label;
  Rect smoothedBox;
  Rect rawBox;
  double confidence;
  final DateTime firstSeen;
  DateTime lastSeen;
  int framesMissed = 0;
  int visibleFrames = 1;

  /// Legacy 1.5s sliding window used by ContextDrive v5.1 developing-approach checks.
  final List<({DateTime time, double area})> areaHistory = [];

  /// TempoRisk fixed-size ring buffers (capacity = 10).
  final RingBuffer<Rect> boxHistory = RingBuffer<Rect>(historyCapacity);
  final RingBuffer<Offset> centerHistory = RingBuffer<Offset>(historyCapacity);
  final RingBuffer<Offset> velocityHistory = RingBuffer<Offset>(historyCapacity);
  final RingBuffer<double> confidenceHistory = RingBuffer<double>(historyCapacity);
  final RingBuffer<DateTime> timestampHistory = RingBuffer<DateTime>(historyCapacity);

  ProximityCategory proximity = ProximityCategory.unknown;
  ClosingRate closingRate = ClosingRate.unknown;
  double? growthPerSecond;

  TrackedObject({
    required this.trackId,
    required this.type,
    required this.label,
    String? trackingGroup,
    required this.smoothedBox,
    required this.confidence,
    required this.lastSeen,
  })  : trackingGroup = trackingGroup ??
            DetectionLabelNormalizer.trackingGroupFor(label, type),
        rawBox = smoothedBox,
        firstSeen = lastSeen {
    _recordMeasurement(smoothedBox, confidence, lastSeen, isNew: true);
  }

  double get area => smoothedBox.width * smoothedBox.height;

  /// Bottom-center-to-frame-bottom image-space depth proxy (normalized 0..1).
  /// Explicitly NOT physical metres.
  double get bottomDepthProxy => (1.0 - smoothedBox.bottom).clamp(0.0, 1.0);

  /// Horizontal bearing relative to image center (-0.5 left to +0.5 right).
  double get horizontalBearing => (smoothedBox.center.dx - 0.5).clamp(-0.5, 0.5);

  double get trackedDurationSeconds =>
      (lastSeen.difference(firstSeen).inMilliseconds / 1000.0).clamp(0.0, 3600.0);

  double get meanConfidence {
    if (confidenceHistory.isEmpty) return confidence;
    var sum = 0.0;
    for (final c in confidenceHistory.toList()) {
      sum += c;
    }
    return sum / confidenceHistory.length;
  }

  Offset get meanVelocity {
    if (velocityHistory.isEmpty) return Offset.zero;
    var sx = 0.0;
    var sy = 0.0;
    final list = velocityHistory.toList();
    for (final v in list) {
      sx += v.dx;
      sy += v.dy;
    }
    return Offset(sx / list.length, sy / list.length);
  }

  bool get isOccluded => framesMissed > 0;
  bool get hasSufficientHistory => areaHistory.length >= 3 && growthPerSecond != null;
  bool get isDevelopingApproach =>
      hasSufficientHistory &&
      area >= approachAreaThreshold &&
      growthPerSecond! > closingGrowthPerSecond &&
      closingRate == ClosingRate.closing;

  void updateWithDetection(DetectedObject detection, DateTime now) {
    final prevCenter = smoothedBox.center;
    final prevTime = lastSeen;

    // Update semantic label if more specific than generic 'road_vehicle'
    if (detection.label != 'road_vehicle') {
      label = detection.label;
    }
    confidence = detection.confidence;
    rawBox = detection.boundingBox;
    lastSeen = now;
    framesMissed = 0;
    visibleFrames++;

    // Keep enough smoothing to reject one-frame jitter while responding quickly.
    const alpha = 0.45;
    smoothedBox = Rect.fromLTRB(
      smoothedBox.left * (1 - alpha) + detection.boundingBox.left * alpha,
      smoothedBox.top * (1 - alpha) + detection.boundingBox.top * alpha,
      smoothedBox.right * (1 - alpha) + detection.boundingBox.right * alpha,
      smoothedBox.bottom * (1 - alpha) + detection.boundingBox.bottom * alpha,
    );

    final dtSeconds = now.difference(prevTime).inMilliseconds / 1000.0;
    if (dtSeconds > 0.001) {
      velocityHistory.add(Offset(
        (smoothedBox.center.dx - prevCenter.dx) / dtSeconds,
        (smoothedBox.center.dy - prevCenter.dy) / dtSeconds,
      ));
    }

    _recordMeasurement(smoothedBox, confidence, now, isNew: false);
  }

  void _recordMeasurement(
    Rect box,
    double conf,
    DateTime now, {
    required bool isNew,
  }) {
    boxHistory.add(box);
    centerHistory.add(box.center);
    confidenceHistory.add(conf);
    timestampHistory.add(now);
    if (isNew) {
      velocityHistory.add(Offset.zero);
    }

    areaHistory.add((time: now, area: area));
    areaHistory.removeWhere((entry) => now.difference(entry.time).inMilliseconds > 1500);
    _updateProximity();
    _updateClosingRate();
  }

  void _updateProximity() {
    if (area > veryNearAreaThreshold) {
      proximity = ProximityCategory.veryNear;
    } else if (area > nearAreaThreshold) {
      proximity = ProximityCategory.near;
    } else if (area > mediumAreaThreshold) {
      proximity = ProximityCategory.medium;
    } else {
      proximity = ProximityCategory.far;
    }
  }

  void _updateClosingRate() {
    growthPerSecond = null;
    if (areaHistory.length < 3) {
      closingRate = ClosingRate.unknown;
      return;
    }
    final first = areaHistory.first;
    final last = areaHistory.last;
    final seconds = last.time.difference(first.time).inMilliseconds / 1000.0;
    if (seconds < 0.20 || first.area <= 0) {
      closingRate = ClosingRate.unknown;
      return;
    }
    growthPerSecond = (last.area / first.area - 1.0) / seconds;
    final recent = areaHistory.sublist(areaHistory.length - 3);
    final consistentlyGrowing =
        recent[1].area > recent[0].area * 1.01 &&
        recent[2].area > recent[1].area * 1.01;
    final consistentlyShrinking =
        recent[1].area < recent[0].area * 0.99 &&
        recent[2].area < recent[1].area * 0.99;
    if (growthPerSecond! > closingGrowthPerSecond && consistentlyGrowing) {
      closingRate = ClosingRate.closing;
    } else if (growthPerSecond! < -closingGrowthPerSecond && consistentlyShrinking) {
      closingRate = ClosingRate.separating;
    } else {
      closingRate = ClosingRate.stable;
    }
  }
}
