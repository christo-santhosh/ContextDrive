import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';

import 'package:app/engine/risk_engine.dart';
import 'package:app/engine/roadguard_risk_engine.dart';
import 'package:app/engine/temporal_risk_memory.dart';
import 'package:app/models/context_vector.dart';
import 'package:app/models/road_hazard.dart';
import 'package:app/services/imu_service.dart';

void main() {
  group('Unified RiskEngine Cross-Domain & EvaluationMode Tests', () {
    final engine = RiskEngine();

    test('High traffic hazard without road hazards produces High traffic and Safe road score', () {
      final ctx = ContextVector(
        currentSpeed: 55.0,
        currentSpeedLimit: 60,
        weatherCategory: WeatherCategory.rain,
        daylightCondition: DaylightCondition.day,
        visibilityMeters: 1500,
        isWeatherAvailable: true,
        nearbyVehicles: 1,
        closestVehicleDistance: 0.14,
        isClosingIn: true,
        motion: MotionClassification.normal,
        roadHazard: RoadHazardAssessment.clear,
      );

      final res = engine.assessRisk(ctx);
      expect(res.level, RiskLevel.high);
      expect(res.trafficRiskLevel, RiskLevel.high);
      expect(res.roadRiskLevel, RiskLevel.low);
      expect(res.roadSafetyScore, 100.0);
    });

    test('Confirmed pothole + impact with empty traffic elevates road risk cleanly', () {
      final t = DateTime(2026, 5, 1, 10, 0);
      final roadTrack = TrackedRoadHazard(
        trackId: 1,
        hazardClass: RoadHazardClass.pothole,
        smoothedBox: const Rect.fromLTRB(0.35, 0.72, 0.60, 0.90),
        confidence: 0.88,
        firstSeen: t,
      )..visibleFrames = 3
       ..corroboratedByImpact = true;

      final rgEngine = RoadGuardRiskEngine();
      final roadAssessment = rgEngine.evaluate(
        trackedHazards: [roadTrack],
        rawDetections: const [],
        sensorSnapshot: const SensorAnalyticsSnapshot(
          dynamicAccelerationMps2: 7.0,
          bumpDetected: true,
          isAccelFresh: true,
          calibrationState: MountCalibrationState.fullyCalibrated,
          calibrationConfidence: 1.0,
        ),
        speedVariationKmh: 9.0,
        currentSpeedKmh: 44.0,
        corroboratedHazard: roadTrack,
      );

      final ctx = ContextVector(
        currentSpeed: 44.0,
        currentSpeedLimit: 50,
        weatherCategory: WeatherCategory.clear,
        daylightCondition: DaylightCondition.day,
        visibilityMeters: 10000,
        isWeatherAvailable: true,
        nearbyVehicles: 0,
        closestVehicleDistance: 1.0,
        isClosingIn: false,
        motion: MotionClassification.normal,
        roadHazard: roadAssessment,
      );

      // Proposed ContextDrive 2.0 escalates unified level from RoadGuard evidence
      final cd2 = engine.assessRisk(ctx);
      expect(cd2.level, anyOf(RiskLevel.high, RiskLevel.critical));
      expect(cd2.roadRiskLevel, anyOf(RiskLevel.high, RiskLevel.critical));
      expect(cd2.roadSafetyScore, lessThan(45.0));

      // Baseline A (ContextDrive v5.1) ignores RoadGuard domain completely
      final baselineA = engine.assessRisk(
        ContextVector(
          currentSpeed: 44.0,
          currentSpeedLimit: 50,
          weatherCategory: WeatherCategory.clear,
          daylightCondition: DaylightCondition.day,
          visibilityMeters: 10000,
          isWeatherAvailable: true,
          nearbyVehicles: 0,
          closestVehicleDistance: 1.0,
          isClosingIn: false,
          motion: MotionClassification.normal,
          roadHazard: roadAssessment,
          evaluationMode: EvaluationMode.contextDriveBaseline,
        ),
      );
      expect(baselineA.level, RiskLevel.low);
    });

    test('Simultaneous closing traffic + acute pothole + rain escalates cleanly to Critical', () {
      final t = DateTime(2026, 5, 1, 10, 0);
      final roadTrack = TrackedRoadHazard(
        trackId: 2,
        hazardClass: RoadHazardClass.speedBreaker,
        smoothedBox: const Rect.fromLTRB(0.25, 0.74, 0.75, 0.90),
        confidence: 0.90,
        firstSeen: t,
      )..visibleFrames = 3;

      final roadAssessment = RoadGuardRiskEngine().evaluate(
        trackedHazards: [roadTrack],
        rawDetections: const [],
        sensorSnapshot: const SensorAnalyticsSnapshot(
          dynamicAccelerationMps2: 5.5,
          isAccelFresh: true,
          calibrationState: MountCalibrationState.fullyCalibrated,
          calibrationConfidence: 1.0,
        ),
        speedVariationKmh: 8.0,
        currentSpeedKmh: 50.0,
        adverseWeather: true,
      );

      final ctx = ContextVector(
        currentSpeed: 50.0,
        currentSpeedLimit: 50,
        weatherCategory: WeatherCategory.rain,
        daylightCondition: DaylightCondition.night,
        visibilityMeters: 900,
        isWeatherAvailable: true,
        nearbyVehicles: 1,
        nearbyVrus: 1,
        closestVehicleDistance: 0.16,
        isClosingIn: true,
        motion: MotionClassification.normal,
        roadHazard: roadAssessment,
        tempoRisk: TemporalRiskAssessment(
          sceneState: const TempoSceneState(
            objectCount: 2,
            corridorObjectCount: 2,
            sceneDensity: 0.4,
            maxRisk: 0.78,
            calibratedThreshold: 0.56,
            warningHypothesis: 3,
            warningAge: 3,
            warningActive: true,
            warningLevel: TempoWarningLevel.high,
            estimatedMemoryBytes: 832,
          ),
          entities: const [],
          interactions: const {},
        ),
      );

      final res = engine.assessRisk(ctx);
      expect(res.level, RiskLevel.critical);
      expect(res.activeEvents.length, greaterThanOrEqualTo(2));
    });
  });
}
