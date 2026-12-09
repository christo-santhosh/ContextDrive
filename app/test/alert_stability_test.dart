import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:app/engine/risk_engine.dart';
import 'package:app/engine/roadguard_risk_engine.dart';
import 'package:app/engine/temporal_risk_memory.dart';
import 'package:app/managers/risk_manager.dart';
import 'package:app/managers/road_hazard_tracker.dart';
import 'package:app/models/context_vector.dart';
import 'package:app/models/detected_object.dart';
import 'package:app/models/road_hazard.dart';
import 'package:app/services/carla_demo_service.dart';
import 'package:app/services/gps_service.dart';
import 'package:app/services/imu_service.dart';
import 'package:app/services/time_context_service.dart';
import 'package:app/services/weather_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final spokenLog = <String>[];

  setUpAll(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('dev.fluttercommunity.plus/sensors/method'),
      (call) async => null,
    );
  });

  setUp(() {
    spokenLog.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('contextdrive/voice_alerts'),
      (call) async {
        if (call.method == 'speak') {
          final args = call.arguments as Map<dynamic, dynamic>?;
          spokenLog.add('${args?['message']}');
        }
        return null;
      },
    );
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('contextdrive/voice_alerts'), null);
  });

  RiskManager makeRiskManager() => RiskManager(
        GpsService(),
        WeatherService(),
        TimeContextService(),
        CarlaDemoService(),
      )..persistenceEnabled = false;

  ContextVector buildTrafficContext({
    required EvaluationMode mode,
    required TempoWarningLevel tempoLevel,
    required double tempoScore,
    String rateText = 'slowly',
    bool near = true,
    bool closing = true,
    MotionClassification motion = MotionClassification.normal,
    RoadHazardAssessment? roadHazard,
  }) {
    final t = DateTime(2026, 12, 8, 12, 0);
    final entity = TemporalEntityState(
      trackId: 1,
      objectClass: 'car',
      objectType: RoadObjectType.roadVehicle,
      firstSeen: t.subtract(const Duration(seconds: 2)),
      lastSeen: t,
      visibleFrames: 6,
      missedFrames: 0,
      capacity: 10,
      status: EntityInteractionStatus.approaching,
      inForwardCorridor: true,
    );
    final tempo = TemporalRiskAssessment(
      sceneState: TempoSceneState(
        objectCount: 1,
        corridorObjectCount: 1,
        sceneDensity: 0.2,
        maxRisk: tempoScore,
        calibratedThreshold: 0.56,
        warningHypothesis: tempoLevel == TempoWarningLevel.safe ? 0 : 1,
        warningAge: tempoLevel == TempoWarningLevel.safe ? 0 : 4,
        warningActive: tempoLevel != TempoWarningLevel.safe,
        warningLevel: tempoLevel,
        estimatedMemoryBytes: 320,
      ),
      entities: [entity],
      interactions: const {},
      highestRiskEntity: entity,
      explanation: tempoLevel == TempoWarningLevel.safe
          ? null
          : StructuredTrafficExplanation(
              levelLabel: tempoLevel == TempoWarningLevel.high ? 'HIGH' : 'MED',
              direction: 'front',
              objectClass: 'car',
              rateCategory: rateText,
              closureRateNormalizedPerSec: 0.2,
              closureRatePxPerSec: 120,
              durationSeconds: 1.5,
              meanConfidence: 0.90,
              summary: 'MED risk: front car closing $rateText, tracked for 1.5 s (conf: 0.90).',
            ),
    );
    return ContextVector(
      currentSpeed: 50.0,
      currentSpeedLimit: 40, // triggers speeding (Moderate) simultaneously
      weatherCategory: WeatherCategory.clear,
      daylightCondition: DaylightCondition.day,
      visibilityMeters: 10000,
      isWeatherAvailable: true,
      nearbyVehicles: 1,
      closestVehicleDistance: near ? 0.25 : 0.60,
      isClosingIn: closing,
      isVisualApproachDeveloping: closing,
      motion: motion,
      tempoRisk: tempo,
      roadHazard: roadHazard,
      evaluationMode: mode,
    );
  }

  group('Alert Stability Fixes (ContextDrive 2.0)', () {
    test('Removes duplicate legacy traffic candidates and sorts equal severities deterministically', () {
      final engine = RiskEngine();
      final res = engine.assessRisk(
        buildTrafficContext(
          mode: EvaluationMode.contextDrive2,
          tempoLevel: TempoWarningLevel.caution,
          tempoScore: 0.58,
          near: false, // Moderate Hard braking ties Moderate TempoRisk & Moderate Speeding
          motion: MotionClassification.hardBraking,
        ),
      );

      // Should only contain TempoRisk's traffic event (not duplicate legacy closing events),
      // and deterministic tie-breaker places traffic ahead of motion and environment.
      expect(res.activeEvents, contains('Temporal collision anticipation'));
      expect(res.activeEvents, isNot(contains('Tracked vehicle is closing in')));
      expect(res.activeEvents, isNot(contains('Tracked vehicle closing in')));
      expect(res.primaryReason, 'Temporal collision anticipation');
      expect(res.primaryDomain, 'traffic');
    });

    test('One-frame crack updates safety score without entering interruptive headline alert', () {
      final t0 = DateTime(2026, 12, 8, 12, 0);
      final tracker = RoadHazardTracker(confirmationFrames: 2);
      final tracks = tracker.updateDetections([
        RoadHazardDetection(
          hazardClass: RoadHazardClass.longitudinalCrack,
          confidence: 0.78,
          boundingBox: const Rect.fromLTRB(0.30, 0.72, 0.55, 0.88),
          observedAt: t0,
        ),
      ], observationTime: t0);

      final roadEval = RoadGuardRiskEngine().evaluate(
        trackedHazards: tracks,
        rawDetections: const [],
        sensorSnapshot: const SensorAnalyticsSnapshot(isAccelFresh: true),
        speedVariationKmh: 1.0,
        currentSpeedKmh: 35.0,
      );

      final assessment = RiskEngine().assessRisk(
        ContextVector(
          currentSpeed: 35.0,
          currentSpeedLimit: 60,
          weatherCategory: WeatherCategory.clear,
          daylightCondition: DaylightCondition.day,
          visibilityMeters: 10000,
          isWeatherAvailable: true,
          nearbyVehicles: 0,
          closestVehicleDistance: 1.0,
          isClosingIn: false,
          motion: MotionClassification.normal,
          roadHazard: roadEval,
          evaluationMode: EvaluationMode.contextDrive2,
        ),
      );

      // Safety score & road summary reflect detection, while interruptive alert stays Low
      expect(assessment.roadSafetyScore, lessThan(100.0));
      expect(assessment.roadSummary, contains('Longitudinal Crack'));
      expect(assessment.level, RiskLevel.low);
      expect(assessment.activeEvents, isNot(contains('Longitudinal Crack detected')));
    });

    test('Persistent pothole (2+ frames) enters headline alert while passive crack stays quiet', () {
      final t0 = DateTime(2026, 12, 8, 12, 0);
      final tracker = RoadHazardTracker(confirmationFrames: 2);
      tracker.updateDetections([
        RoadHazardDetection(
          hazardClass: RoadHazardClass.pothole,
          confidence: 0.85,
          boundingBox: const Rect.fromLTRB(0.35, 0.72, 0.58, 0.86),
          observedAt: t0,
        ),
      ], observationTime: t0);
      final tracks = tracker.updateDetections([
        RoadHazardDetection(
          hazardClass: RoadHazardClass.pothole,
          confidence: 0.88,
          boundingBox: const Rect.fromLTRB(0.34, 0.76, 0.60, 0.92),
          observedAt: t0.add(const Duration(milliseconds: 120)),
        ),
      ], observationTime: t0.add(const Duration(milliseconds: 120)));

      final roadEval = RoadGuardRiskEngine().evaluate(
        trackedHazards: tracks,
        rawDetections: const [],
        sensorSnapshot: const SensorAnalyticsSnapshot(isAccelFresh: true),
        speedVariationKmh: 3.0,
        currentSpeedKmh: 45.0,
      );

      final assessment = RiskEngine().assessRisk(
        ContextVector(
          currentSpeed: 45.0,
          currentSpeedLimit: 60,
          weatherCategory: WeatherCategory.clear,
          daylightCondition: DaylightCondition.day,
          visibilityMeters: 10000,
          isWeatherAvailable: true,
          nearbyVehicles: 0,
          closestVehicleDistance: 1.0,
          isClosingIn: false,
          motion: MotionClassification.normal,
          roadHazard: roadEval,
          evaluationMode: EvaluationMode.contextDrive2,
        ),
      );

      expect(assessment.level, anyOf(RiskLevel.high, RiskLevel.critical));
      expect(assessment.primaryReason, 'Pothole detected');
      expect(assessment.primaryDomain, 'road');
    });

    test('Minor primaryReason wording changes do not reset pending confirmation or spam TTS', () {
      final rm = makeRiskManager();
      addTearDown(rm.dispose);
      final t0 = DateTime(2026, 12, 8, 12, 0, 0);

      final first = const RiskAssessment(
        level: RiskLevel.moderate,
        trafficRiskLevel: RiskLevel.moderate,
        trafficRiskScore: 0.58,
        dataQualityStatus: AssessmentDataQuality.good,
        whatHappened: 'car closing slowly',
        whyExplanation: '',
        recommendation: 'Keep distance.',
        primaryReason: 'Temporal collision anticipation',
        primaryDomain: 'traffic',
      );
      final rewordedSameDomain = first.copyWith(
        whatHappened: 'car closing at moderate speed',
        primaryReason: 'Vulnerable road user approaching',
      );

      rm.processAssessmentForTesting(first, now: t0);
      expect(rm.currentAssessment.level, RiskLevel.low); // waiting 250ms confirmation

      // At +150ms, wording/title shifts within same Moderate + traffic domain -> must NOT reset timer!
      rm.processAssessmentForTesting(rewordedSameDomain, now: t0.add(const Duration(milliseconds: 150)));
      // At +280ms (>= 250ms since t0!), confirms cleanly because _pendingSince was preserved
      rm.processAssessmentForTesting(rewordedSameDomain, now: t0.add(const Duration(milliseconds: 280)));
      expect(rm.currentAssessment.level, RiskLevel.moderate);
      expect(spokenLog.length, 1);
    });

    test('2.5s dwell holds equal-severity domain swaps while High-to-Critical & collision jump interrupt', () {
      final rm = makeRiskManager();
      addTearDown(rm.dispose);
      final t0 = DateTime(2026, 12, 8, 12, 0, 0);

      final modTraffic = const RiskAssessment(
        level: RiskLevel.moderate,
        trafficRiskLevel: RiskLevel.moderate,
        trafficRiskScore: 0.56,
        dataQualityStatus: AssessmentDataQuality.good,
        whatHappened: 'Car closing.',
        whyExplanation: '',
        recommendation: 'Increase distance.',
        primaryReason: 'Temporal collision anticipation',
        primaryDomain: 'traffic',
      );
      final modSpeeding = const RiskAssessment(
        level: RiskLevel.moderate,
        dataQualityStatus: AssessmentDataQuality.good,
        whatHappened: 'Speed limit exceeded.',
        whyExplanation: '',
        recommendation: 'Slow down.',
        primaryReason: 'Speed limit exceeded',
        primaryDomain: 'environment',
      );
      final highTraffic = const RiskAssessment(
        level: RiskLevel.high,
        trafficRiskLevel: RiskLevel.high,
        trafficRiskScore: 0.72,
        dataQualityStatus: AssessmentDataQuality.good,
        whatHappened: 'Car approaching fast.',
        whyExplanation: '',
        recommendation: 'Prepare to brake.',
        primaryReason: 'Temporal collision anticipation',
        primaryDomain: 'traffic',
      );
      final critTraffic = const RiskAssessment(
        level: RiskLevel.critical,
        trafficRiskLevel: RiskLevel.critical,
        trafficRiskScore: 0.88,
        dataQualityStatus: AssessmentDataQuality.good,
        whatHappened: 'Imminent collision.',
        whyExplanation: '',
        recommendation: 'Brake immediately.',
        primaryReason: 'Temporal collision anticipation',
        primaryDomain: 'traffic',
      );

      // Confirm Moderate traffic at t0 + 300ms
      rm.processAssessmentForTesting(modTraffic, now: t0);
      rm.processAssessmentForTesting(modTraffic, now: t0.add(const Duration(milliseconds: 300)));
      expect(rm.currentAssessment.primaryDomain, 'traffic');
      expect(spokenLog.length, 1);

      // At t0 + 1.0s (inside 2.5s dwell), equal-severity Speeding must NOT hijack banner
      rm.processAssessmentForTesting(modSpeeding, now: t0.add(const Duration(milliseconds: 1000)));
      rm.processAssessmentForTesting(modSpeeding, now: t0.add(const Duration(milliseconds: 1600)));
      expect(rm.currentAssessment.primaryReason, 'Temporal collision anticipation');
      expect(spokenLog.length, 1);

      // Genuine escalation Moderate -> High interrupts 2.5s dwell immediately after confirmation delay
      rm.processAssessmentForTesting(highTraffic, now: t0.add(const Duration(milliseconds: 1800)));
      rm.processAssessmentForTesting(highTraffic, now: t0.add(const Duration(milliseconds: 2100)));
      expect(rm.currentAssessment.level, RiskLevel.high);
      expect(spokenLog.length, 2);

      // Genuine High -> Critical interrupts dwell too
      rm.processAssessmentForTesting(critTraffic, now: t0.add(const Duration(milliseconds: 2300)));
      rm.processAssessmentForTesting(critTraffic, now: t0.add(const Duration(milliseconds: 2550)));
      expect(rm.currentAssessment.level, RiskLevel.critical);
      expect(spokenLog.length, 3);
    });

    test('Temporary missed detections hold during clear grace then clear while preserving TTS cooldown', () {
      final rm = makeRiskManager();
      addTearDown(rm.dispose);
      final t0 = DateTime(2026, 12, 8, 12, 0, 0);

      final modTraffic = const RiskAssessment(
        level: RiskLevel.moderate,
        trafficRiskLevel: RiskLevel.moderate,
        trafficRiskScore: 0.58,
        dataQualityStatus: AssessmentDataQuality.good,
        whatHappened: 'Car closing.',
        whyExplanation: '',
        recommendation: 'Keep distance.',
        primaryReason: 'Temporal collision anticipation',
        primaryDomain: 'traffic',
      );
      final lowClear = const RiskAssessment(
        level: RiskLevel.low,
        dataQualityStatus: AssessmentDataQuality.good,
        whatHappened: 'Clear.',
        whyExplanation: '',
        recommendation: 'Drive safely.',
        primaryReason: 'Clear',
      );

      // Activate Moderate at t=0.3s (dwell until 2.8s, cooldown until 3.3s)
      rm.processAssessmentForTesting(modTraffic, now: t0);
      rm.processAssessmentForTesting(modTraffic, now: t0.add(const Duration(milliseconds: 300)));
      expect(rm.currentAssessment.level, RiskLevel.moderate);
      expect(spokenLog.length, 1);

      // Brief 1-frame missed detection at t=3.5s -> stays active during clear grace
      rm.processAssessmentForTesting(lowClear, now: t0.add(const Duration(milliseconds: 3500)));
      expect(rm.currentAssessment.level, RiskLevel.moderate);

      // Sustained low >= 900ms clears cleanly at t=4.5s
      rm.processAssessmentForTesting(lowClear, now: t0.add(const Duration(milliseconds: 4500)));
      expect(rm.currentAssessment.level, RiskLevel.low);

      // Re-entering at Moderate inside 12s TTS cooldown shows visual banner cleanly WITHOUT re-speaking
      rm.processAssessmentForTesting(modTraffic, now: t0.add(const Duration(milliseconds: 5000)));
      rm.processAssessmentForTesting(modTraffic, now: t0.add(const Duration(milliseconds: 5300)));
      expect(rm.currentAssessment.level, RiskLevel.moderate);
      expect(spokenLog.length, 1);
    });

    test('All three EvaluationModes remain distinct and Baseline A/B behavior is preserved', () {
      final engine = RiskEngine();
      final t = DateTime(2026, 12, 8, 12, 0);
      final crackTrack = TrackedRoadHazard(
        trackId: 9,
        hazardClass: RoadHazardClass.longitudinalCrack,
        smoothedBox: const Rect.fromLTRB(0.3, 0.72, 0.55, 0.88),
        confidence: 0.85,
        firstSeen: t,
      )..visibleFrames = 3;
      final roadEval = RoadGuardRiskEngine().evaluate(
        trackedHazards: [crackTrack],
        rawDetections: const [],
        sensorSnapshot: const SensorAnalyticsSnapshot(isAccelFresh: true),
        speedVariationKmh: 2.0,
        currentSpeedKmh: 40.0,
      );

      // Baseline A: legacy v5.1 rules only (ignores TempoRisk & RoadGuard)
      final baseA = engine.assessRisk(
        buildTrafficContext(
          mode: EvaluationMode.contextDriveBaseline,
          tempoLevel: TempoWarningLevel.caution,
          tempoScore: 0.60,
          roadHazard: roadEval,
        ),
      );
      expect(baseA.primaryReason, 'Tracked vehicle is closing in');
      expect(baseA.activeEvents, isNot(contains('Temporal collision anticipation')));

      // Baseline B: exact paper baselines still include RoadGuard crack candidate & legacy rules untouched
      final baseB = engine.assessRisk(
        buildTrafficContext(
          mode: EvaluationMode.paperBaselines,
          tempoLevel: TempoWarningLevel.safe,
          tempoScore: 0.20,
          closing: false,
          near: false,
          roadHazard: roadEval,
        ),
      );
      expect(baseB.activeEvents, contains('Longitudinal Crack detected'));

      // ContextDrive 2.0: suppresses duplicate legacy & passive crack headline noise
      final cd2 = engine.assessRisk(
        buildTrafficContext(
          mode: EvaluationMode.contextDrive2,
          tempoLevel: TempoWarningLevel.safe,
          tempoScore: 0.20,
          closing: false,
          near: false,
          roadHazard: roadEval,
        ),
      );
      expect(cd2.activeEvents, isNot(contains('Longitudinal Crack detected')));
      expect(cd2.roadSafetyScore, lessThan(100.0));
    });
  });
}
