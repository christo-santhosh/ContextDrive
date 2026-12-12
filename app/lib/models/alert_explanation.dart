import 'risk_level.dart';

/// Structured, deterministic alert explanation built strictly from verified
/// tracking, TempoRisk, RoadGuard, motion, and environmental state.
///
/// Designed as the single source of truth so HUD visual messages and TTS audio
/// messages describe the same hazard and driver action without contradiction.
class AlertExplanation {
  final RiskLevel level;
  final String domain;
  final String hazardClass;
  final String title;
  final String direction;
  final String approachDescription;
  final Duration? trackedDuration;
  /// Detector confidence in [0, 1] kept strictly for diagnostic metadata.
  /// Must never be presented to the driver as collision probability.
  final double? detectionConfidence;
  final String visualMessage;
  final String audioMessage;
  final String? recommendedAction;
  final bool isPassive;

  const AlertExplanation({
    required this.level,
    required this.domain,
    required this.hazardClass,
    required this.title,
    this.direction = '',
    this.approachDescription = '',
    this.trackedDuration,
    this.detectionConfidence,
    required this.visualMessage,
    required this.audioMessage,
    this.recommendedAction,
    this.isPassive = false,
  });

  /// Factory for passive road-condition logging and dashboard use (never emits audio).
  factory AlertExplanation.passiveRoadCondition({
    required String sentenceCaseClass,
    String direction = '',
    Duration? trackedDuration,
    double? detectionConfidence,
  }) {
    return AlertExplanation(
      level: RiskLevel.low,
      domain: 'road',
      hazardClass: sentenceCaseClass,
      title: '$sentenceCaseClass Recorded',
      direction: direction,
      approachDescription: 'passive surface defect',
      trackedDuration: trackedDuration,
      detectionConfidence: detectionConfidence,
      visualMessage: '$sentenceCaseClass detected. Road condition recorded.',
      audioMessage: '',
      recommendedAction: null,
      isPassive: true,
    );
  }

  Map<String, dynamic> toMap() => {
        'level': level.name,
        'domain': domain,
        'hazardClass': hazardClass,
        'title': title,
        'direction': direction,
        'approachDescription': approachDescription,
        if (trackedDuration != null) 'trackedSeconds': trackedDuration!.inMilliseconds / 1000.0,
        if (detectionConfidence != null) 'detectionConfidence': detectionConfidence,
        'visualMessage': visualMessage,
        'audioMessage': audioMessage,
        if (recommendedAction != null) 'recommendedAction': recommendedAction,
        'isPassive': isPassive,
      };
}
