import 'dart:math' as math;

import '../models/context_vector.dart';
import '../models/road_hazard.dart';
import '../services/imu_service.dart';

class RoadGuardThresholds {
  final double confidenceThreshold;
  final double maxSeverity;
  final double tauAccelMps2;
  final double tauGyroRadSec;
  final double tauSpeedVariationKmh;

  // Baseline fixed fusion weights from RoadGuard Algorithm 1, Steps 9 & 10
  final double weightAcc;
  final double weightGyro;
  final double weightSpeed;
  final double weightVisual;
  final double weightSensor;

  const RoadGuardThresholds({
    this.confidenceThreshold = 0.25,
    this.maxSeverity = 25.0,
    this.tauAccelMps2 = 6.0,
    this.tauGyroRadSec = 2.0,
    this.tauSpeedVariationKmh = 15.0,
    this.weightAcc = 0.50,
    this.weightGyro = 0.20,
    this.weightSpeed = 0.30,
    this.weightVisual = 0.70,
    this.weightSensor = 0.30,
  });

  static const RoadGuardThresholds paperBaseline = RoadGuardThresholds();
}

class RoadHazardAssessment {
  // Paper-faithful RoadGuard baseline outputs (Algorithm 1)
  final double baselineVisualRisk;      // R_vis in [0, 1]
  final double baselineSensorRisk;      // R_sens in [0, 1]
  final double baselineTotalRisk;       // R_total in [0, 1]
  final double baselineSafetyScore;     // 0–100 (higher = safer)
  final RoadGuardSafetyCategory baselineCategory;

  // ContextDrive 2.0 quality-aware & speed-aware fusion outputs
  final double improvedRoadRisk;        // [0, 1] (higher = more dangerous)
  final double improvedSafetyScore;     // 0–100 (higher = safer)
  final double fusionConfidence;        // [0, 1] reflecting sensor & visual quality
  final RiskLevel roadRiskLevel;

  // Active hazard context
  final List<TrackedRoadHazard> activeHazards;
  final TrackedRoadHazard? primaryHazard;
  final TrackedRoadHazard? corroboratedHazard;
  final String summaryMessage;
  final String recommendation;
  final List<String> evidenceReasons;
  final String? sensorQualityNote;
  /// Separate passive observation explanation for non-interruptive road defects
  /// (e.g., cracks) surfaced in dashboards and hazard logs without entering active alerts.
  final AlertExplanation? conditionExplanation;

  const RoadHazardAssessment({
    required this.baselineVisualRisk,
    required this.baselineSensorRisk,
    required this.baselineTotalRisk,
    required this.baselineSafetyScore,
    required this.baselineCategory,
    required this.improvedRoadRisk,
    required this.improvedSafetyScore,
    required this.fusionConfidence,
    required this.roadRiskLevel,
    required this.activeHazards,
    this.primaryHazard,
    this.corroboratedHazard,
    required this.summaryMessage,
    required this.recommendation,
    this.evidenceReasons = const [],
    this.sensorQualityNote,
    this.conditionExplanation,
  });

  bool get hasRoadHazard =>
      primaryHazard != null || roadRiskLevel != RiskLevel.low;

  static const RoadHazardAssessment clear = RoadHazardAssessment(
    baselineVisualRisk: 0.0,
    baselineSensorRisk: 0.0,
    baselineTotalRisk: 0.0,
    baselineSafetyScore: 100.0,
    baselineCategory: RoadGuardSafetyCategory.safe,
    improvedRoadRisk: 0.0,
    improvedSafetyScore: 100.0,
    fusionConfidence: 1.0,
    roadRiskLevel: RiskLevel.low,
    activeHazards: [],
    summaryMessage: 'No active road-surface hazards detected.',
    recommendation: 'Continue driving smoothly.',
  );
}

/// Implements BOTH:
/// 1. Exact RoadGuard baseline (Algorithm 1: R_vis, 50:20:30 R_sens, 70:30 R_total, 0-100 SafetyScore)
/// 2. ContextDrive 2.0 quality-aware, speed-aware, corroborated road-hazard fusion
class RoadGuardRiskEngine {
  RoadGuardRiskEngine({
    this.thresholds = RoadGuardThresholds.paperBaseline,
  });

  final RoadGuardThresholds thresholds;

  /// Pure paper-faithful visual risk calculation:
  /// R_vis = min(max_{i in H_t}(S(c_i) * p_i) / S_max, 1.0)
  double computeBaselineVisualRisk(List<RoadHazardDetection> detections) {
    final valid = detections
        .where((d) => d.confidence >= thresholds.confidenceThreshold)
        .toList();
    if (valid.isEmpty) return 0.0;

    var maxWeighted = 0.0;
    for (final det in valid) {
      final score = det.hazardClass.baselineSeverity * det.confidence;
      if (score > maxWeighted) {
        maxWeighted = score;
      }
    }
    return math.min(maxWeighted / thresholds.maxSeverity, 1.0);
  }

  /// Pure paper-faithful sensor risk normalization & fusion (50:20:30):
  /// R_sens = 0.50 * min(A_d / tau_a, 1) + 0.20 * min(G_t / tau_g, 1) + 0.30 * min(DeltaV / tau_v, 1)
  double computeBaselineSensorRisk({
    required double dynamicAccelerationMps2,
    required double gyroMagnitudeRadSec,
    required double speedVariationKmh,
  }) {
    final rAcc = math.min(
      math.max(0.0, dynamicAccelerationMps2) / thresholds.tauAccelMps2,
      1.0,
    );
    final rGyro = math.min(
      math.max(0.0, gyroMagnitudeRadSec) / thresholds.tauGyroRadSec,
      1.0,
    );
    final rSpeed = math.min(
      math.max(0.0, speedVariationKmh) / thresholds.tauSpeedVariationKmh,
      1.0,
    );
    return (thresholds.weightAcc * rAcc +
            thresholds.weightGyro * rGyro +
            thresholds.weightSpeed * rSpeed)
        .clamp(0.0, 1.0);
  }

  /// Pure paper-faithful decision-level fusion (70:30):
  /// R_total = 0.70 * R_vis + 0.30 * R_sens, SafetyScore = clamp(100 * (1 - R_total), 0, 100)
  ({double totalRisk, double safetyScore, RoadGuardSafetyCategory category})
      computeBaselineFusion({
    required double visualRisk,
    required double sensorRisk,
  }) {
    final total = (thresholds.weightVisual * visualRisk +
            thresholds.weightSensor * sensorRisk)
        .clamp(0.0, 1.0);
    final safety = (100.0 * (1.0 - total)).clamp(0.0, 100.0);
    return (
      totalRisk: total,
      safetyScore: safety,
      category: RoadGuardSafetyCategoryLabel.fromScore(safety),
    );
  }

  /// Evaluates both the exact RoadGuard baseline and ContextDrive 2.0's
  /// quality-aware sensor-vision fusion.
  RoadHazardAssessment evaluate({
    required List<TrackedRoadHazard> trackedHazards,
    required List<RoadHazardDetection> rawDetections,
    required SensorAnalyticsSnapshot sensorSnapshot,
    required double speedVariationKmh,
    double? currentSpeedKmh,
    double? gpsAccuracyMeters,
    bool gpsFresh = true,
    bool cameraFresh = true,
    TrackedRoadHazard? corroboratedHazard,
    bool adverseWeather = false,
  }) {
    // 1. Exact RoadGuard Baseline (Algorithm 1)
    final detectionsForBaseline = rawDetections.isNotEmpty
        ? rawDetections
        : trackedHazards
            .map((t) => RoadHazardDetection(
                  hazardClass: t.hazardClass,
                  confidence: t.confidence,
                  boundingBox: t.smoothedBox,
                  observedAt: t.lastSeen,
                ))
            .toList();

    final rVis = computeBaselineVisualRisk(detectionsForBaseline);
    final rSens = computeBaselineSensorRisk(
      dynamicAccelerationMps2: sensorSnapshot.dynamicAccelerationMps2,
      gyroMagnitudeRadSec: sensorSnapshot.gyroMagnitudeRadSec,
      speedVariationKmh: speedVariationKmh,
    );
    final baseline = computeBaselineFusion(visualRisk: rVis, sensorRisk: rSens);

    // 2. ContextDrive 2.0 Quality-Aware Sensor Fusion (Improvement 2)
    final confirmedTracks =
        trackedHazards.where((t) => t.isConfirmed || t.visibleFrames >= 1).toList();
    confirmedTracks.sort((a, b) {
      final sa = a.hazardClass.baselineSeverity * a.meanConfidence;
      final sb = b.hazardClass.baselineSeverity * b.meanConfidence;
      return sb.compareTo(sa);
    });
    final primary = confirmedTracks.isNotEmpty ? confirmedTracks.first : null;

    // Assess modality qualities independently
    final accQuality = !sensorSnapshot.isAccelFresh
        ? 0.0
        : (sensorSnapshot.calibrationState == MountCalibrationState.unreliable
            ? 0.35
            : sensorSnapshot.calibrationState == MountCalibrationState.uncalibrated
                ? 0.65
                : 1.0);
    final gyroQuality = !sensorSnapshot.isGyroFresh ? 0.0 : 1.0;
    final gpsQuality = !gpsFresh || currentSpeedKmh == null
        ? 0.0
        : (gpsAccuracyMeters != null && gpsAccuracyMeters > 20.0 ? 0.3 : 1.0);
    final visQuality = cameraFresh ? 1.0 : 0.0;

    // Suppress sensor false alarms when ego vehicle is stationary (< 3 km/h)
    final isStationary = currentSpeedKmh != null && currentSpeedKmh < 3.0;
    final effectiveDynamicAcc = isStationary
        ? (sensorSnapshot.dynamicAccelerationMps2 * 0.25)
        : sensorSnapshot.dynamicAccelerationMps2;
    final effectiveGyro = isStationary
        ? (sensorSnapshot.gyroMagnitudeRadSec * 0.2)
        : sensorSnapshot.gyroMagnitudeRadSec;
    final effectiveDeltaV = isStationary ? 0.0 : speedVariationKmh;

    // Adaptive quality-weighted sensor fusion (missing sensors reduce weight rather than reporting 0 risk)
    final wAcc = thresholds.weightAcc * accQuality;
    final wGyro = thresholds.weightGyro * gyroQuality;
    final wSpeed = thresholds.weightSpeed * gpsQuality;
    final totalSensorWeight = wAcc + wGyro + wSpeed;

    final rAccQ = math.min(effectiveDynamicAcc / thresholds.tauAccelMps2, 1.0);
    final rGyroQ = math.min(effectiveGyro / thresholds.tauGyroRadSec, 1.0);
    final rSpeedQ = math.min(effectiveDeltaV / thresholds.tauSpeedVariationKmh, 1.0);

    final double qualityWeightedSensorRisk = totalSensorWeight > 0.05
        ? ((wAcc * rAccQ + wGyro * rGyroQ + wSpeed * rSpeedQ) / totalSensorWeight)
            .clamp(0.0, 1.0)
        : 0.0;

    // Improved visual road risk considers persistence, visual proximity, ego speed, and adverse weather
    double improvedVisRisk = 0.0;
    if (primary != null && cameraFresh) {
      final baseVis = math.min(
        (primary.hazardClass.baselineSeverity * primary.meanConfidence) /
            thresholds.maxSeverity,
        1.0,
      );
      final persistenceBoost = primary.isConfirmed ? 1.08 : 0.78;
      final proximityBoost = primary.isVisuallyClose ? 1.12 : 1.0;
      final speedScale = currentSpeedKmh == null
          ? 1.0
          : currentSpeedKmh >= 50.0
              ? 1.22
              : currentSpeedKmh >= 30.0
                  ? 1.08
                  : 0.92;
      final weatherScale = adverseWeather ? 1.10 : 1.0;
      improvedVisRisk = (baseVis *
              persistenceBoost *
              proximityBoost *
              speedScale *
              weatherScale)
          .clamp(0.0, 1.0);
    }

    // Quality-aware fusion between visual hazard and motion evidence
    final double improvedRisk;
    if (primary != null && improvedVisRisk > 0) {
      final sensorBlend = 0.25 * (totalSensorWeight / 1.0).clamp(0.0, 1.0);
      final visBlend = 1.0 - sensorBlend;
      var fused = visBlend * improvedVisRisk + sensorBlend * qualityWeightedSensorRisk;
      if (corroboratedHazard != null || sensorSnapshot.bumpDetected) {
        fused = math.max(fused, (improvedVisRisk * 1.15).clamp(0.0, 1.0));
      }
      improvedRisk = fused.clamp(0.0, 1.0);
    } else if (totalSensorWeight > 0.05) {
      // Sensor-only motion anomaly cannot prove a pothole, so cap its visual road-damage claim
      improvedRisk = (qualityWeightedSensorRisk * 0.65).clamp(0.0, 0.75);
    } else {
      improvedRisk = 0.0;
    }

    final improvedSafety = (100.0 * (1.0 - improvedRisk)).clamp(0.0, 100.0);

    // Modality confidence
    final modalityConfidence = (0.55 * visQuality +
            0.25 * accQuality +
            0.10 * gyroQuality +
            0.10 * gpsQuality)
        .clamp(0.0, 1.0);

    final sensorQualityIssues = <String>[];
    if (!cameraFresh) sensorQualityIssues.add('Road perception unavailable or stale');
    if (!sensorSnapshot.isAccelFresh) sensorQualityIssues.add('Accelerometer unavailable');
    if (!sensorSnapshot.isGyroFresh) sensorQualityIssues.add('Gyroscope unavailable');
    if (sensorSnapshot.calibrationState == MountCalibrationState.unreliable) {
      sensorQualityIssues.add('Phone mount shifted / calibration unreliable');
    } else if (sensorSnapshot.calibrationState == MountCalibrationState.uncalibrated) {
      sensorQualityIssues.add('Mount uncalibrated (magnitude-only IMU)');
    }
    if (!gpsFresh || currentSpeedKmh == null) {
      sensorQualityIssues.add('GPS speed missing');
    }

    final riskLevel = _mapRiskLevel(
      improvedRisk: improvedRisk,
      primary: primary,
      currentSpeedKmh: currentSpeedKmh,
      bumpDetected: sensorSnapshot.bumpDetected,
    );

    final evidence = <String>[];
    if (primary != null) {
      evidence.add(
        '${primary.hazardClass.displayName} (${(primary.meanConfidence * 100).toStringAsFixed(0)}% conf, ${primary.visibleFrames} frames)',
      );
    }
    if (sensorSnapshot.bumpDetected) {
      evidence.add(
        'Impact spike ${sensorSnapshot.dynamicAccelerationMps2.toStringAsFixed(1)} m/s²',
      );
    }
    if (corroboratedHazard != null) {
      evidence.add(
        'Post-encounter sensor corroboration for ${corroboratedHazard.hazardClass.displayName}',
      );
    }
    if (sensorSnapshot.turningContext == TurningContext.sharpManeuver) {
      evidence.add(
        'Sharp rotational maneuver (${sensorSnapshot.gyroMagnitudeRadSec.toStringAsFixed(2)} rad/s)',
      );
    }

    final messages = _buildMessages(
      primary: primary,
      corroborated: corroboratedHazard,
      sensorSnapshot: sensorSnapshot,
      currentSpeedKmh: currentSpeedKmh,
      adverseWeather: adverseWeather,
      cameraFresh: cameraFresh,
    );

    AlertExplanation? conditionExplanation;
    if (primary != null && !primary.hazardClass.isAcuteShockHazard) {
      final clsLabel = switch (primary.hazardClass) {
        RoadHazardClass.longitudinalCrack => 'Longitudinal crack',
        RoadHazardClass.transverseCrack => 'Transverse crack',
        RoadHazardClass.alligatorCrack => 'Alligator crack',
        RoadHazardClass.pothole => 'Pothole',
        RoadHazardClass.speedBreaker => 'Speed breaker',
      };
      final cx = primary.smoothedBox.center.dx;
      final dir = cx < 0.28
          ? 'front-left'
          : (cx > 0.72 ? 'front-right' : 'ahead');
      conditionExplanation = AlertExplanation.passiveRoadCondition(
        sentenceCaseClass: clsLabel,
        direction: dir,
        trackedDuration: primary.lastSeen.isAfter(primary.firstSeen)
            ? primary.lastSeen.difference(primary.firstSeen)
            : null,
        detectionConfidence: primary.confidenceHistory.isNotEmpty
            ? primary.meanConfidence.clamp(0.0, 1.0)
            : primary.confidence.clamp(0.0, 1.0),
      );
    }

    return RoadHazardAssessment(
      baselineVisualRisk: rVis,
      baselineSensorRisk: rSens,
      baselineTotalRisk: baseline.totalRisk,
      baselineSafetyScore: baseline.safetyScore,
      baselineCategory: baseline.category,
      improvedRoadRisk: improvedRisk,
      improvedSafetyScore: improvedSafety,
      fusionConfidence: modalityConfidence,
      roadRiskLevel: riskLevel,
      activeHazards: confirmedTracks,
      primaryHazard: primary,
      corroboratedHazard: corroboratedHazard,
      summaryMessage: messages.summary,
      recommendation: messages.recommendation,
      evidenceReasons: evidence,
      sensorQualityNote:
          sensorQualityIssues.isEmpty ? null : sensorQualityIssues.join(' · '),
      conditionExplanation: conditionExplanation,
    );
  }

  RiskLevel _mapRiskLevel({
    required double improvedRisk,
    required TrackedRoadHazard? primary,
    required double? currentSpeedKmh,
    required bool bumpDetected,
  }) {
    if (primary != null &&
        primary.hazardClass.isAcuteShockHazard &&
        primary.isConfirmed) {
      if ((currentSpeedKmh != null && currentSpeedKmh >= 50.0 && primary.isVisuallyClose) ||
          (improvedRisk >= 0.78 && bumpDetected)) {
        return RiskLevel.critical;
      }
      if (improvedRisk >= 0.55 || (currentSpeedKmh != null && currentSpeedKmh >= 40.0)) {
        return RiskLevel.high;
      }
      return RiskLevel.moderate;
    }

    if (improvedRisk >= 0.72) return RiskLevel.high;
    if (improvedRisk >= 0.35 || primary != null || bumpDetected) {
      return RiskLevel.moderate;
    }
    return RiskLevel.low;
  }

  ({String summary, String recommendation}) _buildMessages({
    required TrackedRoadHazard? primary,
    required TrackedRoadHazard? corroborated,
    required SensorAnalyticsSnapshot sensorSnapshot,
    required double? currentSpeedKmh,
    required bool adverseWeather,
    bool cameraFresh = true,
  }) {
    if (primary != null) {
      final cls = primary.hazardClass;
      final confPct = (primary.meanConfidence * 100).toStringAsFixed(0);
      final highSpeed = currentSpeedKmh != null && currentSpeedKmh >= 45.0;

      if (cls == RoadHazardClass.speedBreaker) {
        return (
          summary: 'Speed breaker detected ahead ($confPct% conf).',
          recommendation: highSpeed
              ? 'Speed breaker ahead at ${currentSpeedKmh.toStringAsFixed(0)} km/h. Slow down immediately.'
              : 'Speed breaker ahead. Slow down.',
        );
      }
      if (cls == RoadHazardClass.pothole) {
        final impactSuffix =
            (corroborated != null || sensorSnapshot.bumpDetected)
                ? ' Impact detected.'
                : '';
        return (
          summary: 'Pothole detected ahead ($confPct% conf).$impactSuffix',
          recommendation: (highSpeed || adverseWeather)
              ? 'Pothole ahead under current speed/conditions. Reduce speed cautiously.'
              : 'Pothole detected ahead. Reduce speed cautiously.',
        );
      }
      return (
        summary: '${cls.displayName} detected on road surface ($confPct% conf).',
        recommendation:
            'Road condition warning. ${cls.displayName} detected; maintain steady steering.',
      );
    }

    if (corroborated != null) {
      return (
        summary:
            'Road impact corroborated ${corroborated.hazardClass.displayName} just passed.',
        recommendation:
            'Rough road segment recorded. Maintain reduced speed on damaged surface.',
      );
    }

    if (sensorSnapshot.bumpDetected) {
      return (
        summary:
            'Sudden road bump or impact detected (${sensorSnapshot.dynamicAccelerationMps2.toStringAsFixed(1)} m/s²).',
        recommendation: 'Road surface bump detected. Check speed and steering control.',
      );
    }

    if (sensorSnapshot.turningContext == TurningContext.sharpManeuver) {
      return (
        summary: 'Sharp rotational maneuver detected by gyroscope.',
        recommendation: 'Reduce speed during sharp turns to maintain vehicle stability.',
      );
    }

    if (!cameraFresh) {
      return (
        summary: 'Road-surface perception unavailable or stale; road status unverified.',
        recommendation: 'Drive smoothly; automated road-surface scanning is unavailable.',
      );
    }

    return (
      summary: 'No active road-surface hazards detected.',
      recommendation: 'Continue driving smoothly.',
    );
  }
}
