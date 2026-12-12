import 'package:app/engine/alert_explanation_generator.dart';
import 'package:app/engine/temporal_risk_memory.dart';
import 'package:app/managers/risk_manager.dart';
import 'package:app/models/context_vector.dart';
import 'package:app/models/detected_object.dart';
import 'package:app/models/road_hazard.dart';
import 'package:app/services/carla_demo_service.dart';
import 'package:app/services/gps_service.dart';
import 'package:app/services/imu_service.dart';
import 'package:app/services/road_hazard_detector_service.dart';
import 'package:app/services/time_context_service.dart';
import 'package:app/services/weather_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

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
          spokenLog.add('${(call.arguments as Map?)?['message']}');
        }
        return null;
      },
    );
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('contextdrive/voice_alerts'), null);
  });

  RiskManager makeRiskManager([CarlaDemoService? carla]) => RiskManager(
        GpsService(),
        WeatherService(),
        TimeContextService(),
        carla ?? CarlaDemoService(),
      )..persistenceEnabled = false;

  RiskAssessment trafficHigh(String cls, String direction, Duration duration) {
    final t0 = DateTime(2026, 12, 9, 12, 0);
    final entity = TemporalEntityState(
      trackId: 1,
      objectClass: cls.toLowerCase(),
      objectType: RoadObjectType.roadVehicle,
      firstSeen: t0,
      lastSeen: t0.add(duration),
      visibleFrames: 6,
      missedFrames: 0,
      status: EntityInteractionStatus.approaching,
    );
    final inter = TemporalInteractionState(trackId: 1)
      ..bearingHistory.add(direction == 'front-left' ? -0.2 : 0.0)
      ..closureRateHistory.add(0.02)
      ..areaGrowthHistory.add(0.06);
    final exp = AlertExplanationGenerator.forTrafficCandidate(
      level: RiskLevel.high,
      entity: entity,
      interaction: inter,
    );
    return RiskAssessment(
      level: RiskLevel.high,
      trafficRiskLevel: RiskLevel.high,
      trafficRiskScore: 0.72,
      dataQualityStatus: AssessmentDataQuality.good,
      whatHappened: exp.visualMessage,
      whyExplanation: 'Sustained approach.',
      recommendation: exp.recommendedAction!,
      primaryReason: 'Temporal collision anticipation',
      primaryDomain: 'traffic',
      explanation: exp,
    );
  }

  group('Alert Update, Dwell & Cooldown Isolation Fixes', () {
    test('Same-domain, same-severity hazard transitions update HUD after 2.5s dwell + confirmation: Car -> Truck', () {
      final rm = makeRiskManager();
      addTearDown(rm.dispose);
      final t0 = DateTime(2026, 12, 9, 12, 0, 0);

      final carHigh = trafficHigh('car', 'ahead', const Duration(milliseconds: 1200));
      final truckHigh = trafficHigh('truck', 'ahead', const Duration(milliseconds: 1500));

      // Confirm Car at t0 + 300ms (dwell until t0 + 2800ms)
      rm.processAssessmentForTesting(carHigh, now: t0);
      rm.processAssessmentForTesting(carHigh, now: t0.add(const Duration(milliseconds: 300)));
      expect(rm.currentAssessment.explanation?.hazardClass, 'Car');
      expect(spokenLog.length, 1);

      // Inside 2.5s dwell: Truck must NOT hijack banner immediately
      rm.processAssessmentForTesting(truckHigh, now: t0.add(const Duration(milliseconds: 1500)));
      rm.processAssessmentForTesting(truckHigh, now: t0.add(const Duration(milliseconds: 1850)));
      expect(rm.currentAssessment.explanation?.hazardClass, 'Car');

      // After 2.5s dwell (t0 + 2900ms), 1st Truck frame starts confirmation, 2nd at +3200ms confirms swap!
      rm.processAssessmentForTesting(truckHigh, now: t0.add(const Duration(milliseconds: 2900)));
      expect(rm.currentAssessment.explanation?.hazardClass, 'Car');
      rm.processAssessmentForTesting(truckHigh, now: t0.add(const Duration(milliseconds: 3200)));
      expect(rm.currentAssessment.explanation?.hazardClass, 'Truck');
      expect(rm.currentAssessment.explanation?.visualMessage, contains('Truck ahead'));
      // Within 6s High TTS cooldown, visual swaps cleanly without re-triggering TTS
      expect(spokenLog.length, 1);
    });

    test('Same-domain High Road transition updates HUD cleanly after dwell: Pothole -> Speed Breaker', () {
      final rm = makeRiskManager();
      addTearDown(rm.dispose);
      final t0 = DateTime(2026, 12, 9, 12, 0, 0);

      final potholeExp = AlertExplanation(
        level: RiskLevel.high,
        domain: 'road',
        hazardClass: 'Pothole',
        title: 'Pothole Detected',
        direction: 'ahead',
        visualMessage: 'Pothole detected ahead.',
        audioMessage: 'Pothole detected ahead. Reduce speed and avoid sudden manoeuvres.',
        recommendedAction: 'Reduce speed and avoid sudden manoeuvres.',
      );
      final breakerExp = AlertExplanation(
        level: RiskLevel.high,
        domain: 'road',
        hazardClass: 'Speed breaker',
        title: 'Speed Breaker Ahead',
        direction: 'ahead',
        visualMessage: 'Speed breaker detected ahead.',
        audioMessage: 'Speed breaker detected ahead. Reduce speed.',
        recommendedAction: 'Reduce speed.',
      );

      final pothole = RiskAssessment(
        level: RiskLevel.high,
        roadRiskLevel: RiskLevel.high,
        dataQualityStatus: AssessmentDataQuality.good,
        whatHappened: potholeExp.visualMessage,
        whyExplanation: 'Road hazard.',
        recommendation: potholeExp.recommendedAction!,
        primaryReason: 'Pothole detected',
        primaryDomain: 'road',
        explanation: potholeExp,
      );
      final breaker = RiskAssessment(
        level: RiskLevel.high,
        roadRiskLevel: RiskLevel.high,
        dataQualityStatus: AssessmentDataQuality.good,
        whatHappened: breakerExp.visualMessage,
        whyExplanation: 'Road hazard.',
        recommendation: breakerExp.recommendedAction!,
        primaryReason: 'Speed Breaker detected',
        primaryDomain: 'road',
        explanation: breakerExp,
      );

      rm.processAssessmentForTesting(pothole, now: t0);
      rm.processAssessmentForTesting(pothole, now: t0.add(const Duration(milliseconds: 300)));
      expect(rm.currentAssessment.explanation?.title, 'Pothole Detected');

      rm.processAssessmentForTesting(breaker, now: t0.add(const Duration(milliseconds: 2900)));
      rm.processAssessmentForTesting(breaker, now: t0.add(const Duration(milliseconds: 3200)));
      expect(rm.currentAssessment.explanation?.title, 'Speed Breaker Ahead');
      expect(rm.currentAssessment.whatHappened, 'Speed breaker detected ahead.');
    });

    test('Same-domain Moderate Motion transition updates HUD cleanly after dwell: Hard braking -> Sharp turning', () {
      final rm = makeRiskManager();
      addTearDown(rm.dispose);
      final t0 = DateTime(2026, 12, 9, 12, 0, 0);

      final brakingExp = AlertExplanationGenerator.forMotionCandidate(
        level: RiskLevel.moderate,
        motion: MotionClassification.hardBraking,
        title: 'Hard Braking',
        whatHappened: 'Strong deceleration was detected.',
        recommendedAction: 'Maintain control and reassess the traffic ahead.',
      );
      final turningExp = AlertExplanationGenerator.forMotionCandidate(
        level: RiskLevel.moderate,
        motion: MotionClassification.normal,
        title: 'Sharp Turning',
        whatHappened: 'High angular rate detected (1.80 rad/s).',
        recommendedAction: 'Moderate speed through turns and steer smoothly.',
        sensor: const SensorAnalyticsSnapshot(turningContext: TurningContext.sharpManeuver),
      );

      final braking = RiskAssessment(
        level: RiskLevel.moderate,
        dataQualityStatus: AssessmentDataQuality.good,
        whatHappened: brakingExp.visualMessage,
        whyExplanation: '',
        recommendation: brakingExp.recommendedAction!,
        primaryReason: 'Hard braking',
        primaryDomain: 'motion',
        explanation: brakingExp,
      );
      final turning = RiskAssessment(
        level: RiskLevel.moderate,
        dataQualityStatus: AssessmentDataQuality.good,
        whatHappened: turningExp.visualMessage,
        whyExplanation: '',
        recommendation: turningExp.recommendedAction!,
        primaryReason: 'Sharp turning maneuver',
        primaryDomain: 'motion',
        explanation: turningExp,
      );

      rm.processAssessmentForTesting(braking, now: t0);
      rm.processAssessmentForTesting(braking, now: t0.add(const Duration(milliseconds: 550)));
      expect(rm.currentAssessment.explanation?.title, 'Hard Braking');

      // Sharp turning uses default confirmation delay (500ms) after dwell
      rm.processAssessmentForTesting(turning, now: t0.add(const Duration(milliseconds: 3100)));
      rm.processAssessmentForTesting(turning, now: t0.add(const Duration(milliseconds: 3650)));
      expect(rm.currentAssessment.explanation?.title, 'Sharp Turning');
      expect(rm.currentAssessment.explanation?.hazardClass, 'Sharp Turning');
    });

    test('Silent in-place refresh updates direction and duration without triggering TTS or resetting dwell', () {
      final rm = makeRiskManager();
      addTearDown(rm.dispose);
      final t0 = DateTime(2026, 12, 9, 12, 0, 0);

      final initial = trafficHigh('truck', 'front-left', const Duration(milliseconds: 1000));
      final updatedDir = trafficHigh('truck', 'ahead', const Duration(milliseconds: 2500));

      rm.processAssessmentForTesting(initial, now: t0);
      rm.processAssessmentForTesting(initial, now: t0.add(const Duration(milliseconds: 300)));
      expect(rm.currentAssessment.explanation?.direction, 'front-left');
      expect(spokenLog.length, 1);

      // Inside 2.5s dwell: same underlying hazard updates direction & duration silently
      rm.processAssessmentForTesting(updatedDir, now: t0.add(const Duration(milliseconds: 1200)));
      expect(rm.currentAssessment.explanation?.direction, 'ahead');
      expect(rm.currentAssessment.explanation?.visualMessage, contains('2.5 seconds'));
      expect(spokenLog.length, 1); // no repeat TTS

      // Verify dwell was NOT reset (clears cleanly once 2.5s from t0+300ms + 900ms grace elapses)
      final clear = const RiskAssessment(
        level: RiskLevel.low,
        dataQualityStatus: AssessmentDataQuality.good,
        whatHappened: 'Clear.',
        whyExplanation: '',
        recommendation: 'Continue driving safely.',
        primaryReason: 'Clear',
      );
      rm.processAssessmentForTesting(clear, now: t0.add(const Duration(milliseconds: 2900)));
      expect(rm.currentAssessment.level, RiskLevel.high); // 1st clear grace frame
      rm.processAssessmentForTesting(clear, now: t0.add(const Duration(milliseconds: 3850)));
      expect(rm.currentAssessment.level, RiskLevel.low); // cleared!
    });

    test('Visual clears right after 2.5s dwell + 900ms grace without artificial 3s cooldown block', () {
      final rm = makeRiskManager();
      addTearDown(rm.dispose);
      final t0 = DateTime(2026, 12, 9, 12, 0, 0);

      // Escalate from Moderate (at t0+0.3s) to High at t=2.0s (dwell ends at t=4.5s)
      final mod = trafficHigh('car', 'ahead', const Duration(seconds: 1)).copyWith(level: RiskLevel.moderate);
      final high = trafficHigh('car', 'ahead', const Duration(seconds: 2));
      final clear = const RiskAssessment(
        level: RiskLevel.low,
        dataQualityStatus: AssessmentDataQuality.good,
        whatHappened: 'Clear.',
        whyExplanation: '',
        recommendation: 'Continue driving safely.',
        primaryReason: 'Clear',
      );

      rm.processAssessmentForTesting(mod, now: t0);
      rm.processAssessmentForTesting(mod, now: t0.add(const Duration(milliseconds: 300)));
      // Hazard disappears well before TTS 12s cooldown expires (12s still active!)
      rm.processAssessmentForTesting(clear, now: t0.add(const Duration(milliseconds: 2850)));
      rm.processAssessmentForTesting(clear, now: t0.add(const Duration(milliseconds: 3800)));
      expect(rm.currentAssessment.level, RiskLevel.low);

      // Re-raising Moderate within 12s still updates visual HUD without speaking again
      rm.processAssessmentForTesting(high, now: t0.add(const Duration(milliseconds: 4100)));
      rm.processAssessmentForTesting(high, now: t0.add(const Duration(milliseconds: 4400)));
      expect(rm.currentAssessment.level, RiskLevel.high);
      // High escalated over the spoken Moderate, so TTS spoke for High
      expect(spokenLog.length, 2);
    });
  });

  group('CARLA RoadGuard Freshness & Off-Isolate Preprocessing', () {
    test('CARLA _carlaContext keeps cameraFresh true when traffic tracks are stale (>900ms) but road observations are fresh', () async {
      final carla = CarlaDemoService();
      final rm = makeRiskManager(carla);
      addTearDown(() {
        rm.dispose();
        carla.dispose();
      });

      await rm.start(locationAvailable: false);
      carla.processTelemetryMap({
        'protocolVersion': 2,
        'scenarioRunId': 'run_road_fresh',
        'sequenceNumber': 1,
        'simulationTime': 1.0,
        'simulationFrame': 60,
        'speedKmh': 45.0,
        'latitude': 9.9312,
        'longitude': 76.2673,
        'accelX': 0.0,
        'accelY': 0.1,
        'accelZ': 9.8,
        'scenarioContext': {
          'isRaining': false,
          'speedLimit': 60,
          'isNight': false,
          'visibilityCategory': 'clear',
        },
      });

      final now = DateTime.now();
      // Last traffic update was 2s ago (> 900ms maxTrackAge -> tracks.fresh == false)
      rm.updateDetections(
        const [],
        observationTime: now.subtract(const Duration(seconds: 2)),
      );

      // Fresh confirmed pothole detections arrive independently from RoadGuard
      const potholeBox = Rect.fromLTRB(0.35, 0.72, 0.60, 0.88);
      rm.updateRoadHazardDetections([
        RoadHazardDetection(
          hazardClass: RoadHazardClass.pothole,
          confidence: 0.86,
          boundingBox: potholeBox,
          observedAt: now.subtract(const Duration(milliseconds: 120)),
        ),
      ], observationTime: now.subtract(const Duration(milliseconds: 120)));

      rm.updateRoadHazardDetections([
        RoadHazardDetection(
          hazardClass: RoadHazardClass.pothole,
          confidence: 0.88,
          boundingBox: potholeBox,
          observedAt: now,
        ),
      ], observationTime: now);

      expect(rm.contextVector.roadHazard, isNotNull);
      expect(rm.contextVector.roadHazard!.baselineVisualRisk, greaterThan(0.0));
      expect(rm.contextVector.roadHazard!.improvedRoadRisk, greaterThan(0.0));
      expect(rm.contextVector.roadHazard!.improvedSafetyScore, lessThan(100.0));
    });

    test('RoadHazardDetectorService off-isolate ROI crop preserves geometry and is safe under concurrent calls', () async {
      final image = img.Image(width: 160, height: 120);
      img.fill(image, color: img.ColorRgb8(80, 90, 100));
      final jpeg = Uint8List.fromList(img.encodeJpg(image, quality: 75));

      final detector = RoadHazardDetectorService();
      addTearDown(detector.dispose);

      final results = await Future.wait([
        detector.cropForwardRoadRoiForTesting(jpeg, 0.70),
        detector.cropForwardRoadRoiForTesting(jpeg, 0.70),
        detector.cropForwardRoadRoiForTesting(jpeg, 0.70),
      ]);

      for (final res in results) {
        expect(res, isNotNull);
        expect(res!.topNorm, closeTo(0.30, 0.02));
        expect(res.heightNorm, closeTo(0.70, 0.02));
        final decoded = img.decodeJpg(res.bytes);
        expect(decoded, isNotNull);
        expect(decoded!.width, 160);
        expect(decoded.height, 84);
      }
    });
  });
}
