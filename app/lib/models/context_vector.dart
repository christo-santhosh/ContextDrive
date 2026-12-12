import 'alert_explanation.dart';
import 'frame_metadata.dart';
import 'risk_level.dart';
import '../engine/roadguard_risk_engine.dart';
import '../engine/temporal_risk_memory.dart';
import '../managers/overspeed_monitor.dart';
import '../services/imu_service.dart';

export 'alert_explanation.dart';
export 'frame_metadata.dart';
export 'risk_level.dart';

/// The observed environmental category. `unknown` is deliberately distinct
/// from clear weather: a missing provider response must never imply good
/// conditions.
enum WeatherCategory { unknown, clear, rain, heavyRain, fog }

enum DaylightCondition { unknown, day, dawnDusk, night }

enum VisibilityAssessment { poor, adequate, unknown }

/// Directional motion is only emitted when the source can support it.
/// Physical phone IMU remains [unknown] until mount calibration exists.
enum MotionClassification { unknown, normal, hardBraking, rapidAcceleration }

/// Risk level definition lives in `risk_level.dart` and is re-exported above.

/// Quality/status of the inputs used by an assessment. A known hazard remains
/// visible even when this is limited.
enum AssessmentDataQuality { good, limited, stale }

/// Distinguishes research baselines from the proposed ContextDrive 2.0 engine.
enum EvaluationMode {
  contextDriveBaseline, // Baseline A: ContextDrive v5.1
  paperBaselines,       // Baseline B: TempoRisk + RoadGuard exact paper baselines
  contextDrive2,        // Proposed Unified ContextDrive 2.0
}

class ContextVector {
  final double? currentSpeed;
  final int? currentSpeedLimit;
  final WeatherCategory weatherCategory;
  final DaylightCondition daylightCondition;
  final int? visibilityMeters;
  final bool isWeatherAvailable;
  final VisibilityAssessment visibilityAssessment;
  final int nearbyVehicles;
  final int nearbyVrus;
  /// Visual proxy derived from a tracked bounding-box area, not metres.
  final double closestVehicleDistance;
  final bool isClosingIn;
  /// A short-horizon image-space trend: a tracked box is consistently growing
  /// while still outside the existing near/very-near categories.
  final bool isVisualApproachDeveloping;
  final double? closestVehicleArea;
  final double? visualGrowthPerSecond;
  final bool visualDataFresh;
  final bool roadDataFresh;
  final PerceptionAvailability trafficAvailability;
  final PerceptionAvailability roadAvailability;
  final double? speedLimitConfidence;
  final String? speedLimitSource;
  final OverspeedBand? persistentOverspeedBand;
  final MotionClassification motion;
  /// Signed longitudinal acceleration in m/s² where available. Positive is
  /// acceleration in the direction of travel; negative is deceleration.
  final double? longitudinalAcceleration;
  final bool telemetryFresh;
  final String? speedQualityReason;
  final String? weatherQualityReason;
  final String? timeQualityReason;

  // ContextDrive 2.0 unified domain inputs
  final TemporalRiskAssessment? tempoRisk;
  final RoadHazardAssessment? roadHazard;
  final SensorAnalyticsSnapshot? sensorAnalytics;
  final EvaluationMode evaluationMode;

  ContextVector({
    required this.currentSpeed,
    required this.currentSpeedLimit,
    required this.weatherCategory,
    required this.daylightCondition,
    required this.visibilityMeters,
    required this.isWeatherAvailable,
    required this.nearbyVehicles,
    this.nearbyVrus = 0,
    required this.closestVehicleDistance,
    required this.isClosingIn,
    this.isVisualApproachDeveloping = false,
    this.closestVehicleArea,
    this.visualGrowthPerSecond,
    this.visualDataFresh = true,
    this.roadDataFresh = true,
    this.trafficAvailability = PerceptionAvailability.fresh,
    this.roadAvailability = PerceptionAvailability.fresh,
    this.speedLimitConfidence,
    this.speedLimitSource,
    this.persistentOverspeedBand,
    required this.motion,
    this.longitudinalAcceleration,
    this.telemetryFresh = true,
    this.speedQualityReason,
    this.weatherQualityReason,
    this.timeQualityReason,
    this.tempoRisk,
    this.roadHazard,
    this.sensorAnalytics,
    this.evaluationMode = EvaluationMode.contextDrive2,
    VisibilityAssessment? visibilityAssessment,
  }) : visibilityAssessment = visibilityAssessment ??
            calculateVisibility(
              weatherCategory: weatherCategory,
              daylightCondition: daylightCondition,
              visibilityMeters: visibilityMeters,
              isWeatherAvailable: isWeatherAvailable,
            );

  bool get isRaining => weatherCategory == WeatherCategory.rain || weatherCategory == WeatherCategory.heavyRain;
  bool get isNight => daylightCondition == DaylightCondition.night;

  static VisibilityAssessment calculateVisibility({
    required WeatherCategory weatherCategory,
    required DaylightCondition daylightCondition,
    required int? visibilityMeters,
    required bool isWeatherAvailable,
  }) {
    if (weatherCategory == WeatherCategory.fog || weatherCategory == WeatherCategory.heavyRain || daylightCondition == DaylightCondition.night || (isWeatherAvailable && visibilityMeters != null && visibilityMeters < RiskThresholds.poorVisibilityMeters)) {
      return VisibilityAssessment.poor;
    }
    if (isWeatherAvailable && visibilityMeters != null && visibilityMeters >= RiskThresholds.poorVisibilityMeters) {
      return VisibilityAssessment.adequate;
    }
    return VisibilityAssessment.unknown;
  }
}

/// Centralised deterministic rule limits.
abstract final class RiskThresholds {
  static const double veryNearVisualProxy = 0.10;
  static const double nearVisualProxy = 0.30;
  static const int poorVisibilityMeters = 1000;
  static const double speedLimitModerateExcessKmh = 0;
  static const double speedLimitHighExcessKmh = 20;
  static const double highSpeedPoorVisibilityKmh = 80;
  static const double minimumMotionSpeedKmh = 5;
  static const double hardBrakingMps2 = -3.5;
  static const double rapidAccelerationMps2 = 3.0;
}

class MotionClassifier {
  const MotionClassifier._();

  static MotionClassification classify({required double? speedKmh, required double? longitudinalAcceleration}) {
    if (speedKmh == null || speedKmh < RiskThresholds.minimumMotionSpeedKmh || longitudinalAcceleration == null) {
      return MotionClassification.unknown;
    }
    if (longitudinalAcceleration <= RiskThresholds.hardBrakingMps2) return MotionClassification.hardBraking;
    if (longitudinalAcceleration >= RiskThresholds.rapidAccelerationMps2) return MotionClassification.rapidAcceleration;
    return MotionClassification.normal;
  }
}

/// Unified structured output keeping traffic risk, road-surface risk,
/// motion assessment, input quality, and environmental guidance independent.
class RiskAssessment {
  final RiskLevel level;
  final RiskLevel trafficRiskLevel;
  final RiskLevel roadRiskLevel;
  final double trafficRiskScore;       // [0..1] TempoRisk score (or proxy)
  final double roadSafetyScore;        // 0..100 RoadGuard-compatible safety score (higher = safer)
  final double roadBaselineSafetyScore;// 0..100 exact RoadGuard 70:30 baseline score
  final String roadSafetyCategory;     // Safe / Moderate / Risky / High Risk / Extreme Risk
  final String trafficSummary;
  final String roadSummary;
  final AssessmentDataQuality dataQualityStatus;
  final String whatHappened;
  final String whyExplanation;
  final String recommendation;
  final String primaryReason;
  final String primaryDomain;
  final List<String> evidenceReasons;
  final List<String> contextModifiers;
  final List<String> dataQuality;
  final List<String> advisories;
  final List<String> activeEvents;
  final DateTime? raisedAt;
  final RiskLevel? previousLevel;
  final bool isStale;
  final AlertExplanation? explanation;

  const RiskAssessment({
    required this.level,
    this.trafficRiskLevel = RiskLevel.low,
    this.roadRiskLevel = RiskLevel.low,
    this.trafficRiskScore = 0.0,
    this.roadSafetyScore = 100.0,
    this.roadBaselineSafetyScore = 100.0,
    this.roadSafetyCategory = 'Safe',
    this.trafficSummary = 'No traffic collision threat active.',
    this.roadSummary = 'No road-surface hazard active.',
    required this.dataQualityStatus,
    required this.whatHappened,
    required this.whyExplanation,
    required this.recommendation,
    this.primaryReason = '',
    this.primaryDomain = '',
    this.evidenceReasons = const [],
    this.contextModifiers = const [],
    this.dataQuality = const [],
    this.advisories = const [],
    this.activeEvents = const [],
    this.raisedAt,
    this.previousLevel,
    this.isStale = false,
    this.explanation,
  });

  String get howExplanation => whatHappened;
  bool get hasHazard => level != RiskLevel.low;

  RiskAssessment copyWith({
    RiskLevel? level,
    RiskLevel? trafficRiskLevel,
    RiskLevel? roadRiskLevel,
    double? trafficRiskScore,
    double? roadSafetyScore,
    double? roadBaselineSafetyScore,
    String? roadSafetyCategory,
    String? trafficSummary,
    String? roadSummary,
    AssessmentDataQuality? dataQualityStatus,
    String? whatHappened,
    String? whyExplanation,
    String? recommendation,
    String? primaryReason,
    String? primaryDomain,
    List<String>? evidenceReasons,
    List<String>? contextModifiers,
    List<String>? dataQuality,
    List<String>? advisories,
    List<String>? activeEvents,
    DateTime? raisedAt,
    RiskLevel? previousLevel,
    bool? isStale,
    AlertExplanation? explanation,
  }) => RiskAssessment(
    level: level ?? this.level,
    trafficRiskLevel: trafficRiskLevel ?? this.trafficRiskLevel,
    roadRiskLevel: roadRiskLevel ?? this.roadRiskLevel,
    trafficRiskScore: trafficRiskScore ?? this.trafficRiskScore,
    roadSafetyScore: roadSafetyScore ?? this.roadSafetyScore,
    roadBaselineSafetyScore: roadBaselineSafetyScore ?? this.roadBaselineSafetyScore,
    roadSafetyCategory: roadSafetyCategory ?? this.roadSafetyCategory,
    trafficSummary: trafficSummary ?? this.trafficSummary,
    roadSummary: roadSummary ?? this.roadSummary,
    dataQualityStatus: dataQualityStatus ?? this.dataQualityStatus,
    whatHappened: whatHappened ?? this.whatHappened,
    whyExplanation: whyExplanation ?? this.whyExplanation,
    recommendation: recommendation ?? this.recommendation,
    primaryReason: primaryReason ?? this.primaryReason,
    primaryDomain: primaryDomain ?? this.primaryDomain,
    evidenceReasons: evidenceReasons ?? this.evidenceReasons,
    contextModifiers: contextModifiers ?? this.contextModifiers,
    dataQuality: dataQuality ?? this.dataQuality,
    advisories: advisories ?? this.advisories,
    activeEvents: activeEvents ?? this.activeEvents,
    raisedAt: raisedAt ?? this.raisedAt,
    previousLevel: previousLevel ?? this.previousLevel,
    isStale: isStale ?? this.isStale,
    explanation: explanation ?? this.explanation,
  );
}
