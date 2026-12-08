import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';

import 'package:app/engine/roadguard_risk_engine.dart';
import 'package:app/managers/road_hazard_tracker.dart';
import 'package:app/models/context_vector.dart';
import 'package:app/models/road_hazard.dart';
import 'package:app/services/imu_service.dart';
import 'package:app/services/road_hazard_detector_service.dart';

void main() {
  group('RoadGuard 5-Class Ontology, Tracker & Fusion Engine', () {
    test('Class metadata preserves RoadGuard severities and actual TFLite indices', () {
      expect(RoadHazardClass.speedBreaker.baselineSeverity, 25);
      expect(RoadHazardClass.pothole.baselineSeverity, 20);
      expect(RoadHazardClass.alligatorCrack.baselineSeverity, 15);
      expect(RoadHazardClass.longitudinalCrack.baselineSeverity, 15);
      expect(RoadHazardClass.transverseCrack.baselineSeverity, 15);

      expect(RoadHazardClassMetadata.fromModelClassIndex(0), RoadHazardClass.longitudinalCrack);
      expect(RoadHazardClassMetadata.fromModelClassIndex(1), RoadHazardClass.transverseCrack);
      expect(RoadHazardClassMetadata.fromModelClassIndex(2), RoadHazardClass.alligatorCrack);
      expect(RoadHazardClassMetadata.fromModelClassIndex(3), RoadHazardClass.pothole);
      expect(RoadHazardClassMetadata.fromModelClassIndex(4), RoadHazardClass.speedBreaker);
    });

    test('Exact RoadGuard baseline 50:20:30, 70:30 fusion and 0-100 category bands', () {
      final engine = RoadGuardRiskEngine();
      final t = DateTime(2026, 5, 1);

      final rVis = engine.computeBaselineVisualRisk([
        RoadHazardDetection(
          hazardClass: RoadHazardClass.speedBreaker,
          confidence: 0.80,
          boundingBox: const Rect.fromLTRB(0.2, 0.7, 0.8, 0.9),
          observedAt: t,
        ),
      ]);
      // (25 * 0.8) / 25 = 0.80
      expect(rVis, closeTo(0.80, 1e-6));

      final rSens = engine.computeBaselineSensorRisk(
        dynamicAccelerationMps2: 6.0,
        gyroMagnitudeRadSec: 2.0,
        speedVariationKmh: 15.0,
      );
      expect(rSens, closeTo(1.0, 1e-6));

      final fused = engine.computeBaselineFusion(visualRisk: rVis, sensorRisk: rSens);
      // 0.70 * 0.80 + 0.30 * 1.0 = 0.86 -> SafetyScore = 14.0 -> Extreme Risk
      expect(fused.totalRisk, closeTo(0.86, 1e-6));
      expect(fused.safetyScore, closeTo(14.0, 1e-4));
      expect(fused.category, RoadGuardSafetyCategory.extremeRisk);
    });

    test('RoadHazardTracker requires confirmation frames and corroborates impact after pass', () {
      final tracker = RoadHazardTracker(confirmationFrames: 2, maxMissedFrames: 2);
      final t0 = DateTime(2026, 5, 1, 10, 0, 0);

      // Frame 1: near bottom edge
      var tracks = tracker.updateDetections([
        RoadHazardDetection(
          hazardClass: RoadHazardClass.pothole,
          confidence: 0.82,
          boundingBox: const Rect.fromLTRB(0.35, 0.65, 0.55, 0.80),
          observedAt: t0,
        ),
      ], observationTime: t0);
      expect(tracks.first.isConfirmed, isFalse);
      expect(tracker.shouldWarn(tracks.first, t0), isFalse);

      // Frame 2: slightly lower as vehicle approaches
      final t1 = t0.add(const Duration(milliseconds: 120));
      tracks = tracker.updateDetections([
        RoadHazardDetection(
          hazardClass: RoadHazardClass.pothole,
          confidence: 0.86,
          boundingBox: const Rect.fromLTRB(0.34, 0.72, 0.56, 0.88),
          observedAt: t1,
        ),
      ], observationTime: t1);
      expect(tracks.length, 1);
      expect(tracks.first.isConfirmed, isTrue);
      expect(tracker.shouldWarn(tracks.first, t1), isTrue);

      // Disappears under hood for 2+ frames -> enters recentlyPassed
      tracker.updateDetections(const [], observationTime: t1.add(const Duration(milliseconds: 150)));
      tracker.updateDetections(const [], observationTime: t1.add(const Duration(milliseconds: 300)));

      final corroborated = tracker.corroborateWithImpact(t1.add(const Duration(milliseconds: 600)));
      expect(corroborated, isNotNull);
      expect(corroborated!.corroboratedByImpact, isTrue);
    });

    test('Quality-aware fusion suppresses false risk when phone is stationary or uncalibrated', () {
      final engine = RoadGuardRiskEngine();
      final uncalSnapshot = const SensorAnalyticsSnapshot(
        dynamicAccelerationMps2: 7.5,
        gyroMagnitudeRadSec: 2.2,
        calibrationState: MountCalibrationState.uncalibrated,
        calibrationConfidence: 0.0,
        isAccelFresh: true,
        isGyroFresh: true,
      );

      final res = engine.evaluate(
        trackedHazards: const [],
        rawDetections: const [],
        sensorSnapshot: uncalSnapshot,
        speedVariationKmh: 0.0,
        currentSpeedKmh: 0.0, // stationary
      );
      expect(res.roadRiskLevel, RiskLevel.low);
      expect(res.improvedSafetyScore, greaterThan(res.baselineSafetyScore));
      expect(res.sensorQualityNote, isNotNull);
    });

    test('parseDetectionMaps un-maps bottom ROI coordinates to full normalized frame', () {
      final t0 = DateTime(2026, 5, 1);
      final parsed = RoadHazardDetectorService.parseDetectionMaps(
        [
          {
            'classIndex': 3,
            'className': 'Pothole',
            'confidence': 0.84,
            'normalizedBox': {'left': 0.25, 'top': 0.50, 'right': 0.55, 'bottom': 0.90},
          }
        ],
        observationTime: t0,
        roiTopNormalized: 0.30,
        roiHeightNormalized: 0.70,
      );
      expect(parsed.length, 1);
      expect(parsed.first.hazardClass, RoadHazardClass.pothole);
      // top = 0.30 + 0.50 * 0.70 = 0.65; bottom = 0.30 + 0.90 * 0.70 = 0.93
      expect(parsed.first.boundingBox.top, closeTo(0.65, 1e-6));
      expect(parsed.first.boundingBox.bottom, closeTo(0.93, 1e-6));
    });
  });
}
