import 'dart:math' as math;
import 'dart:ui';

import '../models/detected_object.dart';
import '../models/tracked_object.dart';

enum EntityInteractionStatus {
  newEntity,
  approaching,
  stable,
  separating,
  occluded,
}

enum TempoWarningLevel {
  safe,
  caution,
  high,
  critical,
}

/// Paper-faithful configuration parameters from TempoRisk (Le & Incel, 2026)
/// plus ContextDrive 2.0 extensions.
class TempoRiskConfig {
  final int ringCapacity;
  final int minVisibleFrames;
  final int persistenceTau;
  final double warningThreshold;
  final double highThreshold;
  final double criticalThreshold;
  final int hysteresisFrames;
  final double areaGrowthKappa;
  final int pruneMissedFrames;

  // ContextDrive 2.0 extension toggles
  final bool enableCorridorFiltering;
  final bool enableEgoSpeedCalibration;
  final bool enableSceneDensityCalibration;
  final bool enableVruSensitivity;
  final bool enableHeavyVehicleCompensation;

  final double corridorHalfWidth;
  final int maxEntities;

  const TempoRiskConfig({
    this.ringCapacity = 10,
    this.minVisibleFrames = 5,
    this.persistenceTau = 5,
    this.warningThreshold = 0.6,
    this.highThreshold = 0.6,
    this.criticalThreshold = 0.82,
    this.hysteresisFrames = 3,
    this.areaGrowthKappa = 20.0,
    this.pruneMissedFrames = 5,
    this.enableCorridorFiltering = false,
    this.enableEgoSpeedCalibration = false,
    this.enableSceneDensityCalibration = false,
    this.enableVruSensitivity = false,
    this.enableHeavyVehicleCompensation = false,
    this.corridorHalfWidth = 0.34,
    this.maxEntities = 30,
  });

  /// Exact paper baseline from TempoRisk Section 3.3 (kappa=20, tau_v=5, tau_p=5, tau_w=0.6, tau_h=3).
  static const TempoRiskConfig paperBaseline = TempoRiskConfig();

  /// ContextDrive 2.0 extended configuration addressing TempoRisk Section 5 limitations.
  static const TempoRiskConfig contextDrive2 = TempoRiskConfig(
    minVisibleFrames: 4,
    persistenceTau: 5,
    warningThreshold: 0.56,
    highThreshold: 0.62,
    criticalThreshold: 0.80,
    hysteresisFrames: 3,
    areaGrowthKappa: 20.0,
    pruneMissedFrames: 5,
    enableCorridorFiltering: true,
    enableEgoSpeedCalibration: true,
    enableSceneDensityCalibration: true,
    enableVruSensitivity: true,
    enableHeavyVehicleCompensation: true,
  );
}

/// Entity-level temporal state: s(e) = (id, cls, t_first, t_last, n_vis, h_box, h_vel, h_conf, flags).
class TemporalEntityState {
  final int trackId;
  final String objectClass;
  final RoadObjectType objectType;
  final DateTime firstSeen;
  DateTime lastSeen;
  int visibleFrames;
  int missedFrames;
  final RingBuffer<Rect> boxHistory;
  final RingBuffer<Offset> centerHistory;
  final RingBuffer<Offset> velocityHistory;
  final RingBuffer<double> confidenceHistory;
  EntityInteractionStatus status;
  bool inForwardCorridor;

  TemporalEntityState({
    required this.trackId,
    required this.objectClass,
    required this.objectType,
    required this.firstSeen,
    required this.lastSeen,
    required this.visibleFrames,
    required this.missedFrames,
    int capacity = 10,
    this.status = EntityInteractionStatus.newEntity,
    this.inForwardCorridor = true,
  })  : boxHistory = RingBuffer<Rect>(capacity),
        centerHistory = RingBuffer<Offset>(capacity),
        velocityHistory = RingBuffer<Offset>(capacity),
        confidenceHistory = RingBuffer<double>(capacity);

  double get durationSeconds =>
      (lastSeen.difference(firstSeen).inMilliseconds / 1000.0).clamp(0.0, 3600.0);

  double get meanConfidence {
    if (confidenceHistory.isEmpty) return 0.0;
    final items = confidenceHistory.toList();
    return items.reduce((a, b) => a + b) / items.length;
  }

  Offset get meanVelocity {
    if (velocityHistory.isEmpty) return Offset.zero;
    final items = velocityHistory.toList();
    var dx = 0.0;
    var dy = 0.0;
    for (final v in items) {
      dx += v.dx;
      dy += v.dy;
    }
    return Offset(dx / items.length, dy / items.length);
  }

  Rect get latestBox => boxHistory.isEmpty ? Rect.zero : boxHistory.last;
}

/// Interaction-level temporal state: r(e) = (h_dist, h_bear, h_close, overlap_trend, n_persist, risk_score).
class TemporalInteractionState {
  final int trackId;
  final RingBuffer<double> distHistory;
  final RingBuffer<double> bearingHistory;
  final RingBuffer<double> closureRateHistory;
  final RingBuffer<double> areaGrowthHistory;
  int persistenceFrames = 0;
  double closureSignal = 0.0;
  double areaGrowthSignal = 0.0;
  double persistenceSignal = 0.0;
  double riskScore = 0.0;
  double additiveRiskScore = 0.0;
  double emaRiskScore = 0.0;
  double frameOnlyRiskScore = 0.0;
  double corridorRelevance = 1.0;

  TemporalInteractionState({
    required this.trackId,
    int capacity = 10,
  })  : distHistory = RingBuffer<double>(capacity),
        bearingHistory = RingBuffer<double>(capacity),
        closureRateHistory = RingBuffer<double>(capacity),
        areaGrowthHistory = RingBuffer<double>(capacity);

  double get meanClosureRate {
    if (closureRateHistory.isEmpty) return 0.0;
    final items = closureRateHistory.toList();
    return items.reduce((a, b) => a + b) / items.length;
  }

  double get meanAreaGrowth {
    if (areaGrowthHistory.isEmpty) return 0.0;
    final items = areaGrowthHistory.toList();
    return items.reduce((a, b) => a + b) / items.length;
  }

  double get latestDistanceProxy => distHistory.isEmpty ? 1.0 : distHistory.last;
  double get latestBearing => bearingHistory.isEmpty ? 0.0 : bearingHistory.last;
}

/// Scene-level temporal state: g_t = (n_objects, density, max_risk, warn_hyp, warn_age).
class TempoSceneState {
  final int objectCount;
  final int corridorObjectCount;
  final double sceneDensity;
  final double maxRisk;
  final double calibratedThreshold;
  final int warningHypothesis;
  final int warningAge;
  final bool warningActive;
  final TempoWarningLevel warningLevel;
  final int estimatedMemoryBytes;

  const TempoSceneState({
    required this.objectCount,
    required this.corridorObjectCount,
    required this.sceneDensity,
    required this.maxRisk,
    required this.calibratedThreshold,
    required this.warningHypothesis,
    required this.warningAge,
    required this.warningActive,
    required this.warningLevel,
    required this.estimatedMemoryBytes,
  });

  static const TempoSceneState empty = TempoSceneState(
    objectCount: 0,
    corridorObjectCount: 0,
    sceneDensity: 0.0,
    maxRisk: 0.0,
    calibratedThreshold: 0.6,
    warningHypothesis: 0,
    warningAge: 0,
    warningActive: false,
    warningLevel: TempoWarningLevel.safe,
    estimatedMemoryBytes: 0,
  );
}

/// Deterministic, template-based local explanation generated exclusively from
/// verified temporal memory fields (zero LLM hallucination).
class StructuredTrafficExplanation {
  final String levelLabel;
  final String direction;
  final String objectClass;
  final String rateCategory;
  final double closureRateNormalizedPerSec;
  final double closureRatePxPerSec;
  final double durationSeconds;
  final double meanConfidence;
  final String summary;

  const StructuredTrafficExplanation({
    required this.levelLabel,
    required this.direction,
    required this.objectClass,
    required this.rateCategory,
    required this.closureRateNormalizedPerSec,
    required this.closureRatePxPerSec,
    required this.durationSeconds,
    required this.meanConfidence,
    required this.summary,
  });

  Map<String, dynamic> toMap() => {
        'level': levelLabel,
        'direction': direction,
        'class': objectClass,
        'rateCategory': rateCategory,
        'closureRateNormPerSec': closureRateNormalizedPerSec,
        'closureRatePxPerSec': closureRatePxPerSec,
        'durationSeconds': durationSeconds,
        'meanConfidence': meanConfidence,
        'summary': summary,
      };
}

class TemporalRiskAssessment {
  final TempoSceneState sceneState;
  final List<TemporalEntityState> entities;
  final Map<int, TemporalInteractionState> interactions;
  final TemporalEntityState? highestRiskEntity;
  final TemporalInteractionState? highestRiskInteraction;
  final StructuredTrafficExplanation? explanation;
  final double maxAdditiveScore;
  final double maxEmaScore;
  final double maxFrameOnlyScore;

  const TemporalRiskAssessment({
    required this.sceneState,
    required this.entities,
    required this.interactions,
    this.highestRiskEntity,
    this.highestRiskInteraction,
    this.explanation,
    this.maxAdditiveScore = 0.0,
    this.maxEmaScore = 0.0,
    this.maxFrameOnlyScore = 0.0,
  });

  bool get warningActive => sceneState.warningActive;
  double get maxRisk => sceneState.maxRisk;
  TempoWarningLevel get warningLevel => sceneState.warningLevel;

  static const TemporalRiskAssessment empty = TemporalRiskAssessment(
    sceneState: TempoSceneState.empty,
    entities: [],
    interactions: {},
  );
}

/// Complete TempoRisk structured temporal memory engine (Le & Incel, 2026) with
/// ContextDrive 2.0 extensions for ego-speed, scene-density, corridor, and VRU calibration.
class TemporalRiskMemory {
  TemporalRiskMemory({TempoRiskConfig? config})
      : config = config ?? TempoRiskConfig.contextDrive2;

  TempoRiskConfig config;

  final Map<int, TemporalEntityState> _entities = {};
  final Map<int, TemporalInteractionState> _interactions = {};

  int _warningHypothesis = 0;
  int _warningAge = 0;
  DateTime? _lastStepTime;

  static double sigmoid(double x) {
    final clamped = x.clamp(-30.0, 30.0);
    return 1.0 / (1.0 + math.exp(-clamped));
  }

  /// Paper-faithful geometric-mean risk fusion: (c_t * a_t * p_t)^(1/3).
  static double geometricMeanScore(double c, double a, double p) {
    if (c.isNaN || a.isNaN || p.isNaN) return 0.0;
    final prod = c.clamp(0.0, 1.0) * a.clamp(0.0, 1.0) * p.clamp(0.0, 1.0);
    if (prod <= 0.0) return 0.0;
    return math.pow(prod, 1.0 / 3.0).toDouble();
  }

  /// Naive additive baseline for ablation comparison: (c_t + a_t + p_t) / 3.
  static double additiveScore(double c, double a, double p) {
    if (c.isNaN || a.isNaN || p.isNaN) return 0.0;
    return (c.clamp(0.0, 1.0) + a.clamp(0.0, 1.0) + p.clamp(0.0, 1.0)) / 3.0;
  }

  /// Calculates TempoRisk persistence signal: p_t = 0.5 + 0.5 * min(n_persist / tau_p, 1).
  static double persistenceSignalFor(int persistenceFrames, int persistenceTau) {
    if (persistenceTau <= 0) return 0.5;
    final ratio = math.min(persistenceFrames / persistenceTau, 1.0);
    return 0.5 + 0.5 * ratio.clamp(0.0, 1.0);
  }

  /// Updates entity, interaction, and scene memory from active tracker objects.
  TemporalRiskAssessment updateFromTracks(
    List<TrackedObject> tracks, {
    required DateTime now,
    double? egoSpeedKmh,
    bool adverseWeather = false,
    int referenceFrameHeightPx = 640,
  }) {
    final activeTracks = tracks
        .where((t) =>
            t.type == RoadObjectType.roadVehicle ||
            t.type == RoadObjectType.vulnerableRoadUser)
        .toList();

    final seenIds = <int>{};

    // Limit memory capacity deterministically as specified in TempoRisk (~10 KB max)
    final boundedTracks = activeTracks.length > config.maxEntities
        ? (List<TrackedObject>.from(activeTracks)
          ..sort((a, b) => b.area.compareTo(a.area))
          ..length = config.maxEntities)
        : activeTracks;

    for (final track in boundedTracks) {
      seenIds.add(track.trackId);
      _updateEntityAndInteraction(track, now);
    }

    // Handle occlusion / missed frames without instantly erasing momentum
    final toRemove = <int>[];
    for (final entry in _entities.entries) {
      if (!seenIds.contains(entry.key)) {
        entry.value.missedFrames++;
        entry.value.status = EntityInteractionStatus.occluded;
        if (entry.value.missedFrames > config.pruneMissedFrames ||
            now.difference(entry.value.lastSeen) > const Duration(milliseconds: 1200)) {
          toRemove.add(entry.key);
        }
      }
    }
    for (final id in toRemove) {
      _entities.remove(id);
      _interactions.remove(id);
    }

    // Scene density: active objects weighted relative to total visible footprint
    final totalArea = boundedTracks.fold<double>(0.0, (sum, t) => sum + t.area);
    final sceneDensity = _entities.isEmpty
        ? 0.0
        : ((_entities.length / 6.0) * 0.5 + totalArea.clamp(0.0, 1.0) * 0.5)
            .clamp(0.0, 1.0);

    var maxRisk = 0.0;
    var maxAdditive = 0.0;
    var maxEma = 0.0;
    var maxFrameOnly = 0.0;
    var corridorCount = 0;
    TemporalEntityState? highestEntity;
    TemporalInteractionState? highestInteraction;

    for (final entity in _entities.values) {
      final interaction = _interactions[entity.trackId]!;
      if (entity.inForwardCorridor) corridorCount++;

      // Baseline Frame-only score (instantaneous proximity + confidence, zero temporal history)
      final frameArea = entity.latestBox.width * entity.latestBox.height;
      final frameProximity = (1.0 - interaction.latestDistanceProxy).clamp(0.0, 1.0);
      interaction.frameOnlyRiskScore =
          (0.6 * frameProximity + 0.4 * math.min(frameArea * 2.0, 1.0)) *
              entity.meanConfidence.clamp(0.3, 1.0);

      if (entity.visibleFrames >= config.minVisibleFrames) {
        final cBar = interaction.meanClosureRate;
        final aBar = interaction.meanAreaGrowth;
        final cT = sigmoid(cBar * 6.0);
        final aT = sigmoid(config.areaGrowthKappa * aBar);
        final pT = persistenceSignalFor(
            interaction.persistenceFrames, config.persistenceTau);

        interaction.closureSignal = cT;
        interaction.areaGrowthSignal = aT;
        interaction.persistenceSignal = pT;

        var geom = geometricMeanScore(cT, aT, pT);
        final add = additiveScore(cT, aT, pT);

        // Apply ContextDrive 2.0 extensions if enabled
        geom = _applyContextExtensions(
          baseScore: geom,
          entity: entity,
          interaction: interaction,
          egoSpeedKmh: egoSpeedKmh,
          adverseWeather: adverseWeather,
        );

        interaction.riskScore = geom.clamp(0.0, 1.0);
        interaction.additiveRiskScore = add.clamp(0.0, 1.0);
        interaction.emaRiskScore =
            0.9 * interaction.emaRiskScore + 0.1 * interaction.frameOnlyRiskScore;
      } else {
        interaction.riskScore = 0.0;
        interaction.additiveRiskScore = 0.0;
      }

      if (interaction.riskScore > maxRisk) {
        maxRisk = interaction.riskScore;
        highestEntity = entity;
        highestInteraction = interaction;
      }
      if (interaction.additiveRiskScore > maxAdditive) {
        maxAdditive = interaction.additiveRiskScore;
      }
      if (interaction.emaRiskScore > maxEma) {
        maxEma = interaction.emaRiskScore;
      }
      if (interaction.frameOnlyRiskScore > maxFrameOnly) {
        maxFrameOnly = interaction.frameOnlyRiskScore;
      }
    }

    // Scene-density-aware & ego-speed-aware threshold calibration (ContextDrive 2.0)
    var effectiveThreshold = config.warningThreshold;
    if (config.enableSceneDensityCalibration && sceneDensity > 0.55) {
      // Slightly higher threshold in dense urban congestion to avoid alarm fatigue
      effectiveThreshold = math.min(0.75, effectiveThreshold + 0.06);
    }
    if (config.enableEgoSpeedCalibration && adverseWeather) {
      effectiveThreshold = math.max(0.45, effectiveThreshold - 0.05);
    }

    // Algorithm 1 Phase 4: Hysteresis and scene warning logic
    if (maxRisk >= effectiveThreshold) {
      if (_warningHypothesis == 1) {
        _warningAge += 1;
      } else {
        _warningHypothesis = 1;
        _warningAge = 1;
      }
    } else {
      if (_warningAge < config.hysteresisFrames) {
        _warningHypothesis = 0;
        _warningAge = 0;
      } else {
        _warningAge = math.max(0, _warningAge - 1);
        if (_warningAge == 0) {
          _warningHypothesis = 0;
        }
      }
    }

    final warningActive =
        _warningHypothesis == 1 && _warningAge >= config.hysteresisFrames;

    final warningLevel = _classifyLevel(
      maxRisk: maxRisk,
      warningActive: warningActive,
      cautionThreshold: effectiveThreshold * 0.78,
      highThreshold: math.max(effectiveThreshold, config.highThreshold),
      criticalThreshold: config.criticalThreshold,
    );

    // 320 bytes per entity record matching TempoRisk Section 3.3 memory footprint bound
    final memoryBytes = _entities.length * 320;

    final sceneState = TempoSceneState(
      objectCount: _entities.length,
      corridorObjectCount: corridorCount,
      sceneDensity: sceneDensity,
      maxRisk: maxRisk,
      calibratedThreshold: effectiveThreshold,
      warningHypothesis: _warningHypothesis,
      warningAge: _warningAge,
      warningActive: warningActive,
      warningLevel: warningLevel,
      estimatedMemoryBytes: memoryBytes,
    );

    StructuredTrafficExplanation? explanation;
    if (highestEntity != null &&
        highestInteraction != null &&
        warningLevel != TempoWarningLevel.safe) {
      explanation = buildStructuredExplanation(
        entity: highestEntity,
        interaction: highestInteraction,
        level: warningLevel,
        frameHeightPx: referenceFrameHeightPx,
      );
    }

    _lastStepTime = now;

    return TemporalRiskAssessment(
      sceneState: sceneState,
      entities: List.unmodifiable(_entities.values.toList()),
      interactions: Map.unmodifiable(_interactions),
      highestRiskEntity: highestEntity,
      highestRiskInteraction: highestInteraction,
      explanation: explanation,
      maxAdditiveScore: maxAdditive,
      maxEmaScore: maxEma,
      maxFrameOnlyScore: maxFrameOnly,
    );
  }

  void _updateEntityAndInteraction(TrackedObject track, DateTime now) {
    final existing = _entities[track.trackId];
    final box = track.smoothedBox;
    final distProxy = track.bottomDepthProxy;
    final bearing = track.horizontalBearing;
    final corridor = bearing.abs() <= config.corridorHalfWidth;

    if (existing == null) {
      final entity = TemporalEntityState(
        trackId: track.trackId,
        objectClass: track.label,
        objectType: track.type,
        firstSeen: track.firstSeen,
        lastSeen: now,
        visibleFrames: track.visibleFrames,
        missedFrames: 0,
        capacity: config.ringCapacity,
        status: EntityInteractionStatus.newEntity,
        inForwardCorridor: corridor,
      );
      entity.boxHistory.add(box);
      entity.centerHistory.add(box.center);
      entity.velocityHistory.add(Offset.zero);
      entity.confidenceHistory.add(track.confidence);
      _entities[track.trackId] = entity;

      final interaction = TemporalInteractionState(
        trackId: track.trackId,
        capacity: config.ringCapacity,
      );
      interaction.distHistory.add(distProxy);
      interaction.bearingHistory.add(bearing);
      interaction.corridorRelevance = _corridorRelevance(bearing, Offset.zero);
      _interactions[track.trackId] = interaction;
      return;
    }

    final prevBox = existing.boxHistory.isNotEmpty ? existing.boxHistory.last : box;
    final dtSec = (now.difference(existing.lastSeen).inMilliseconds / 1000.0)
        .clamp(0.01, 2.0);
    final velocity = Offset(
      (box.center.dx - prevBox.center.dx) / dtSec,
      (box.center.dy - prevBox.center.dy) / dtSec,
    );

    existing.lastSeen = now;
    existing.visibleFrames++;
    existing.missedFrames = 0;
    existing.boxHistory.add(box);
    existing.centerHistory.add(box.center);
    existing.velocityHistory.add(velocity);
    existing.confidenceHistory.add(track.confidence);
    existing.inForwardCorridor =
        corridor || (bearing.abs() <= 0.45 && bearing * velocity.dx < -0.02);

    final interaction = _interactions[track.trackId]!;
    final prevDist =
        interaction.distHistory.isNotEmpty ? interaction.distHistory.last : distProxy;
    final deltaDist = prevDist - distProxy;
    // Normalize closure rate per 0.1s reference step so variable frame-skip remains consistent
    final normalizedClosure = deltaDist / math.max(dtSec / 0.1, 0.25);

    final prevArea = prevBox.width * prevBox.height;
    final currArea = box.width * box.height;
    final areaGrowth =
        prevArea > 1e-6 ? ((currArea - prevArea) / prevArea) / math.max(dtSec, 0.05) * 0.1 : 0.0;

    interaction.distHistory.add(distProxy);
    interaction.bearingHistory.add(bearing);
    interaction.closureRateHistory.add(normalizedClosure);
    interaction.areaGrowthHistory.add(areaGrowth);
    interaction.corridorRelevance = _corridorRelevance(bearing, existing.meanVelocity);

    final meanClose = interaction.meanClosureRate;
    final meanGrowth = interaction.meanAreaGrowth;
    if (meanClose > 0.002 || (meanGrowth > 0.015 && existing.inForwardCorridor)) {
      existing.status = EntityInteractionStatus.approaching;
      interaction.persistenceFrames++;
    } else if (meanClose < -0.004) {
      existing.status = EntityInteractionStatus.separating;
      interaction.persistenceFrames = 0;
    } else {
      existing.status = EntityInteractionStatus.stable;
      interaction.persistenceFrames = 0;
    }
  }

  double _corridorRelevance(double bearing, Offset meanVel) {
    final absB = bearing.abs();
    if (absB <= 0.22) return 1.0;
    // If off-center object is moving inward toward center, keep higher relevance (cut-in)
    final cuttingIn = bearing * meanVel.dx < -0.03;
    if (cuttingIn) return 0.92;
    if (absB <= config.corridorHalfWidth) return 0.78;
    return 0.35; // Lateral/adjacent lane attenuation
  }

  double _applyContextExtensions({
    required double baseScore,
    required TemporalEntityState entity,
    required TemporalInteractionState interaction,
    required double? egoSpeedKmh,
    required bool adverseWeather,
  }) {
    var score = baseScore;

    if (config.enableCorridorFiltering) {
      score *= interaction.corridorRelevance;
    }

    if (config.enableHeavyVehicleCompensation &&
        (entity.objectClass == 'truck' || entity.objectClass == 'bus')) {
      // Heavy vehicles naturally occupy more frame area; boost only if closure rate agrees
      if (interaction.meanClosureRate <= 0.005) {
        score *= 0.85;
      }
    }

    if (config.enableVruSensitivity &&
        entity.objectType == RoadObjectType.vulnerableRoadUser) {
      // Lower visual threshold & higher urgency for pedestrians and cyclists in corridor
      if (entity.inForwardCorridor && interaction.meanClosureRate > 0) {
        score = math.min(1.0, score * 1.18);
      }
    }

    if (config.enableEgoSpeedCalibration && egoSpeedKmh != null) {
      if (egoSpeedKmh < 5.0 && interaction.meanClosureRate < 0.025) {
        // Stationary ego vehicle at a stop shouldn't escalate distant minor motion to high risk
        score *= 0.55;
      } else if (egoSpeedKmh > 60.0) {
        score = math.min(1.0, score * 1.10);
      }
    }

    if (adverseWeather) {
      score = math.min(1.0, score * 1.08);
    }

    return score;
  }

  TempoWarningLevel _classifyLevel({
    required double maxRisk,
    required bool warningActive,
    required double cautionThreshold,
    required double highThreshold,
    required double criticalThreshold,
  }) {
    if (warningActive && maxRisk >= criticalThreshold) {
      return TempoWarningLevel.critical;
    }
    if (warningActive || maxRisk >= highThreshold && _warningHypothesis == 1 && _warningAge >= config.hysteresisFrames) {
      return TempoWarningLevel.high;
    }
    if (maxRisk >= cautionThreshold) {
      return TempoWarningLevel.caution;
    }
    return TempoWarningLevel.safe;
  }

  /// Driver-facing summary removes misleading px/s units and raw detector
  /// confidence while keeping normalized rates in diagnostic fields.
  static StructuredTrafficExplanation buildStructuredExplanation({
    required TemporalEntityState entity,
    required TemporalInteractionState interaction,
    required TempoWarningLevel level,
    int frameHeightPx = 640,
  }) {
    final levelLabel = switch (level) {
      TempoWarningLevel.critical => 'CRITICAL',
      TempoWarningLevel.high => 'HIGH',
      TempoWarningLevel.caution => 'MODERATE',
      TempoWarningLevel.safe => 'LOW',
    };

    final bearing = interaction.latestBearing;
    final meanVel = entity.meanVelocity;
    final String direction;
    if (bearing.abs() > 0.34 && meanVel.dx.abs() > 0.05 || bearing.abs() > 0.34) {
      direction = bearing < 0
          ? 'left side of camera view'
          : 'right side of camera view';
    } else if (bearing < -0.14) {
      direction = 'front-left';
    } else if (bearing > 0.14) {
      direction = 'front-right';
    } else {
      direction = 'ahead';
    }

    final closePerStep = interaction.meanClosureRate.clamp(0.0, 1.0);
    final normPerSec = closePerStep * 10.0; // normalized per second (image-space)
    final pxPerSec = normPerSec * frameHeightPx; // retained solely for diagnostic eval
    final String rateCategory;
    if (normPerSec >= 0.12 || interaction.meanAreaGrowth >= 0.05) {
      rateCategory = 'rapidly';
    } else if (normPerSec >= 0.04 || interaction.meanAreaGrowth >= 0.02) {
      rateCategory = 'steadily';
    } else {
      rateCategory = 'slowly';
    }

    final duration = entity.durationSeconds;
    final conf = entity.meanConfidence.clamp(0.0, 1.0);
    final cls = entity.objectClass == 'road_vehicle' ? 'vehicle' : entity.objectClass;
    final locationPhrase = direction.contains('side of')
        ? '$cls approaching from the $direction'
        : '$cls $direction closing $rateCategory';
    final durationPhrase =
        duration >= 0.1 ? ', tracked for ${duration.toStringAsFixed(1)} s' : '';

    final summary = '$levelLabel risk: $locationPhrase$durationPhrase.';

    return StructuredTrafficExplanation(
      levelLabel: levelLabel,
      direction: direction,
      objectClass: cls,
      rateCategory: rateCategory,
      closureRateNormalizedPerSec: normPerSec,
      closureRatePxPerSec: pxPerSec,
      durationSeconds: duration,
      meanConfidence: conf,
      summary: summary,
    );
  }

  DateTime? get lastStepTime => _lastStepTime;

  void reset() {
    _entities.clear();
    _interactions.clear();
    _warningHypothesis = 0;
    _warningAge = 0;
    _lastStepTime = null;
  }
}
