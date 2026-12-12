import '../managers/overspeed_monitor.dart';
import '../models/context_vector.dart';
import '../models/road_hazard.dart';
import '../services/imu_service.dart';
import 'alert_explanation_generator.dart';
import 'roadguard_risk_engine.dart';
import 'temporal_risk_memory.dart';

class _Candidate {
  const _Candidate({
    required this.severity,
    required this.domain,
    required this.name,
    required this.what,
    required this.why,
    required this.action,
    required this.evidence,
    this.title,
    this.hazardClass,
    this.tempoEntity,
    this.tempoInteraction,
    this.tempoStructured,
    this.roadAssessment,
  });

  final RiskLevel severity;
  final String domain; // 'traffic', 'road', 'motion', 'environment'
  final String name;
  final String what;
  final String why;
  final String action;
  final List<String> evidence;
  final String? title;
  final String? hazardClass;
  final TemporalEntityState? tempoEntity;
  final TemporalInteractionState? tempoInteraction;
  final StructuredTrafficExplanation? tempoStructured;
  final RoadHazardAssessment? roadAssessment;
}

/// Unified deterministic explainable risk engine combining:
/// 1. Existing ContextDrive v5.1 kinematics, speeding & visual proximity rules
/// 2. TempoRisk temporal entity/interaction/scene memory & structured explanations
/// 3. RoadGuard 5-class pavement hazard & sensor-vision safety scoring
/// 4. Context-dependent cross-domain escalation
class RiskEngine {
  RiskAssessment assessRisk(ContextVector context) {
    final quality = <String>[];
    final modifiers = <String>[];
    final advisories = <String>[];
    final candidates = <_Candidate>[];
    final hasSpeed = context.currentSpeed != null;

    if (!context.telemetryFresh) quality.add('Telemetry is stale or disconnected');
    if (!context.visualDataFresh) quality.add('Camera perception stale or unavailable');
    if (context.roadAvailability == PerceptionAvailability.initializing) {
      quality.add('Road perception initializing');
    } else if (context.roadAvailability == PerceptionAvailability.unavailable) {
      quality.add('Road hazard model unavailable');
    } else if (!context.roadDataFresh ||
        context.roadAvailability == PerceptionAvailability.stale) {
      quality.add('Road perception stale');
    }
    if (hasSpeed) {
      quality.add('Speed current');
      modifiers.add('Speed ${context.currentSpeed!.toStringAsFixed(0)} km/h');
    } else {
      quality.add(context.speedQualityReason ?? 'Speed unavailable');
    }
    if (context.isWeatherAvailable) {
      quality.add('Weather current');
    } else {
      quality.add(context.weatherQualityReason ?? 'Weather unavailable');
    }
    if (context.daylightCondition == DaylightCondition.unknown) {
      quality.add(context.timeQualityReason ?? 'Time-of-day context unavailable');
    }
    if (context.roadHazard?.sensorQualityNote != null) {
      quality.add(context.roadHazard!.sensorQualityNote!);
    }

    final poorVisibility = context.visibilityAssessment == VisibilityAssessment.poor;
    final adverse = poorVisibility ||
        context.isRaining ||
        context.daylightCondition == DaylightCondition.night;

    switch (context.weatherCategory) {
      case WeatherCategory.rain:
        modifiers.add('Rain reported for the current area');
        advisories.add(
            'Rain is reported for the current area. Wet-road grip may be reduced; drive smoothly and allow more stopping distance.');
        break;
      case WeatherCategory.heavyRain:
        modifiers.add('Heavy rain reported for the current area');
        advisories.add(
            'Heavy rain or poor visibility is indicated. Reduce speed and increase following distance. If the journey is not essential, consider delaying travel until conditions improve.');
        break;
      case WeatherCategory.fog:
        modifiers.add('Fog or poor visibility reported');
        advisories.add('Poor visibility is reported. Reduce speed and increase following distance.');
        break;
      case WeatherCategory.clear:
      case WeatherCategory.unknown:
        break;
    }
    if (context.daylightCondition == DaylightCondition.night) {
      modifiers.add('Night conditions');
      advisories.add(
          'Night driving conditions. Visibility can be reduced; reduce speed as needed and leave additional following distance.');
    } else if (context.daylightCondition == DaylightCondition.dawnDusk) {
      modifiers.add('Dawn/dusk conditions');
      advisories.add(
          'Dawn or dusk conditions can reduce contrast. Drive at a speed appropriate for visibility.');
    }
    if (context.visibilityAssessment == VisibilityAssessment.unknown) {
      modifiers.add('Visibility conditions unknown');
    }

    // -------------------------------------------------------------------------
    // 1. Existing ContextDrive Traffic / Kinematics / Environment Rules
    // -------------------------------------------------------------------------
    final totalTrafficActors = context.nearbyVehicles + context.nearbyVrus;
    final veryNear = totalTrafficActors > 0 &&
        context.closestVehicleDistance <= RiskThresholds.veryNearVisualProxy;
    final near = totalTrafficActors > 0 &&
        context.closestVehicleDistance <= RiskThresholds.nearVisualProxy;
    final tempo = context.tempoRisk;
    final tempoActiveInCd2 = context.evaluationMode == EvaluationMode.contextDrive2 &&
        tempo != null &&
        (tempo.entities.isNotEmpty || tempo.highestRiskEntity != null);
    final excess = hasSpeed && context.currentSpeedLimit != null
        ? context.currentSpeed! - context.currentSpeedLimit!
        : null;
    final band = context.persistentOverspeedBand;
    final bool speeding;
    final bool significantSpeeding;
    if (band != null) {
      speeding = band != OverspeedBand.none;
      significantSpeeding =
          band == OverspeedBand.warning || band == OverspeedBand.critical;
    } else {
      speeding = excess != null && excess > RiskThresholds.speedLimitModerateExcessKmh;
      significantSpeeding =
          excess != null && excess > RiskThresholds.speedLimitHighExcessKmh;
    }

    if (veryNear &&
        context.isClosingIn &&
        context.motion == MotionClassification.hardBraking &&
        adverse) {
      candidates.add(const _Candidate(
        severity: RiskLevel.critical,
        domain: 'traffic',
        name: 'Close closing vehicle during hard braking in adverse conditions',
        title: 'Critical Traffic Braking',
        what: 'Strong deceleration was detected while a visually very close vehicle was closing in under adverse conditions.',
        why: 'The forward visual buffer is reducing while braking and visibility or weather conditions may reduce the available margin.',
        action: 'Focus on the road ahead, brake smoothly if safe, and increase following distance.',
        evidence: [
          'Hard braking',
          'Very close tracked vehicle',
          'Closing visual track',
          'Adverse environmental context',
        ],
      ));
    }
    if (!tempoActiveInCd2 && veryNear && context.isClosingIn) {
      candidates.add(const _Candidate(
        severity: RiskLevel.high,
        domain: 'traffic',
        name: 'Rapid optical approach at close range',
        title: 'Close Vehicle Approaching',
        what: 'A visually very close tracked vehicle is growing in view.',
        why: 'The forward visual buffer appears minimal and is reducing.',
        action: 'Increase following distance immediately when safe.',
        evidence: [
          'Very close tracked vehicle',
          'Bounding-area growth indicates closing',
        ],
      ));
    }
    if (context.motion == MotionClassification.hardBraking) {
      candidates.add(_Candidate(
        severity: near ? RiskLevel.high : RiskLevel.moderate,
        domain: 'motion',
        name: near ? 'Hard braking near tracked traffic' : 'Hard braking',
        title: near ? 'Hard Braking Near Traffic' : 'Hard Braking',
        what: near
            ? 'Strong deceleration was detected while a tracked vehicle is visually close.'
            : 'Strong deceleration was detected.',
        why: near
            ? 'Abrupt braking with limited visual headway reduces the available traffic margin.'
            : 'Strong deceleration can reduce vehicle stability and indicates a sudden change in driving conditions.',
        action: near
            ? 'Maintain control, reassess traffic ahead, and increase clearance when safe.'
            : 'Maintain control and reassess the traffic ahead.',
        evidence: [
          'Signed longitudinal acceleration ${context.longitudinalAcceleration?.toStringAsFixed(1) ?? 'available'} m/s²',
          if (near) 'Tracked vehicle within visual proximity threshold',
        ],
      ));
    }
    if (context.motion == MotionClassification.rapidAcceleration) {
      final elevated = speeding || poorVisibility;
      candidates.add(_Candidate(
        severity: elevated ? RiskLevel.high : RiskLevel.moderate,
        domain: 'motion',
        name: elevated
            ? 'Rapid acceleration with speed or visibility context'
            : 'Rapid acceleration',
        title: 'Rapid Acceleration',
        what:
            'Strong forward acceleration was detected${speeding ? ' while above the configured speed limit' : poorVisibility ? ' under poor visibility' : ''}.',
        why: elevated
            ? 'Rapid acceleration combined with speed or visibility context reduces the available response margin.'
            : 'Strong acceleration can quickly increase speed and reduce the time available to respond.',
        action: elevated
            ? 'Ease off the throttle, check your speed, and leave additional space.'
            : 'Apply smoother throttle input and check your speed against the applicable limit.',
        evidence: [
          'Signed longitudinal acceleration ${context.longitudinalAcceleration?.toStringAsFixed(1) ?? 'available'} m/s²',
          if (speeding) 'Speed exceeds configured speed limit',
          if (poorVisibility) 'Poor visibility context active',
        ],
      ));
    }
    if (!tempoActiveInCd2 && context.isVisualApproachDeveloping) {
      candidates.add(_Candidate(
        severity: RiskLevel.moderate,
        domain: 'traffic',
        name: 'Tracked vehicle is closing in',
        what: 'A tracked vehicle is closing in.',
        why: 'The visible space to the vehicle ahead is reducing.',
        action: 'Monitor the road ahead and increase following distance.',
        evidence: [
          'Consistent bounding-box growth across fresh frames',
          if (context.closestVehicleArea != null)
            'Visual area ${context.closestVehicleArea!.toStringAsFixed(3)}',
          if (context.visualGrowthPerSecond != null)
            'Growth ${context.visualGrowthPerSecond!.toStringAsFixed(2)} per second',
        ],
      ));
    }
    if (!tempoActiveInCd2 && near && context.isClosingIn) {
      candidates.add(_Candidate(
        severity: adverse ? RiskLevel.high : RiskLevel.moderate,
        domain: 'traffic',
        name: adverse
            ? 'Closing vehicle in adverse conditions'
            : 'Tracked vehicle closing in',
        what: 'A visually close tracked vehicle is growing in view.',
        why: adverse
            ? 'The forward visual buffer is reducing while weather, darkness, or visibility may reduce the available margin.'
            : 'The forward visual headway appears to be diminishing.',
        action: 'Monitor the road ahead and increase following distance.',
        evidence: [
          'Tracked vehicle within visual proximity threshold',
          'Bounding-area growth indicates closing',
        ],
      ));
    } else if (!tempoActiveInCd2 && veryNear) {
      candidates.add(const _Candidate(
        severity: RiskLevel.moderate,
        domain: 'traffic',
        name: 'Very close tracked vehicle',
        what: 'A detected vehicle exceeds the configured visual-proximity threshold.',
        why: 'The current visual headway appears compact.',
        action: 'Increase following distance when safe.',
        evidence: ['Tracked vehicle within very-close visual proximity threshold'],
      ));
    }
    if (hasSpeed &&
        poorVisibility &&
        context.currentSpeed! > RiskThresholds.highSpeedPoorVisibilityKmh) {
      candidates.add(const _Candidate(
        severity: RiskLevel.moderate,
        domain: 'environment',
        name: 'High speed in poor visibility',
        title: 'Poor Visibility Speed',
        hazardClass: 'Poor Visibility',
        what: 'Speed exceeds 80 km/h while poor visibility is indicated.',
        why: 'Reduced visibility can reduce the time available to identify and respond to hazards.',
        action: 'Reduce speed to match visibility conditions.',
        evidence: ['Speed exceeds 80 km/h', 'Poor visibility context active'],
      ));
    }
    if (speeding && excess != null) {
      final lowConfidenceOsm = (context.speedLimitSource == 'osm_overpass') &&
          (context.speedLimitConfidence ?? 1.0) < 0.60;
      final RiskLevel overspeedSeverity;
      if (lowConfidenceOsm) {
        overspeedSeverity = RiskLevel.moderate;
      } else if (band == OverspeedBand.critical) {
        overspeedSeverity = RiskLevel.critical;
      } else if (band == OverspeedBand.warning || (significantSpeeding && adverse)) {
        overspeedSeverity = RiskLevel.high;
      } else {
        overspeedSeverity = RiskLevel.moderate;
      }
      final severe = overspeedSeverity == RiskLevel.high || overspeedSeverity == RiskLevel.critical;
      final sourceNote = context.speedLimitSource == 'osm_overpass'
          ? 'OpenStreetMap advisory limit'
          : 'configured limit';
      candidates.add(_Candidate(
        severity: overspeedSeverity,
        domain: 'environment',
        name: overspeedSeverity == RiskLevel.critical
            ? 'Critical speeding'
            : (severe ? 'Significant speeding in adverse conditions' : 'Speed limit exceeded'),
        title: overspeedSeverity == RiskLevel.critical
            ? 'Excessive Speed'
            : (severe ? 'Speeding in Adverse Conditions' : 'Speed Limit Exceeded'),
        hazardClass: 'Speeding',
        what:
            'Speed is ${context.currentSpeed!.toStringAsFixed(0)} km/h against $sourceNote of ${context.currentSpeedLimit} km/h${context.isRaining ? ' while rain is reported' : ''}.',
        why: severe
            ? 'Sustained excess speed${adverse ? ' combined with adverse conditions' : ''} reduces the available response margin.'
            : 'Traveling above the $sourceNote reduces the available response margin.',
        action:
            'Reduce speed to ${context.currentSpeedLimit} km/h and allow additional following distance.',
        evidence: [
          'Speed exceeds limit by ${excess.toStringAsFixed(0)} km/h',
          if (context.speedLimitSource != null) 'Source: ${context.speedLimitSource}',
        ],
      ));
    }

    // -------------------------------------------------------------------------
    // 2. TempoRisk Temporal Collision Anticipation (ContextDrive 2.0 & Paper B)
    // -------------------------------------------------------------------------
    var tempoLevel = RiskLevel.low;
    var tempoScore = 0.0;
    var tempoSummary = 'No temporal collision threat active.';

    if (context.evaluationMode != EvaluationMode.contextDriveBaseline && tempo != null) {
      tempoScore = tempo.maxRisk;
      tempoLevel = _mapTempoLevel(tempo.warningLevel);
      if (tempo.explanation != null) {
        tempoSummary = tempo.explanation!.summary;
      }

      if (tempo.warningLevel != TempoWarningLevel.safe && tempo.highestRiskEntity != null) {
        final ent = tempo.highestRiskEntity!;
        final inter = tempo.highestRiskInteraction;
        final isVru = ent.objectClass == 'person' || ent.objectClass == 'bicycle';
        final isHeavy = ent.objectClass == 'truck' || ent.objectClass == 'bus';

        // Context-dependent escalation: VRU / heavy vehicle + poor visibility
        var effectiveSeverity = tempoLevel;
        if (context.evaluationMode == EvaluationMode.contextDrive2 &&
            (isVru || isHeavy) &&
            (poorVisibility || adverse) &&
            effectiveSeverity == RiskLevel.high) {
          effectiveSeverity = RiskLevel.critical;
        }

        final expSummary = tempo.explanation?.summary ??
            '${ent.objectClass} closing in forward corridor (risk ${tempoScore.toStringAsFixed(2)})';

        candidates.add(_Candidate(
          severity: effectiveSeverity,
          domain: 'traffic',
          name: isVru
              ? 'Vulnerable road user approaching'
              : 'Temporal collision anticipation',
          tempoEntity: ent,
          tempoInteraction: inter,
          tempoStructured: tempo.explanation,
          what: expSummary,
          why:
              'TempoRisk geometric-mean fusion across closure rate, box expansion, and persistence (${inter?.persistenceFrames ?? 0} frames) indicates sustained approach.',
          action: isVru
              ? 'Yield immediately and allow extra clearance for pedestrian/cyclist.'
              : poorVisibility
                  ? 'Poor visibility and rapidly approaching ${ent.objectClass}. Exercise extra caution.'
                  : '${ent.objectClass[0].toUpperCase()}${ent.objectClass.substring(1)} approaching rapidly ahead. Maintain a safe following distance.',
          evidence: [
            'TempoRisk score ${tempoScore.toStringAsFixed(2)}',
            'Persistence ${inter?.persistenceFrames ?? 0} frames',
            if (tempo.explanation != null) 'Direction: ${tempo.explanation!.direction}',
          ],
        ));
      }
    }

    // -------------------------------------------------------------------------
    // 3. RoadGuard Road-Surface Hazard & Sensor Fusion
    // -------------------------------------------------------------------------
    final road = context.roadHazard;
    var roadLevel = RiskLevel.low;
    var roadSafety = 100.0;
    var roadBaselineSafety = 100.0;
    var roadCat = 'Safe';
    var roadSummary = 'No road-surface hazard active.';

    if (context.evaluationMode != EvaluationMode.contextDriveBaseline && road != null) {
      roadBaselineSafety = road.baselineSafetyScore;
      roadSafety = context.evaluationMode == EvaluationMode.paperBaselines
          ? road.baselineSafetyScore
          : road.improvedSafetyScore;
      roadCat = RoadGuardSafetyCategoryLabel.fromScore(roadSafety).label;
      roadLevel = road.roadRiskLevel;
      roadSummary = road.summaryMessage;

      final primaryRoad = road.primaryHazard;
      final allowInterruptiveRoad =
          context.evaluationMode != EvaluationMode.contextDrive2 ||
              road.corroboratedHazard != null ||
              (primaryRoad != null &&
                  primaryRoad.hazardClass.isAcuteShockHazard &&
                  primaryRoad.isConfirmed) ||
              (primaryRoad == null &&
                  (roadLevel == RiskLevel.high || roadLevel == RiskLevel.critical));

      if (road.hasRoadHazard && allowInterruptiveRoad) {
        final primary = primaryRoad;
        final title = primary != null
            ? '${primary.hazardClass.displayName} detected'
            : (road.corroboratedHazard != null
                ? 'Road impact corroborated'
                : 'Abnormal road-surface motion');
        candidates.add(_Candidate(
          severity: roadLevel,
          domain: 'road',
          name: title,
          roadAssessment: road,
          what: road.summaryMessage,
          why:
              'Safety score ${roadSafety.toStringAsFixed(0)}/100 ($roadCat). ${road.evidenceReasons.join("; ")}',
          action: road.recommendation,
          evidence: road.evidenceReasons.isNotEmpty
              ? road.evidenceReasons
              : ['Road safety score ${roadSafety.toStringAsFixed(0)}/100'],
        ));
      }
    }

    // -------------------------------------------------------------------------
    // 4. Physical Sensor Turning / Bump Context (when no visual hazard yet)
    // -------------------------------------------------------------------------
    final sensor = context.sensorAnalytics;
    if (sensor != null &&
        context.evaluationMode == EvaluationMode.contextDrive2 &&
        sensor.turningContext == TurningContext.sharpManeuver &&
        (road == null || !road.hasRoadHazard)) {
      candidates.add(_Candidate(
        severity: RiskLevel.moderate,
        domain: 'motion',
        name: 'Sharp turning maneuver',
        title: 'Sharp Turning',
        what:
            'High angular rate detected (${sensor.gyroMagnitudeRadSec.toStringAsFixed(2)} rad/s).',
        why: 'Abrupt steering or rotational movement reduces lateral tire margin.',
        action: 'Moderate speed through turns and steer smoothly.',
        evidence: ['Gyroscope magnitude ${sensor.gyroMagnitudeRadSec.toStringAsFixed(2)} rad/s'],
      ));
    }

    // -------------------------------------------------------------------------
    // 5. Sort & Consolidate Independent Domain Results
    // -------------------------------------------------------------------------
    candidates.sort((a, b) {
      final sevCmp = _severity(b.severity).compareTo(_severity(a.severity));
      if (sevCmp != 0) return sevCmp;
      if (context.evaluationMode == EvaluationMode.contextDrive2) {
        return _domainPriority(b.domain).compareTo(_domainPriority(a.domain));
      }
      return 0;
    });

    final dataStatus = !context.telemetryFresh
        ? AssessmentDataQuality.stale
        : (!hasSpeed ||
                !context.visualDataFresh ||
                !context.roadDataFresh ||
                !context.isWeatherAvailable ||
                context.visibilityAssessment == VisibilityAssessment.unknown ||
                context.daylightCondition == DaylightCondition.unknown)
            ? AssessmentDataQuality.limited
            : AssessmentDataQuality.good;

    // Independent traffic severity = max severity of traffic + motion/env rules
    var trafficLevel = tempoLevel;
    for (final c in candidates) {
      if (c.domain == 'traffic' && _severity(c.severity) > _severity(trafficLevel)) {
        trafficLevel = c.severity;
      }
    }
    if (tempoScore == 0.0 && near && !tempoActiveInCd2) {
      tempoScore = context.isClosingIn ? 0.65 : 0.40;
    }

    if (candidates.isEmpty) {
      final limited = dataStatus != AssessmentDataQuality.good;
      final what = limited
          ? 'No configured hazard rule is currently triggered, but some inputs are limited.'
          : 'No configured risk rule is currently triggered by the available inputs.';
      final action = limited
          ? 'Drive with caution while assistance inputs are limited.'
          : 'Continue driving safely.';
      return RiskAssessment(
        level: RiskLevel.low,
        trafficRiskLevel: trafficLevel,
        roadRiskLevel: roadLevel,
        trafficRiskScore: tempoScore,
        roadSafetyScore: roadSafety,
        roadBaselineSafetyScore: roadBaselineSafety,
        roadSafetyCategory: roadCat,
        trafficSummary: tempoSummary,
        roadSummary: roadSummary,
        dataQualityStatus: dataStatus,
        whatHappened: what,
        whyExplanation: limited
            ? 'This is not an all-clear: unavailable or stale inputs limit the assessment.'
            : 'The available inputs do not meet any configured hazard rule.',
        recommendation: action,
        primaryReason: limited ? 'Limited assessment data' : 'No configured risk rule triggered',
        contextModifiers: modifiers,
        dataQuality: quality,
        advisories: advisories,
        explanation: AlertExplanationGenerator.forLowRisk(
          limited: limited,
          whatHappened: what,
          recommendedAction: action,
          isStale: !context.telemetryFresh,
        ),
      );
    }

    final primary = candidates.first;
    final AlertExplanation explanation;
    if (primary.domain == 'traffic') {
      final useTempo = primary.tempoEntity != null || primary.tempoStructured != null;
      explanation = AlertExplanationGenerator.forTrafficCandidate(
        level: primary.severity,
        entity: primary.tempoEntity,
        interaction: primary.tempoInteraction,
        structured: primary.tempoStructured,
        fallbackWhat: useTempo ? null : primary.what,
        fallbackAction: useTempo ? null : primary.action,
        poorVisibility: poorVisibility,
        fallbackClosing: context.isClosingIn || context.isVisualApproachDeveloping,
      );
    } else if (primary.domain == 'road' && primary.roadAssessment != null) {
      explanation = AlertExplanationGenerator.forRoadHazardCandidate(
        level: primary.severity,
        assessment: primary.roadAssessment!,
        fallbackAction: primary.action,
      );
    } else if (primary.domain == 'motion') {
      explanation = AlertExplanationGenerator.forMotionCandidate(
        level: primary.severity,
        motion: context.motion,
        title: primary.title ?? primary.name,
        whatHappened: primary.what,
        recommendedAction: primary.action,
        sensor: context.sensorAnalytics,
      );
    } else {
      explanation = AlertExplanationGenerator.forEnvironmentCandidate(
        level: primary.severity,
        title: primary.title ?? primary.name,
        hazardClass: primary.hazardClass ?? primary.name,
        whatHappened: primary.what,
        recommendedAction: primary.action,
      );
    }

    final resolvedRecommendation =
        (explanation.recommendedAction != null &&
                explanation.recommendedAction!.trim().isNotEmpty)
            ? explanation.recommendedAction!
            : primary.action;

    return RiskAssessment(
      level: primary.severity,
      trafficRiskLevel: trafficLevel,
      roadRiskLevel: roadLevel,
      trafficRiskScore: tempoScore,
      roadSafetyScore: roadSafety,
      roadBaselineSafetyScore: roadBaselineSafety,
      roadSafetyCategory: roadCat,
      trafficSummary: tempoSummary,
      roadSummary: roadSummary,
      dataQualityStatus: dataStatus,
      whatHappened: explanation.visualMessage,
      whyExplanation: primary.why,
      recommendation: resolvedRecommendation,
      primaryReason: primary.name,
      primaryDomain: primary.domain,
      evidenceReasons: candidates.expand((c) => c.evidence).toSet().toList(),
      contextModifiers: modifiers,
      dataQuality: quality,
      advisories: advisories,
      activeEvents: candidates.map((c) => c.name).toList(),
      explanation: explanation,
    );
  }

  RiskLevel _mapTempoLevel(TempoWarningLevel level) => switch (level) {
        TempoWarningLevel.critical => RiskLevel.critical,
        TempoWarningLevel.high => RiskLevel.high,
        TempoWarningLevel.caution => RiskLevel.moderate,
        TempoWarningLevel.safe => RiskLevel.low,
      };

  int _severity(RiskLevel level) => switch (level) {
        RiskLevel.low => 0,
        RiskLevel.moderate => 1,
        RiskLevel.high => 2,
        RiskLevel.critical => 3,
      };

  int _domainPriority(String domain) => switch (domain) {
        'traffic' => 3,
        'road' => 2,
        'motion' => 1,
        'environment' => 0,
        _ => 0,
      };
}
