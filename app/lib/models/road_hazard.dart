import 'dart:ui';

import '../models/tracked_object.dart';

/// Five RoadGuard pavement distress and road-anomaly classes.
enum RoadHazardClass {
  pothole,
  longitudinalCrack,
  transverseCrack,
  alligatorCrack,
  speedBreaker,
}

extension RoadHazardClassMetadata on RoadHazardClass {
  String get key => switch (this) {
        RoadHazardClass.pothole => 'pothole',
        RoadHazardClass.longitudinalCrack => 'longitudinal_crack',
        RoadHazardClass.transverseCrack => 'transverse_crack',
        RoadHazardClass.alligatorCrack => 'alligator_crack',
        RoadHazardClass.speedBreaker => 'speed_breaker',
      };

  String get displayName => switch (this) {
        RoadHazardClass.pothole => 'Pothole',
        RoadHazardClass.longitudinalCrack => 'Longitudinal Crack',
        RoadHazardClass.transverseCrack => 'Transverse Crack',
        RoadHazardClass.alligatorCrack => 'Alligator Crack',
        RoadHazardClass.speedBreaker => 'Speed Breaker',
      };

  /// Paper-specified heuristic severity (RoadGuard Algorithm 1, Step 3):
  /// Speed breaker = 25, Pothole = 20, Alligator/Longitudinal/Transverse cracks = 15.
  int get baselineSeverity => switch (this) {
        RoadHazardClass.speedBreaker => 25,
        RoadHazardClass.pothole => 20,
        RoadHazardClass.alligatorCrack => 15,
        RoadHazardClass.longitudinalCrack => 15,
        RoadHazardClass.transverseCrack => 15,
      };

  /// High-priority physical-shock hazards require stronger driving warnings.
  bool get isAcuteShockHazard =>
      this == RoadHazardClass.pothole || this == RoadHazardClass.speedBreaker;

  static RoadHazardClass? fromLabel(String rawLabel) {
    final norm = rawLabel.trim().toLowerCase().replaceAll('_', ' ');
    switch (norm) {
      case 'pothole':
      case '3':
        return RoadHazardClass.pothole;
      case 'longitudinal crack':
      case '0':
        return RoadHazardClass.longitudinalCrack;
      case 'transverse crack':
      case '1':
        return RoadHazardClass.transverseCrack;
      case 'alligator crack':
      case '2':
        return RoadHazardClass.alligatorCrack;
      case 'speed breaker':
      case 'speed bump':
      case 'bump':
      case '4':
        return RoadHazardClass.speedBreaker;
      default:
        return null;
    }
  }

  /// Parses the RoadGuard GitHub model index ordering (`0: Longitudinal Crack`,
  /// `1: Transverse Crack`, `2: Alligator Crack`, `3: Pothole`, `4: Speed Breaker`).
  static RoadHazardClass? fromModelClassIndex(int index) => switch (index) {
        0 => RoadHazardClass.longitudinalCrack,
        1 => RoadHazardClass.transverseCrack,
        2 => RoadHazardClass.alligatorCrack,
        3 => RoadHazardClass.pothole,
        4 => RoadHazardClass.speedBreaker,
        _ => null,
      };
}

/// Paper-defined 0–100 safety score classification bands (RoadGuard Algorithm 1, Step 13).
enum RoadGuardSafetyCategory {
  extremeRisk, // 0–20
  highRisk,    // 21–40
  risky,       // 41–60
  moderate,    // 61–80
  safe,        // 81–100
}

extension RoadGuardSafetyCategoryLabel on RoadGuardSafetyCategory {
  String get label => switch (this) {
        RoadGuardSafetyCategory.extremeRisk => 'Extreme Risk',
        RoadGuardSafetyCategory.highRisk => 'High Risk',
        RoadGuardSafetyCategory.risky => 'Risky',
        RoadGuardSafetyCategory.moderate => 'Moderate',
        RoadGuardSafetyCategory.safe => 'Safe',
      };

  static RoadGuardSafetyCategory fromScore(double safetyScore) {
    final clamped = safetyScore.clamp(0.0, 100.0);
    if (clamped <= 20.0) return RoadGuardSafetyCategory.extremeRisk;
    if (clamped <= 40.0) return RoadGuardSafetyCategory.highRisk;
    if (clamped <= 60.0) return RoadGuardSafetyCategory.risky;
    if (clamped <= 80.0) return RoadGuardSafetyCategory.moderate;
    return RoadGuardSafetyCategory.safe;
  }
}

class RoadHazardDetection {
  final RoadHazardClass hazardClass;
  final double confidence;
  final Rect boundingBox;
  final DateTime observedAt;

  const RoadHazardDetection({
    required this.hazardClass,
    required this.confidence,
    required this.boundingBox,
    required this.observedAt,
  });

  /// Normalized bottom-edge proximity proxy (`0.0` at bottom hood edge = very close,
  /// `1.0` at top horizon = far). Explicitly NOT metric distance.
  double get visualBottomProximity => (1.0 - boundingBox.bottom).clamp(0.0, 1.0);
}

enum RoadHazardWarningState {
  none,
  pending,
  warned,
  encountered,
}

class TrackedRoadHazard {
  final int trackId;
  final RoadHazardClass hazardClass;
  Rect smoothedBox;
  double confidence;
  final DateTime firstSeen;
  DateTime lastSeen;
  int visibleFrames = 1;
  int missedFrames = 0;
  bool alreadyLogged = false;
  bool encountered = false;
  bool corroboratedByImpact = false;
  DateTime? encounteredAt;
  DateTime? lastWarnedAt;
  RoadHazardWarningState warningState = RoadHazardWarningState.none;

  final RingBuffer<double> confidenceHistory = RingBuffer<double>(10);
  final RingBuffer<Rect> boxHistory = RingBuffer<Rect>(10);

  TrackedRoadHazard({
    required this.trackId,
    required this.hazardClass,
    required this.smoothedBox,
    required this.confidence,
    required this.firstSeen,
  }) : lastSeen = firstSeen {
    confidenceHistory.add(confidence);
    boxHistory.add(smoothedBox);
  }

  double get meanConfidence {
    if (confidenceHistory.isEmpty) return confidence;
    final items = confidenceHistory.toList();
    return items.reduce((a, b) => a + b) / items.length;
  }

  /// Image-space vertical position (1.0 = bottom of frame / approaching hood, 0.0 = top).
  double get bottomPosition => smoothedBox.bottom.clamp(0.0, 1.0);
  bool get isVisuallyClose => bottomPosition >= 0.72;
  bool get isConfirmed => visibleFrames >= 2;
  double get area => smoothedBox.width * smoothedBox.height;

  void update(RoadHazardDetection detection, DateTime now) {
    confidence = detection.confidence;
    lastSeen = now;
    visibleFrames++;
    missedFrames = 0;

    const alpha = 0.5;
    smoothedBox = Rect.fromLTRB(
      smoothedBox.left * (1 - alpha) + detection.boundingBox.left * alpha,
      smoothedBox.top * (1 - alpha) + detection.boundingBox.top * alpha,
      smoothedBox.right * (1 - alpha) + detection.boundingBox.right * alpha,
      smoothedBox.bottom * (1 - alpha) + detection.boundingBox.bottom * alpha,
    );

    confidenceHistory.add(confidence);
    boxHistory.add(smoothedBox);
  }
}
