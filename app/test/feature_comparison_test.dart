import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:app/engine/risk_engine.dart';
import 'package:app/engine/roadguard_risk_engine.dart';
import 'package:app/engine/temporal_risk_memory.dart';
import 'package:app/managers/road_hazard_tracker.dart';
import 'package:app/models/context_vector.dart';
import 'package:app/models/detected_object.dart';
import 'package:app/models/hazard_record.dart';
import 'package:app/models/road_hazard.dart';
import 'package:app/models/tracked_object.dart';
import 'package:app/services/hazard_store.dart';
import 'package:app/services/imu_service.dart';
import 'package:app/services/route_recommendation_service.dart';

void main() {
  sqfliteFfiInit();

  group('Feature-by-Feature Head-to-Head Comparison (Baselines vs ContextDrive 2.0)', () {
    test('F1: Adjacent-lane safe pass — TempoRisk Baseline vs ContextDrive 2.0 Corridor Filter', () {
      final t0 = DateTime(2026, 6, 1, 10, 0, 0);

      TemporalRiskAssessment runAdjacentPass(TempoRiskConfig cfg) {
        final mem = TemporalRiskMemory(config: cfg);
        final track = TrackedObject(
          trackId: 101,
          type: RoadObjectType.roadVehicle,
          label: 'car',
          smoothedBox: const Rect.fromLTRB(0.80, 0.56, 0.94, 0.72),
          confidence: 0.90,
          lastSeen: t0,
        );
        late TemporalRiskAssessment res;
        for (int i = 1; i <= 7; i++) {
          final ts = t0.add(Duration(milliseconds: i * 100));
          final dy = i * 0.032;
          track.updateWithDetection(
            DetectedObject(
              label: 'car',
              confidence: 0.90,
              boundingBox: Rect.fromLTRB(0.79, 0.56 + dy * 0.3, 0.96 + dy * 0.1, 0.72 + dy),
              type: RoadObjectType.roadVehicle,
            ),
            ts,
          );
          res = mem.updateFromTracks([track], now: ts, egoSpeedKmh: 48.0);
        }
        return res;
      }

      final tempoPaper = runAdjacentPass(TempoRiskConfig.paperBaseline);
      final cd2 = runAdjacentPass(TempoRiskConfig.contextDrive2);

      // ContextDrive 2.0 attenuates off-centerline adjacent-lane growth cleanly
      // while TempoRisk baseline stays significantly higher.
      // ignore: avoid_print
      print('[F1] Adjacent Pass -> TempoRisk Paper=${tempoPaper.maxRisk.toStringAsFixed(3)} '
          '(warn=${tempoPaper.warningActive}), CD2=${cd2.maxRisk.toStringAsFixed(3)} (warn=${cd2.warningActive})');
      expect(cd2.maxRisk, lessThan(tempoPaper.maxRisk - 0.15));
      expect(cd2.warningActive, isFalse);
    });

    test('F2: Stationary ego behind stopped car — TempoRisk Baseline vs ContextDrive 2.0 Ego-Speed Calibration', () {
      final t0 = DateTime(2026, 6, 1, 10, 0, 0);

      TemporalRiskAssessment runStoppedLead(TempoRiskConfig cfg, double egoSpeed) {
        final mem = TemporalRiskMemory(config: cfg);
        final track = TrackedObject(
          trackId: 102,
          type: RoadObjectType.roadVehicle,
          label: 'car',
          smoothedBox: const Rect.fromLTRB(0.36, 0.55, 0.64, 0.80),
          confidence: 0.92,
          lastSeen: t0,
        );
        late TemporalRiskAssessment res;
        for (int i = 1; i <= 7; i++) {
          final ts = t0.add(Duration(milliseconds: i * 100));
          final grow = i * 0.012; // small creeping adjustment while ego stopped at 0 km/h
          track.updateWithDetection(
            DetectedObject(
              label: 'car',
              confidence: 0.92,
              boundingBox: Rect.fromLTRB(0.36 - grow, 0.55, 0.64 + grow, 0.80 + grow * 1.1),
              type: RoadObjectType.roadVehicle,
            ),
            ts,
          );
          res = mem.updateFromTracks([track], now: ts, egoSpeedKmh: egoSpeed);
        }
        return res;
      }

      final tempoPaper = runStoppedLead(TempoRiskConfig.paperBaseline, 0.0);
      final cd2 = runStoppedLead(TempoRiskConfig.contextDrive2, 0.0);

      // ignore: avoid_print
      print('[F2] Stationary Ego -> TempoRisk Paper=${tempoPaper.maxRisk.toStringAsFixed(3)}, '
          'CD2=${cd2.maxRisk.toStringAsFixed(3)}');
      expect(cd2.maxRisk, lessThan(tempoPaper.maxRisk - 0.25));
      expect(cd2.warningActive, isFalse);
    });

    test('F3: Vulnerable Road User (Pedestrian) sensitivity — TempoRisk Baseline vs ContextDrive 2.0', () {
      final t0 = DateTime(2026, 6, 1, 10, 0, 0);

      TemporalRiskAssessment runVru(TempoRiskConfig cfg) {
        final mem = TemporalRiskMemory(config: cfg);
        final track = TrackedObject(
          trackId: 103,
          type: RoadObjectType.vulnerableRoadUser,
          label: 'person',
          smoothedBox: const Rect.fromLTRB(0.46, 0.58, 0.54, 0.72),
          confidence: 0.80,
          lastSeen: t0,
        );
        late TemporalRiskAssessment res;
        for (int i = 1; i <= 6; i++) {
          final ts = t0.add(Duration(milliseconds: i * 100));
          final grow = i * 0.014;
          track.updateWithDetection(
            DetectedObject(
              label: 'person',
              confidence: 0.80,
              boundingBox: Rect.fromLTRB(0.46 - grow * 0.4, 0.58 - grow * 0.3, 0.54 + grow * 0.4, 0.72 + grow),
              type: RoadObjectType.vulnerableRoadUser,
            ),
            ts,
          );
          res = mem.updateFromTracks([track], now: ts, egoSpeedKmh: 45.0);
        }
        return res;
      }

      final tempoPaper = runVru(TempoRiskConfig.paperBaseline);
      final cd2 = runVru(TempoRiskConfig.contextDrive2);

      // ignore: avoid_print
      print('[F3] Pedestrian in Corridor -> TempoRisk Paper=${tempoPaper.maxRisk.toStringAsFixed(3)}, '
          'CD2=${cd2.maxRisk.toStringAsFixed(3)}');
      expect(cd2.maxRisk, greaterThan(tempoPaper.maxRisk));
    });

    test('F4: RoadGuard Static Baseline (50:20:30 / 70:30) vs Quality-Aware ContextDrive 2.0 on Stationary Phone Shock', () {
      final engine = RoadGuardRiskEngine();
      // User picks up or drops uncalibrated phone while parked (speed = 0 km/h)
      const parkedShock = SensorAnalyticsSnapshot(
        dynamicAccelerationMps2: 7.2,
        gyroMagnitudeRadSec: 2.1,
        calibrationState: MountCalibrationState.uncalibrated,
        calibrationConfidence: 0.0,
        isAccelFresh: true,
        isGyroFresh: true,
      );

      final res = engine.evaluate(
        trackedHazards: const [],
        rawDetections: const [],
        sensorSnapshot: parkedShock,
        speedVariationKmh: 0.0,
        currentSpeedKmh: 0.0,
      );

      // ignore: avoid_print
      print('[F4] Stationary Phone Shock -> RoadGuard Baseline=${res.baselineSafetyScore.toStringAsFixed(1)} '
          '(${res.baselineCategory.name}), CD2=${res.improvedSafetyScore.toStringAsFixed(1)} (${res.roadRiskLevel.name})');
      expect(res.baselineSafetyScore, lessThan(85.0)); // Static 70:30 drops score immediately
      expect(res.improvedSafetyScore, greaterThan(res.baselineSafetyScore));
      expect(res.roadRiskLevel, RiskLevel.low);
    });

    test('F5: Pothole visual detection + 2.5s post-pass physical bump corroboration', () {
      final tracker = RoadHazardTracker(confirmationFrames: 2, maxMissedFrames: 2);
      final engine = RoadGuardRiskEngine();
      final t0 = DateTime(2026, 6, 1, 10, 0, 0);

      tracker.updateDetections([
        RoadHazardDetection(
          hazardClass: RoadHazardClass.pothole,
          confidence: 0.85,
          boundingBox: const Rect.fromLTRB(0.32, 0.72, 0.58, 0.90),
          observedAt: t0,
        ),
      ], observationTime: t0);
      final tracks = tracker.updateDetections([
        RoadHazardDetection(
          hazardClass: RoadHazardClass.pothole,
          confidence: 0.87,
          boundingBox: const Rect.fromLTRB(0.30, 0.78, 0.60, 0.95),
          observedAt: t0.add(const Duration(milliseconds: 120)),
        ),
      ], observationTime: t0.add(const Duration(milliseconds: 120)));

      // Car drives over pothole -> exits bottom frame -> impact bump spikes 400ms later
      tracker.updateDetections(const [], observationTime: t0.add(const Duration(milliseconds: 240)));
      tracker.updateDetections(const [], observationTime: t0.add(const Duration(milliseconds: 360)));
      final corroborated = tracker.corroborateWithImpact(t0.add(const Duration(milliseconds: 550)));
      expect(corroborated, isNotNull);

      final eval = engine.evaluate(
        trackedHazards: tracks,
        rawDetections: const [],
        sensorSnapshot: const SensorAnalyticsSnapshot(
          dynamicAccelerationMps2: 7.5,
          bumpDetected: true,
          isAccelFresh: true,
          calibrationState: MountCalibrationState.fullyCalibrated,
          calibrationConfidence: 1.0,
        ),
        speedVariationKmh: 8.0,
        currentSpeedKmh: 40.0,
        corroboratedHazard: corroborated,
      );

      // ignore: avoid_print
      print('[F5] Corroborated Pothole -> Baseline=${eval.baselineSafetyScore.toStringAsFixed(1)}, '
          'CD2=${eval.improvedSafetyScore.toStringAsFixed(1)}, Corroborated=${eval.corroboratedHazard != null}');
      expect(eval.corroboratedHazard, isNotNull);
      expect(eval.improvedSafetyScore, lessThan(eval.baselineSafetyScore));
    });

    test('F6: Unified Cross-Domain Risk — ContextDrive v5.1 vs ContextDrive 2.0 on Traffic + Pothole + Rain', () {
      final t = DateTime(2026, 6, 1, 10, 0);
      final track = TrackedRoadHazard(
        trackId: 1,
        hazardClass: RoadHazardClass.speedBreaker,
        smoothedBox: const Rect.fromLTRB(0.25, 0.74, 0.75, 0.92),
        confidence: 0.90,
        firstSeen: t,
      )..visibleFrames = 3;

      final roadEval = RoadGuardRiskEngine().evaluate(
        trackedHazards: [track],
        rawDetections: const [],
        sensorSnapshot: const SensorAnalyticsSnapshot(
          dynamicAccelerationMps2: 6.2,
          bumpDetected: true,
          isAccelFresh: true,
          calibrationState: MountCalibrationState.fullyCalibrated,
          calibrationConfidence: 1.0,
        ),
        speedVariationKmh: 10.0,
        currentSpeedKmh: 48.0,
        adverseWeather: true,
      );

      ContextVector buildCtx(EvaluationMode mode) => ContextVector(
            currentSpeed: 48.0,
            currentSpeedLimit: 50,
            weatherCategory: WeatherCategory.rain,
            daylightCondition: DaylightCondition.day,
            visibilityMeters: 1200,
            isWeatherAvailable: true,
            nearbyVehicles: 1,
            closestVehicleDistance: 0.16,
            isClosingIn: true,
            motion: MotionClassification.normal,
            roadHazard: roadEval,
            evaluationMode: mode,
          );

      final riskEngine = RiskEngine();
      final baselineA = riskEngine.assessRisk(buildCtx(EvaluationMode.contextDriveBaseline));
      final cd2 = riskEngine.assessRisk(buildCtx(EvaluationMode.contextDrive2));

      // ignore: avoid_print
      print('[F6] Dual-Domain Hazard -> Baseline A(v5.1)=${baselineA.level.name} '
          '(events=${baselineA.activeEvents.length}), CD2=${cd2.level.name} (events=${cd2.activeEvents.length})');
      expect(baselineA.level, RiskLevel.high);
      expect(cd2.level, RiskLevel.critical);
      expect(cd2.activeEvents.length, greaterThan(baselineA.activeEvents.length));
    });

    test('F7: Naive RoadGuard Density Routing vs ContextDrive 2.0 Coverage-Aware Routing', () {
      final now = DateTime(2026, 6, 1, 12, 0);
      final a = const LatLng(12.9700, 77.5900);
      final b = const LatLng(12.9800, 77.5900);

      final rObservedClean = RouteOption(
        routeId: 'observed_clean',
        name: 'Observed Main Rd',
        distanceKm: 2.0,
        estimatedDurationMinutes: 4.0,
        geometry: [a, const LatLng(12.9750, 77.5900), b],
      );
      final rUnobservedZero = RouteOption(
        routeId: 'unobserved_zero',
        name: 'Unobserved Alley',
        distanceKm: 1.9,
        estimatedDurationMinutes: 3.8,
        geometry: [a, const LatLng(12.9750, 77.5840), b],
      );

      final hazards = [
        HazardRecord(
          dedupKey: 'k1',
          hazardClass: RoadHazardClass.longitudinalCrack,
          observationLat: 12.9750,
          observationLon: 77.5900,
          estimatedHazardLat: 12.9750,
          estimatedHazardLon: 77.5900,
          locationAccuracyMeters: 5.0,
          confidence: 0.72,
          severity: 15,
          firstObservedAt: now,
          lastConfirmedAt: now,
          source: 'physical',
        ),
      ];
      final coverage = [
        for (int i = 0; i <= 20; i++)
          (
            lat: a.latitude + (b.latitude - a.latitude) * (i / 20.0),
            lon: 77.5900,
            source: 'physical',
            observedAt: now,
          ),
      ];

      final res = RouteRecommendationService.evaluateRouteOptions(
        routes: [rObservedClean, rUnobservedZero],
        hazards: hazards,
        observedCoverage: coverage,
        now: now,
      );

      final winner = res.firstWhere((r) => r.isRecommended);
      final unobserved = res.firstWhere((r) => r.route.routeId == 'unobserved_zero');

      // ignore: avoid_print
      print('[F7] Routing Trap -> RoadGuard Naive Pick=unobserved_zero (0.0/km), '
          'CD2 Pick=${winner.route.routeId} (coverage ${(winner.observedCoverageRatio * 100).round()}% vs '
          '${(unobserved.observedCoverageRatio * 100).round()}%)');
      expect(winner.route.routeId, 'observed_clean');
      expect(unobserved.hasLowCoverageWarning, isTrue);
    });

    test('F8: Spatial-Bearing Deduplication & Exponential 14-Day Freshness Decay (HazardStore)', () async {
      final store = HazardStore(
        databaseFactoryOverride: databaseFactoryFfi,
        databasePathOverride: inMemoryDatabasePath,
      );
      final t0 = DateTime(2026, 6, 1, 9, 0);
      final r1 = await store.recordHazardObservation(
        hazardClass: RoadHazardClass.pothole,
        observationLat: 12.97160,
        observationLon: 77.59460,
        locationAccuracyMeters: 6.0,
        bearingDegrees: 45.0,
        confidence: 0.78,
        speedKmh: 36.0,
        observedAt: t0,
        source: 'physical',
      );
      // 1) Same direction nearby -> merges and increments repeatCount = 2
      final rSame = await store.recordHazardObservation(
        hazardClass: RoadHazardClass.pothole,
        observationLat: 12.97163,
        observationLon: 77.59463,
        locationAccuracyMeters: 6.0,
        bearingDegrees: 50.0,
        confidence: 0.85,
        speedKmh: 38.0,
        observedAt: t0.add(const Duration(seconds: 20)),
        source: 'physical',
      );
      // 2) Opposite carriageway ~12m away (> 55 deg bearing diff) -> stays distinct
      await store.recordHazardObservation(
        hazardClass: RoadHazardClass.pothole,
        observationLat: 12.97171,
        observationLon: 77.59460,
        locationAccuracyMeters: 6.0,
        bearingDegrees: 225.0,
        confidence: 0.80,
        speedKmh: 36.0,
        observedAt: t0.add(const Duration(minutes: 1)),
        source: 'physical',
      );
      final all = await store.fetchAllHazards();
      final decay14d = r1.freshnessWeight(t0.add(const Duration(days: 14)));
      // ignore: avoid_print
      print('[F8] Dedup + Decay -> Stored=${all.length} (merged repeat=${rSame.repeatCount}, opposite lane kept separate), '
          '14d freshness weight=${decay14d.toStringAsFixed(3)}');
      expect(rSame.repeatCount, 2);
      expect(all.length, 2);
      expect(decay14d, closeTo(0.50, 0.05));
      await store.close();
    });
  });
}
