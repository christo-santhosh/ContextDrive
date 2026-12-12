import 'package:app/engine/alert_explanation_generator.dart';
import 'package:app/engine/risk_engine.dart';
import 'package:app/engine/roadguard_risk_engine.dart';
import 'package:app/engine/temporal_risk_memory.dart';
import 'package:app/managers/risk_manager.dart';
import 'package:app/models/context_vector.dart';
import 'package:app/models/detected_object.dart';
import 'package:app/models/road_hazard.dart';
import 'package:app/services/carla_demo_service.dart';
import 'package:app/services/gps_service.dart';
import 'package:app/services/imu_service.dart';
import 'package:app/services/risk_alert_service.dart';
import 'package:app/services/time_context_service.dart';
import 'package:app/services/weather_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

TemporalEntityState _makeEntity({
  required String objectClass,
  RoadObjectType objectType = RoadObjectType.roadVehicle,
  DateTime? firstSeen,
  DateTime? lastSeen,
  double? confidence = 0.87,
  EntityInteractionStatus status = EntityInteractionStatus.approaching,
}) {
  final t0 = firstSeen ?? DateTime(2026, 12, 9, 10, 0, 0);
  final t1 = lastSeen ?? t0.add(const Duration(milliseconds: 2500));
  final entity = TemporalEntityState(
    trackId: 1,
    objectClass: objectClass,
    objectType: objectType,
    firstSeen: t0,
    lastSeen: t1,
    visibleFrames: 6,
    missedFrames: 0,
    status: status,
  );
  if (confidence != null) {
    entity.confidenceHistory.add(confidence);
  }
  return entity;
}

TemporalInteractionState _makeInteraction({
  double? bearing = 0.0,
  double closureRatePerStep = 0.02,
  double areaGrowth = 0.06,
  int persistenceFrames = 5,
}) {
  final inter = TemporalInteractionState(trackId: 1);
  if (bearing != null) {
    inter.bearingHistory.add(bearing);
  }
  inter.closureRateHistory.add(closureRatePerStep);
  inter.areaGrowthHistory.add(areaGrowth);
  inter.persistenceFrames = persistenceFrames;
  return inter;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('dev.fluttercommunity.plus/sensors/method'),
      (call) async => null,
    );
  });

  group('AlertExplanationGenerator — Traffic & Directions', () {
    test('High-risk approaching truck produces matching visual & audio without px/s or m/s', () {
      final entity = _makeEntity(objectClass: 'truck', confidence: 0.91);
      final inter = _makeInteraction(bearing: 0.0, closureRatePerStep: 0.02, areaGrowth: 0.06);

      final exp = AlertExplanationGenerator.forTrafficCandidate(
        level: RiskLevel.high,
        entity: entity,
        interaction: inter,
      );

      expect(exp.level, RiskLevel.high);
      expect(exp.domain, 'traffic');
      expect(exp.hazardClass, 'Truck');
      expect(exp.title, 'Truck Approaching');
      expect(exp.direction, 'ahead');
      expect(exp.approachDescription, 'closing rapidly');
      expect(exp.trackedDuration, const Duration(milliseconds: 2500));
      expect(exp.detectionConfidence, closeTo(0.91, 1e-6));
      expect(
        exp.visualMessage,
        'Truck ahead closing rapidly. Tracked for 2.5 seconds.',
      );
      expect(exp.recommendedAction, 'Increase following distance and prepare to brake.');
      expect(
        exp.audioMessage,
        'High risk. Truck ahead closing rapidly. Increase following distance and prepare to brake.',
      );
      expect(exp.visualMessage, isNot(contains('px/s')));
      expect(exp.visualMessage, isNot(contains('m/s')));
      expect(exp.visualMessage, isNot(contains('TTC')));
      expect(exp.visualMessage, isNot(contains('conf')));
      expect(exp.audioMessage, isNot(contains('probability')));
    });

    test('Moderate-risk approaching car on left side of camera view', () {
      final entity = _makeEntity(
        objectClass: 'car',
        firstSeen: DateTime(2026, 12, 9, 10, 0, 0),
        lastSeen: DateTime(2026, 12, 9, 10, 0, 1),
      );
      final inter = _makeInteraction(
        bearing: -0.42,
        closureRatePerStep: 0.005,
        areaGrowth: 0.025,
      );

      final exp = AlertExplanationGenerator.forTrafficCandidate(
        level: RiskLevel.moderate,
        entity: entity,
        interaction: inter,
      );

      expect(exp.hazardClass, 'Car');
      expect(exp.direction, 'left side of the camera view');
      expect(exp.approachDescription, 'closing steadily');
      expect(
        exp.visualMessage,
        'Car closing steadily from the left side of the camera view. Tracked for 1.0 seconds.',
      );
      expect(exp.audioMessage, contains('Car closing steadily from the left side of the camera view.'));
      expect(exp.audioMessage, contains(exp.recommendedAction!));
    });

    test('Normalizes vehicle and vulnerable road user classes and camera-relative directions', () {
      final bus = AlertExplanationGenerator.forTrafficCandidate(
        level: RiskLevel.high,
        entity: _makeEntity(objectClass: 'bus'),
        interaction: _makeInteraction(bearing: -0.20),
      );
      expect(bus.hazardClass, 'Bus');
      expect(bus.direction, 'front-left');

      final moto = AlertExplanationGenerator.forTrafficCandidate(
        level: RiskLevel.high,
        entity: _makeEntity(objectClass: 'motorcycle'),
        interaction: _makeInteraction(bearing: 0.25),
      );
      expect(moto.hazardClass, 'Motorcycle');
      expect(moto.direction, 'front-right');

      final ped = AlertExplanationGenerator.forTrafficCandidate(
        level: RiskLevel.critical,
        entity: _makeEntity(objectClass: 'person', objectType: RoadObjectType.vulnerableRoadUser),
        interaction: _makeInteraction(bearing: 0.40),
      );
      expect(ped.hazardClass, 'Pedestrian');
      expect(ped.title, 'Pedestrian Ahead');
      expect(ped.direction, 'right side of the camera view');
      expect(ped.recommendedAction, contains('pedestrian or cyclist'));

      final bike = AlertExplanationGenerator.forTrafficCandidate(
        level: RiskLevel.high,
        entity: _makeEntity(objectClass: 'bicycle', objectType: RoadObjectType.vulnerableRoadUser),
        interaction: _makeInteraction(bearing: 0.0),
      );
      expect(bike.hazardClass, 'Cyclist');
      expect(bike.title, 'Cyclist Ahead');
    });

    test('Handles missing direction, missing track duration, and missing confidence safely', () {
      final t0 = DateTime(2026, 12, 9, 10, 0, 0);
      final entity = _makeEntity(
        objectClass: 'car',
        firstSeen: t0,
        lastSeen: t0, // 0s duration -> omitted
        confidence: null,
      );
      final inter = _makeInteraction(
        bearing: null,
        closureRatePerStep: 0.003,
        areaGrowth: 0.005,
      );

      final exp = AlertExplanationGenerator.forTrafficCandidate(
        level: RiskLevel.moderate,
        entity: entity,
        interaction: inter,
      );

      expect(exp.direction, isEmpty);
      expect(exp.trackedDuration, isNull);
      expect(exp.detectionConfidence, isNull);
      expect(exp.approachDescription, 'closing slowly');
      expect(exp.visualMessage, 'Car closing slowly.');
      expect(exp.visualMessage, isNot(contains('Tracked for')));
      expect(exp.visualMessage, isNot(contains('ahead')));
    });

    test('Distinguishes rapid vs slow visual approach', () {
      final entity = _makeEntity(objectClass: 'car');
      final rapid = AlertExplanationGenerator.forTrafficCandidate(
        level: RiskLevel.high,
        entity: entity,
        interaction: _makeInteraction(closureRatePerStep: 0.02, areaGrowth: 0.06),
      );
      final slow = AlertExplanationGenerator.forTrafficCandidate(
        level: RiskLevel.moderate,
        entity: entity,
        interaction: _makeInteraction(closureRatePerStep: 0.003, areaGrowth: 0.005),
      );
      expect(rapid.approachDescription, 'closing rapidly');
      expect(slow.approachDescription, 'closing slowly');
    });

    test('TemporalRiskMemory.buildStructuredExplanation omits px/s and conf from summary', () {
      final entity = _makeEntity(objectClass: 'truck', confidence: 0.88);
      final inter = _makeInteraction(bearing: 0.0, closureRatePerStep: 0.02, areaGrowth: 0.06);
      final structured = TemporalRiskMemory.buildStructuredExplanation(
        entity: entity,
        interaction: inter,
        level: TempoWarningLevel.high,
      );

      expect(structured.summary, isNot(contains('px/s')));
      expect(structured.summary, isNot(contains('conf')));
      expect(structured.closureRateNormalizedPerSec, greaterThan(0.0));
      expect(structured.meanConfidence, closeTo(0.88, 1e-6));
    });
  });

  group('Road-Hazard & Passive Crack Explanations', () {
    test('Confirmed pothole generates exact driver-facing message and TTS text', () {
      final t0 = DateTime(2026, 12, 9, 10, 0, 0);
      final pothole = TrackedRoadHazard(
        trackId: 1,
        hazardClass: RoadHazardClass.pothole,
        smoothedBox: const Rect.fromLTRB(0.35, 0.72, 0.60, 0.88),
        confidence: 0.86,
        firstSeen: t0,
      )..update(
          RoadHazardDetection(
            hazardClass: RoadHazardClass.pothole,
            confidence: 0.88,
            boundingBox: const Rect.fromLTRB(0.35, 0.75, 0.60, 0.90),
            observedAt: t0.add(const Duration(milliseconds: 200)),
          ),
          t0.add(const Duration(milliseconds: 200)),
        );

      final roadEval = RoadGuardRiskEngine().evaluate(
        trackedHazards: [pothole],
        rawDetections: const [],
        sensorSnapshot: const SensorAnalyticsSnapshot(isAccelFresh: true),
        speedVariationKmh: 2.0,
        currentSpeedKmh: 42.0,
      );

      final assessment = RiskEngine().assessRisk(ContextVector(
        currentSpeed: 42.0,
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
      ));

      expect(assessment.explanation, isNotNull);
      expect(assessment.explanation!.title, 'Pothole Detected');
      expect(assessment.explanation!.visualMessage, 'Pothole detected ahead.');
      expect(assessment.explanation!.recommendedAction, 'Reduce speed and avoid sudden manoeuvres.');
      expect(
        assessment.explanation!.audioMessage,
        'Pothole detected ahead. Reduce speed and avoid sudden manoeuvres.',
      );
      expect(assessment.whatHappened, 'Pothole detected ahead.');
      expect(assessment.recommendation, 'Reduce speed and avoid sudden manoeuvres.');
    });

    test('Confirmed speed breaker generates speed breaker explanation', () {
      final t0 = DateTime(2026, 12, 9, 10, 0, 0);
      final breaker = TrackedRoadHazard(
        trackId: 2,
        hazardClass: RoadHazardClass.speedBreaker,
        smoothedBox: const Rect.fromLTRB(0.25, 0.72, 0.75, 0.86),
        confidence: 0.90,
        firstSeen: t0,
      )..update(
          RoadHazardDetection(
            hazardClass: RoadHazardClass.speedBreaker,
            confidence: 0.92,
            boundingBox: const Rect.fromLTRB(0.25, 0.74, 0.75, 0.88),
            observedAt: t0.add(const Duration(milliseconds: 200)),
          ),
          t0.add(const Duration(milliseconds: 200)),
        );

      final roadEval = RoadGuardRiskEngine().evaluate(
        trackedHazards: [breaker],
        rawDetections: const [],
        sensorSnapshot: const SensorAnalyticsSnapshot(isAccelFresh: true),
        speedVariationKmh: 1.0,
        currentSpeedKmh: 38.0,
      );

      final assessment = RiskEngine().assessRisk(ContextVector(
        currentSpeed: 38.0,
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
      ));

      expect(assessment.explanation?.title, 'Speed Breaker Ahead');
      expect(assessment.explanation?.visualMessage, 'Speed breaker detected ahead.');
      expect(assessment.explanation?.recommendedAction, 'Reduce speed.');
      expect(assessment.explanation?.audioMessage, 'Speed breaker detected ahead. Reduce speed.');
    });

    test('All three passive crack classes provide dashboard explanation, stay Low, and never trigger TTS', () async {
      final spoken = <String>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('contextdrive/voice_alerts'),
        (call) async {
          if (call.method == 'speak') {
            spoken.add((call.arguments as Map)['message'] as String);
          }
          return null;
        },
      );
      addTearDown(() => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(const MethodChannel('contextdrive/voice_alerts'), null));

      final t0 = DateTime(2026, 12, 9, 10, 0, 0);
      final alertService = RiskAlertService();

      final expectedMessages = {
        RoadHazardClass.longitudinalCrack: 'Longitudinal crack detected. Road condition recorded.',
        RoadHazardClass.transverseCrack: 'Transverse crack detected. Road condition recorded.',
        RoadHazardClass.alligatorCrack: 'Alligator crack detected. Road condition recorded.',
      };

      for (final entry in expectedMessages.entries) {
        final track = TrackedRoadHazard(
          trackId: 10 + entry.key.index,
          hazardClass: entry.key,
          smoothedBox: const Rect.fromLTRB(0.35, 0.72, 0.60, 0.88),
          confidence: 0.82,
          firstSeen: t0,
        )..update(
            RoadHazardDetection(
              hazardClass: entry.key,
              confidence: 0.84,
              boundingBox: const Rect.fromLTRB(0.35, 0.74, 0.60, 0.90),
              observedAt: t0.add(const Duration(milliseconds: 150)),
            ),
            t0.add(const Duration(milliseconds: 150)),
          );

        final passiveExp = AlertExplanationGenerator.forRoadConditionObservation(track);
        expect(passiveExp.isPassive, isTrue);
        expect(passiveExp.visualMessage, entry.value);
        expect(passiveExp.audioMessage, isEmpty);

        final roadEval = RoadGuardRiskEngine().evaluate(
          trackedHazards: [track],
          rawDetections: const [],
          sensorSnapshot: const SensorAnalyticsSnapshot(isAccelFresh: true),
          speedVariationKmh: 0.5,
          currentSpeedKmh: 35.0,
        );
        expect(roadEval.conditionExplanation?.visualMessage, entry.value);

        final assessment = RiskEngine().assessRisk(ContextVector(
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
        ));

        expect(assessment.level, RiskLevel.low);
        expect(assessment.explanation?.isPassive, isTrue);
        await alertService.announce(assessment, enabled: true, nowOverride: t0);
        // Even if caller passes a forced passive road explanation, RiskAlertService blocks TTS.
        await alertService.announce(
          assessment.copyWith(level: RiskLevel.moderate, explanation: passiveExp),
          enabled: true,
          force: true,
          nowOverride: t0,
        );
      }

      expect(spoken, isEmpty);
    });
  });

  group('Motion, Environment, Candidate Isolation & Lifecycle Preservation', () {
    test('Motion and environment winners generate matching explanations and do not leak TempoRisk entities', () {
      final entity = _makeEntity(objectClass: 'truck', confidence: 0.95);
      final inter = _makeInteraction(bearing: 0.0, closureRatePerStep: 0.005);
      final safeTempo = TemporalRiskAssessment(
        sceneState: TempoSceneState.empty,
        entities: [entity],
        interactions: {1: inter},
        highestRiskEntity: entity,
        highestRiskInteraction: inter,
      );

      final speeding = RiskEngine().assessRisk(ContextVector(
        currentSpeed: 88.0,
        currentSpeedLimit: 60,
        weatherCategory: WeatherCategory.clear,
        daylightCondition: DaylightCondition.day,
        visibilityMeters: 10000,
        isWeatherAvailable: true,
        nearbyVehicles: 1,
        closestVehicleDistance: 0.8,
        isClosingIn: false,
        motion: MotionClassification.normal,
        tempoRisk: safeTempo,
        evaluationMode: EvaluationMode.contextDrive2,
      ));

      expect(speeding.primaryDomain, 'environment');
      expect(speeding.explanation?.domain, 'environment');
      expect(speeding.explanation?.hazardClass, 'Speeding');
      expect(speeding.explanation?.visualMessage, contains('88 km/h'));
      expect(speeding.explanation?.visualMessage, isNot(contains('Truck')));
      expect(speeding.explanation?.audioMessage, contains('60 km/h'));
      expect(speeding.explanation?.trackedDuration, isNull);

      final braking = RiskEngine().assessRisk(ContextVector(
        currentSpeed: 45.0,
        currentSpeedLimit: 60,
        weatherCategory: WeatherCategory.clear,
        daylightCondition: DaylightCondition.day,
        visibilityMeters: 10000,
        isWeatherAvailable: true,
        nearbyVehicles: 0,
        closestVehicleDistance: 1.0,
        isClosingIn: false,
        motion: MotionClassification.hardBraking,
        longitudinalAcceleration: -4.2,
        tempoRisk: safeTempo,
        evaluationMode: EvaluationMode.contextDrive2,
      ));

      expect(braking.primaryDomain, 'motion');
      expect(braking.explanation?.hazardClass, 'Hard Braking');
      expect(braking.explanation?.visualMessage, contains('Strong deceleration'));
      expect(braking.explanation?.visualMessage, isNot(contains('Truck')));
      expect(braking.explanation?.audioMessage, contains(braking.recommendation));
    });

    test('Explanation is preserved through RiskAssessment.copyWith, RiskManager lifecycle, and TTS cooldowns', () async {
      final calls = <String>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('contextdrive/voice_alerts'),
        (call) async {
          if (call.method == 'speak') {
            calls.add((call.arguments as Map)['message'] as String);
          }
          return null;
        },
      );
      addTearDown(() => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(const MethodChannel('contextdrive/voice_alerts'), null));

      final rm = RiskManager(
        GpsService(),
        WeatherService(),
        TimeContextService(),
        CarlaDemoService(),
      )..persistenceEnabled = false;
      addTearDown(rm.dispose);

      final t0 = DateTime(2026, 12, 9, 10, 0, 0);
      final expMod = AlertExplanationGenerator.forTrafficCandidate(
        level: RiskLevel.moderate,
        entity: _makeEntity(objectClass: 'car'),
        interaction: _makeInteraction(bearing: 0.0, closureRatePerStep: 0.005, areaGrowth: 0.025),
      );
      final modAssessment = RiskAssessment(
        level: RiskLevel.moderate,
        primaryDomain: 'traffic',
        primaryReason: 'Temporal collision anticipation',
        trafficRiskScore: 0.62,
        dataQualityStatus: AssessmentDataQuality.good,
        whatHappened: expMod.visualMessage,
        whyExplanation: 'Sustained approach.',
        recommendation: expMod.recommendedAction!,
        explanation: expMod,
      );

      expect(modAssessment.copyWith(level: RiskLevel.high).explanation, same(expMod));

      // Confirm Moderate alert after 250ms confirmation
      rm.processAssessmentForTesting(modAssessment, now: t0);
      rm.processAssessmentForTesting(
        modAssessment,
        now: t0.add(const Duration(milliseconds: 300)),
      );
      expect(rm.currentAssessment.level, RiskLevel.moderate);
      expect(rm.currentAssessment.explanation, same(expMod));
      expect(calls.length, 1);
      expect(calls.single, expMod.audioMessage);

      // Different Moderate explanation within 12s cooldown must NOT trigger TTS
      final expSpeed = AlertExplanationGenerator.forEnvironmentCandidate(
        level: RiskLevel.moderate,
        title: 'Speed Limit Exceeded',
        hazardClass: 'Speeding',
        whatHappened: 'Speed exceeds limit.',
        recommendedAction: 'Reduce speed.',
      );
      rm.processAssessmentForTesting(
        RiskAssessment(
          level: RiskLevel.moderate,
          primaryDomain: 'environment',
          primaryReason: 'Speed limit exceeded',
          dataQualityStatus: AssessmentDataQuality.good,
          whatHappened: expSpeed.visualMessage,
          whyExplanation: '',
          recommendation: expSpeed.recommendedAction!,
          explanation: expSpeed,
        ),
        now: t0.add(const Duration(seconds: 3)),
      );
      expect(calls.length, 1);

      // Genuine escalation Moderate -> High bypasses cooldown & preserves High explanation
      final expHigh = AlertExplanationGenerator.forTrafficCandidate(
        level: RiskLevel.high,
        entity: _makeEntity(objectClass: 'truck'),
        interaction: _makeInteraction(bearing: 0.0, closureRatePerStep: 0.02, areaGrowth: 0.06),
      );
      final highAssessment = RiskAssessment(
        level: RiskLevel.high,
        primaryDomain: 'traffic',
        primaryReason: 'Temporal collision anticipation',
        trafficRiskScore: 0.80,
        dataQualityStatus: AssessmentDataQuality.good,
        whatHappened: expHigh.visualMessage,
        whyExplanation: 'Rapid closing.',
        recommendation: expHigh.recommendedAction!,
        explanation: expHigh,
      );
      rm.processAssessmentForTesting(
        highAssessment,
        now: t0.add(const Duration(seconds: 4)),
      );
      rm.processAssessmentForTesting(
        highAssessment,
        now: t0.add(const Duration(seconds: 4, milliseconds: 260)),
      );
      expect(rm.currentAssessment.level, RiskLevel.high);
      expect(rm.currentAssessment.explanation, same(expHigh));
      expect(calls.length, 2);
      expect(calls.last, expHigh.audioMessage);
    });
  });
}
