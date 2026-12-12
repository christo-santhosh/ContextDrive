import '../models/context_vector.dart';
import '../models/road_hazard.dart';
import '../services/imu_service.dart';
import 'roadguard_risk_engine.dart';
import 'temporal_risk_memory.dart';

export '../models/alert_explanation.dart';

/// Deterministic, template-based alert explanation layer inspired by TempoRisk
/// Section 3.4 ("Lightweight Local Explanation").
///
/// Generates consistent visual and spoken messages exclusively from verified
/// tracking, TempoRisk, RoadGuard, motion, and environmental state without any
/// LLM or uncalibrated physical-unit claims (`px/s`, `m/s`, TTC, or collision
/// probability).
class AlertExplanationGenerator {
  const AlertExplanationGenerator._();

  static String normalizeVehicleClass(String? rawClass) {
    final norm = (rawClass ?? '').trim().toLowerCase().replaceAll('_', ' ');
    return switch (norm) {
      'truck' => 'Truck',
      'bus' => 'Bus',
      'motorcycle' || 'motorbike' => 'Motorcycle',
      'person' || 'pedestrian' => 'Pedestrian',
      'bicycle' || 'cyclist' => 'Cyclist',
      'car' => 'Car',
      'road vehicle' || 'vehicle' || '' => 'Vehicle',
      _ => '${norm[0].toUpperCase()}${norm.substring(1)}',
    };
  }

  static String sentenceCaseHazard(RoadHazardClass hazardClass) => switch (hazardClass) {
        RoadHazardClass.pothole => 'Pothole',
        RoadHazardClass.speedBreaker => 'Speed breaker',
        RoadHazardClass.longitudinalCrack => 'Longitudinal crack',
        RoadHazardClass.transverseCrack => 'Transverse crack',
        RoadHazardClass.alligatorCrack => 'Alligator crack',
      };

  static String cameraDirectionFromBearing(double? bearing) {
    if (bearing == null || bearing.isNaN) return '';
    if (bearing.abs() > 0.34) {
      return bearing < 0
          ? 'left side of the camera view'
          : 'right side of the camera view';
    }
    if (bearing < -0.14) return 'front-left';
    if (bearing > 0.14) return 'front-right';
    return 'ahead';
  }

  static String cameraDirectionFromBoxX(double? centerX) {
    if (centerX == null || centerX.isNaN) return 'ahead';
    if (centerX < 0.28) return 'front-left';
    if (centerX > 0.72) return 'front-right';
    return 'ahead';
  }

  static String _directionFromStructuredLabel(String? rawDir) {
    final norm = (rawDir ?? '').trim().toLowerCase();
    return switch (norm) {
      'front' || 'ahead' => 'ahead',
      'front-left' => 'front-left',
      'front-right' => 'front-right',
      'side' => 'side of the camera view',
      _ => '',
    };
  }

  static String _approachTrend({
    TemporalEntityState? entity,
    TemporalInteractionState? interaction,
    StructuredTrafficExplanation? structured,
    bool fallbackClosing = false,
  }) {
    if (interaction != null &&
        (interaction.closureRateHistory.isNotEmpty ||
            interaction.areaGrowthHistory.isNotEmpty)) {
      final normPerSec = interaction.meanClosureRate * 10.0;
      final areaGrowth = interaction.meanAreaGrowth;
      if (normPerSec >= 0.12 || areaGrowth >= 0.05) {
        return 'closing rapidly';
      }
      if (normPerSec >= 0.04 || areaGrowth >= 0.02) {
        return 'closing steadily';
      }
      if (entity?.status == EntityInteractionStatus.approaching ||
          interaction.meanClosureRate > 0.002) {
        return 'closing slowly';
      }
      return 'tracked in camera view';
    }

    if (structured != null && structured.rateCategory.isNotEmpty) {
      final raw = structured.rateCategory.trim().toLowerCase();
      if (raw == 'rapidly') return 'closing rapidly';
      if (raw == 'at moderate speed' || raw == 'steadily') {
        return 'closing steadily';
      }
      if (raw == 'slowly') return 'closing slowly';
      return 'closing $raw';
    }

    return fallbackClosing ? 'closing in' : 'tracked in camera view';
  }

  static bool _isSideViewDirection(String direction) =>
      direction.contains('side of');

  static String _severitySpeechPrefix(RiskLevel level) => switch (level) {
        RiskLevel.critical => 'Critical risk. ',
        RiskLevel.high => 'High risk. ',
        RiskLevel.moderate => '',
        RiskLevel.low => '',
      };

  static AlertExplanation forTrafficCandidate({
    required RiskLevel level,
    TemporalEntityState? entity,
    TemporalInteractionState? interaction,
    StructuredTrafficExplanation? structured,
    String? fallbackWhat,
    String? fallbackAction,
    bool poorVisibility = false,
    bool fallbackClosing = true,
  }) {
    final hasTempoFields = entity != null || structured != null;
    final cls = entity != null
        ? normalizeVehicleClass(entity.objectClass)
        : (structured != null
            ? normalizeVehicleClass(structured.objectClass)
            : 'Vehicle');
    final isVru = cls == 'Pedestrian' || cls == 'Cyclist';

    final String direction;
    if (interaction != null && interaction.bearingHistory.isNotEmpty) {
      direction = cameraDirectionFromBearing(interaction.latestBearing);
    } else if (structured != null) {
      direction = _directionFromStructuredLabel(structured.direction);
    } else {
      direction = '';
    }

    final approach = _approachTrend(
      entity: entity,
      interaction: interaction,
      structured: structured,
      fallbackClosing: fallbackClosing,
    );

    Duration? trackedDuration;
    if (entity != null && entity.lastSeen.isAfter(entity.firstSeen)) {
      trackedDuration = entity.lastSeen.difference(entity.firstSeen);
    } else if (structured != null && structured.durationSeconds > 0.0) {
      trackedDuration =
          Duration(milliseconds: (structured.durationSeconds * 1000).round());
    }

    final double? confidence = entity != null && entity.confidenceHistory.isNotEmpty
        ? entity.meanConfidence.clamp(0.0, 1.0)
        : structured?.meanConfidence.clamp(0.0, 1.0);

    final action = (fallbackAction != null && fallbackAction.trim().isNotEmpty)
        ? fallbackAction.trim()
        : (isVru
            ? 'Yield immediately and allow extra clearance for pedestrian or cyclist.'
            : (level == RiskLevel.critical || approach == 'closing rapidly'
                ? (poorVisibility
                    ? 'Poor visibility ahead. Increase following distance and prepare to brake.'
                    : 'Increase following distance and prepare to brake.')
                : 'Monitor the road ahead and maintain a safe following distance.'));

    final String coreSentence;
    if (!hasTempoFields && fallbackWhat != null && fallbackWhat.trim().isNotEmpty) {
      coreSentence = fallbackWhat.trim();
    } else if (_isSideViewDirection(direction)) {
      coreSentence = '$cls $approach from the $direction.';
    } else if (direction.isNotEmpty) {
      coreSentence = '$cls $direction $approach.';
    } else {
      coreSentence = '$cls $approach.';
    }

    final durationSuffix =
        (trackedDuration?.inMilliseconds ?? 0) >= 100
            ? ' Tracked for ${(trackedDuration!.inMilliseconds / 1000.0).toStringAsFixed(1)} seconds.'
            : '';

    final visualMessage = '$coreSentence$durationSuffix';
    final audioMessage = level == RiskLevel.low
        ? ''
        : '${_severitySpeechPrefix(level)}$coreSentence $action';

    final title = isVru ? '$cls Ahead' : '$cls Approaching';

    return AlertExplanation(
      level: level,
      domain: 'traffic',
      hazardClass: cls,
      title: title,
      direction: direction,
      approachDescription: approach,
      trackedDuration: trackedDuration,
      detectionConfidence: confidence,
      visualMessage: visualMessage,
      audioMessage: audioMessage,
      recommendedAction: action,
      isPassive: level == RiskLevel.low,
    );
  }

  /// Structured explanation for an active acute road hazard (`Pothole`,
  /// `Speed Breaker`, impact corroboration, or sensor-detected road bump).
  static AlertExplanation forRoadHazardCandidate({
    required RiskLevel level,
    required RoadHazardAssessment assessment,
    String? fallbackAction,
  }) {
    final primary = assessment.primaryHazard;
    final corroborated = assessment.corroboratedHazard;

    if (primary != null) {
      final cls = primary.hazardClass;
      final clsName = sentenceCaseHazard(cls);
      final direction = cameraDirectionFromBoxX(primary.smoothedBox.center.dx);
      final duration = primary.lastSeen.isAfter(primary.firstSeen)
          ? primary.lastSeen.difference(primary.firstSeen)
          : null;
      final conf = primary.confidenceHistory.isNotEmpty
          ? primary.meanConfidence.clamp(0.0, 1.0)
          : primary.confidence.clamp(0.0, 1.0);

      // Passive cracks must remain passive even if evaluated here directly.
      if (!cls.isAcuteShockHazard) {
        return forRoadConditionObservation(primary);
      }

      if (cls == RoadHazardClass.pothole) {
        final hasImpact = corroborated != null ||
            primary.corroboratedByImpact ||
            assessment.evidenceReasons.any((e) => e.toLowerCase().contains('impact'));
        final visualCore = 'Pothole detected $direction.';
        final visualMessage =
            hasImpact ? '$visualCore Impact detected.' : visualCore;
        const action = 'Reduce speed and avoid sudden manoeuvres.';
        final audioMessage = level == RiskLevel.low
            ? ''
            : '$visualCore $action';
        return AlertExplanation(
          level: level,
          domain: 'road',
          hazardClass: clsName,
          title: 'Pothole Detected',
          direction: direction,
          approachDescription: 'on road surface',
          trackedDuration: duration,
          detectionConfidence: conf,
          visualMessage: visualMessage,
          audioMessage: audioMessage,
          recommendedAction: action,
          isPassive: false,
        );
      }

      // Speed breaker
      final visualCore = 'Speed breaker detected $direction.';
      const action = 'Reduce speed.';
      final audioMessage =
          level == RiskLevel.low ? '' : '$visualCore $action';
      return AlertExplanation(
        level: level,
        domain: 'road',
        hazardClass: clsName,
        title: 'Speed Breaker Ahead',
        direction: direction,
        approachDescription: 'on road surface',
        trackedDuration: duration,
        detectionConfidence: conf,
        visualMessage: visualCore,
        audioMessage: audioMessage,
        recommendedAction: action,
        isPassive: false,
      );
    }

    if (corroborated != null) {
      final clsName = sentenceCaseHazard(corroborated.hazardClass);
      const visual = 'Road impact detected after surface hazard.';
      const action = 'Maintain reduced speed on damaged surface.';
      return AlertExplanation(
        level: level,
        domain: 'road',
        hazardClass: clsName,
        title: 'Road Impact Corroborated',
        direction: '',
        approachDescription: 'corroborated by impact',
        trackedDuration: corroborated.lastSeen.isAfter(corroborated.firstSeen)
            ? corroborated.lastSeen.difference(corroborated.firstSeen)
            : null,
        detectionConfidence: corroborated.confidenceHistory.isNotEmpty
            ? corroborated.meanConfidence.clamp(0.0, 1.0)
            : null,
        visualMessage: visual,
        audioMessage: level == RiskLevel.low ? '' : '$visual $action',
        recommendedAction: action,
        isPassive: false,
      );
    }

    const visual = 'Sudden road bump or impact detected.';
    final action = (fallbackAction != null && fallbackAction.trim().isNotEmpty)
        ? fallbackAction.trim()
        : 'Check speed and steering control.';
    return AlertExplanation(
      level: level,
      domain: 'road',
      hazardClass: 'Road Bump',
      title: 'Road Bump Detected',
      direction: '',
      approachDescription: 'sensor impact event',
      trackedDuration: null,
      detectionConfidence: null,
      visualMessage: visual,
      audioMessage: level == RiskLevel.low ? '' : '$visual $action',
      recommendedAction: action,
      isPassive: false,
    );
  }

  /// Structured explanation for passive road-condition logging and dashboard
  /// cards (e.g., longitudinal, transverse, and alligator cracks).
  /// Never emits TTS audio or enters the interruptive RiskAssessment pipeline.
  static AlertExplanation forRoadConditionObservation(
    TrackedRoadHazard hazard,
  ) {
    final clsName = sentenceCaseHazard(hazard.hazardClass);
    final duration = hazard.lastSeen.isAfter(hazard.firstSeen)
        ? hazard.lastSeen.difference(hazard.firstSeen)
        : null;
    final conf = hazard.confidenceHistory.isNotEmpty
        ? hazard.meanConfidence.clamp(0.0, 1.0)
        : hazard.confidence.clamp(0.0, 1.0);
    final direction = cameraDirectionFromBoxX(hazard.smoothedBox.center.dx);
    return AlertExplanation.passiveRoadCondition(
      sentenceCaseClass: clsName,
      direction: direction,
      trackedDuration: duration,
      detectionConfidence: conf,
    );
  }

  static AlertExplanation forMotionCandidate({
    required RiskLevel level,
    required MotionClassification motion,
    required String title,
    required String whatHappened,
    required String recommendedAction,
    SensorAnalyticsSnapshot? sensor,
  }) {
    final String hazardClass;
    if (motion == MotionClassification.hardBraking) {
      hazardClass = 'Hard Braking';
    } else if (motion == MotionClassification.rapidAcceleration) {
      hazardClass = 'Rapid Acceleration';
    } else if (sensor?.turningContext == TurningContext.sharpManeuver) {
      hazardClass = 'Sharp Turning';
    } else {
      hazardClass = title;
    }

    final action = recommendedAction.trim();
    final visual = whatHappened.trim();
    final audio = level == RiskLevel.low
        ? ''
        : '${_severitySpeechPrefix(level)}$visual $action'.trim();

    return AlertExplanation(
      level: level,
      domain: 'motion',
      hazardClass: hazardClass,
      title: title,
      direction: '',
      approachDescription: 'vehicle motion event',
      trackedDuration: null,
      detectionConfidence: null,
      visualMessage: visual,
      audioMessage: audio,
      recommendedAction: action,
      isPassive: false,
    );
  }

  static AlertExplanation forEnvironmentCandidate({
    required RiskLevel level,
    required String title,
    required String hazardClass,
    required String whatHappened,
    required String recommendedAction,
  }) {
    final visual = whatHappened.trim();
    final action = recommendedAction.trim();
    final audio = level == RiskLevel.low
        ? ''
        : '${_severitySpeechPrefix(level)}$visual $action'.trim();

    return AlertExplanation(
      level: level,
      domain: 'environment',
      hazardClass: hazardClass,
      title: title,
      direction: '',
      approachDescription: 'environmental or speed context',
      trackedDuration: null,
      detectionConfidence: null,
      visualMessage: visual,
      audioMessage: audio,
      recommendedAction: action,
      isPassive: false,
    );
  }

  static AlertExplanation forLowRisk({
    required bool limited,
    required String whatHappened,
    required String recommendedAction,
    bool isStale = false,
  }) {
    return AlertExplanation(
      level: RiskLevel.low,
      domain: isStale ? 'system' : 'environment',
      hazardClass: isStale ? 'Stale Data' : 'Monitoring',
      title: isStale
          ? 'Simulation Paused'
          : (limited ? 'Limited Context' : 'Normal Monitoring'),
      direction: '',
      approachDescription: '',
      trackedDuration: null,
      detectionConfidence: null,
      visualMessage: whatHappened.trim(),
      audioMessage: '',
      recommendedAction: recommendedAction.trim(),
      isPassive: true,
    );
  }
}
