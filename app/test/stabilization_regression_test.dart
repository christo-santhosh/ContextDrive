import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:app/engine/risk_engine.dart';
import 'package:app/managers/overspeed_monitor.dart';
import 'package:app/managers/perception_coordinator.dart';
import 'package:app/managers/risk_manager.dart';
import 'package:app/models/context_vector.dart';
import 'package:app/models/road_hazard.dart';
import 'package:app/services/carla_camera_stream_service.dart';
import 'package:app/services/carla_demo_service.dart';
import 'package:app/services/gps_service.dart';
import 'package:app/services/road_hazard_detector_service.dart';
import 'package:app/services/speed_limit_service.dart';
import 'package:app/services/time_context_service.dart';
import 'package:app/services/weather_service.dart';
import 'package:app/ui/widgets/road_hazard_painter.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

Uint8List _buildCdvfPacket({
  required String runId,
  required int seq,
  required List<int> payload,
  int? overrideMetaLen,
  int? overrideImgLen,
}) {
  final meta = utf8.encode(jsonEncode({
    'protocolVersion': 1,
    'scenarioRunId': runId,
    'sequenceNumber': seq,
    'simulationTime': seq * 0.1,
    'simulationFrame': seq,
    'width': 480,
    'height': 360,
    'format': 'jpeg',
  }));
  final hdr = ByteData(14);
  hdr.setUint8(0, 0x43);
  hdr.setUint8(1, 0x44);
  hdr.setUint8(2, 0x56);
  hdr.setUint8(3, 0x46);
  hdr.setUint16(4, 1, Endian.big);
  hdr.setUint32(6, overrideMetaLen ?? meta.length, Endian.big);
  hdr.setUint32(10, overrideImgLen ?? payload.length, Endian.big);

  return Uint8List.fromList([...hdr.buffer.asUint8List(), ...meta, ...payload]);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('dev.fluttercommunity.plus/sensors/method'),
      (call) async => null,
    );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('contextdrive/voice_alerts'),
      (call) async => null,
    );
  });

  RiskManager makeRiskManager({SpeedLimitService? speedLimitService}) => RiskManager(
        GpsService(),
        WeatherService(),
        TimeContextService(),
        CarlaDemoService(),
        speedLimitService: speedLimitService,
      )..persistenceEnabled = false;

  group('Phase 1 — Road Freshness, Stale Threshold & Async Ordering', () {
    test('Road perception starts initializing/not-fresh, becomes fresh, expires independently of traffic, and handles unavailable model', () {
      final rm = makeRiskManager();
      addTearDown(rm.dispose);

      // 1. Before first road observation: NEVER fresh
      expect(rm.roadAvailability, PerceptionAvailability.initializing);
      expect(rm.isRoadFresh, isFalse);

      // Fresh traffic must NOT make road perception fresh
      final now = DateTime.now();
      rm.updateDetections(const [], observationTime: now);
      expect(rm.isTrafficFresh, isTrue);
      expect(rm.isRoadFresh, isFalse);
      expect(rm.roadAvailability, PerceptionAvailability.initializing);
      expect(rm.contextVector.roadDataFresh, isFalse);
      expect(
        RiskEngine().assessRisk(rm.contextVector).dataQualityStatus,
        AssessmentDataQuality.limited,
      );

      // 2. Fresh road observation makes road perception fresh
      rm.updateRoadHazardDetections(const [], observationTime: now);
      expect(rm.roadAvailabilityAt(now), PerceptionAvailability.fresh);
      expect(rm.contextVector.roadDataFresh, isTrue);
      expect(rm.latestRoadAssessment.summaryMessage, contains('No active road-surface hazards'));

      // 3. Expired road observation while traffic stays fresh -> road stale
      final staleRoadRm = makeRiskManager();
      addTearDown(staleRoadRm.dispose);
      final staleRoadTime = now.subtract(const Duration(seconds: 4));
      staleRoadRm.updateRoadHazardDetections(const [], observationTime: staleRoadTime);
      staleRoadRm.updateDetections(const [], observationTime: now);
      expect(staleRoadRm.trafficAvailabilityAt(now), PerceptionAvailability.fresh);
      expect(staleRoadRm.roadAvailabilityAt(now), PerceptionAvailability.stale);
      expect(staleRoadRm.contextVector.roadDataFresh, isFalse);
      expect(
        staleRoadRm.latestRoadAssessment.sensorQualityNote,
        contains('Road perception unavailable or stale'),
      );

      // 4. Model unavailable
      rm.setRoadModelAvailable(false);
      expect(rm.roadAvailability, PerceptionAvailability.unavailable);
      expect(rm.isRoadFresh, isFalse);
    });

    test('CARLA video and telemetry stale thresholds match boundary just-before vs just-after', () {
      final t0 = DateTime.now();
      final freshFrame = CarlaVideoFrame(
        protocolVersion: 1,
        scenarioRunId: 'r1',
        sequenceNumber: 1,
        simulationTime: 1.0,
        simulationFrame: 1,
        width: 480,
        height: 360,
        format: 'jpeg',
        imageBytes: Uint8List(4),
        receivedAt: t0,
      );
      expect(
        freshFrame.isStaleAt(t0.add(CarlaCameraStreamService.cameraStaleThreshold)),
        isFalse,
      );
      expect(
        freshFrame.isStaleAt(
          t0.add(CarlaCameraStreamService.cameraStaleThreshold + const Duration(milliseconds: 1)),
        ),
        isTrue,
      );

      final tel = CarlaTelemetry(
        speedKmh: 30,
        latitude: 10.0,
        longitude: 76.0,
        accelX: 0,
        accelY: 0,
        accelZ: 9.8,
        receivedAt: t0,
      );
      expect(tel.isStaleAt(t0.add(CarlaDemoService.telemetryStaleThreshold)), isFalse);
      expect(
        tel.isStaleAt(
          t0.add(CarlaDemoService.telemetryStaleThreshold + const Duration(milliseconds: 1)),
        ),
        isTrue,
      );
    });

    test('PerceptionCoordinator enforces independent traffic/road sequencing, age limit, and source generation reset', () {
      final coord = PerceptionCoordinator(maxFrameAge: const Duration(milliseconds: 1000));
      final t0 = DateTime(2026, 12, 10, 10, 0, 0);

      final gen1 = coord.sourceGeneration;
      final tFrame5 = FrameMetadata(
        sequenceNumber: 5,
        capturedAt: t0,
        sourceGeneration: gen1,
        sourceName: 'carla',
      );
      final tFrame3 = FrameMetadata(
        sequenceNumber: 3,
        capturedAt: t0,
        sourceGeneration: gen1,
        sourceName: 'carla',
      );
      final rFrame4 = FrameMetadata(
        sequenceNumber: 4,
        capturedAt: t0,
        sourceGeneration: gen1,
        sourceName: 'carla',
      );
      final rFrame2 = FrameMetadata(
        sequenceNumber: 2,
        capturedAt: t0,
        sourceGeneration: gen1,
        sourceName: 'carla',
      );

      // Slow older traffic (3) finishing after (5) is rejected
      expect(coord.shouldAcceptTrafficResult(tFrame5, now: t0), isTrue);
      expect(coord.shouldAcceptTrafficResult(tFrame3, now: t0), isFalse);
      expect(coord.outOfOrderRejectedCount, 1);

      // Independent road ordering: Road still accepts frame 4 even though traffic is at 5
      expect(coord.shouldAcceptRoadResult(rFrame4, now: t0), isTrue);
      expect(coord.shouldAcceptRoadResult(rFrame2, now: t0), isFalse);

      // Expired frame older than maxFrameAge is rejected
      final slowOld = FrameMetadata(
        sequenceNumber: 6,
        capturedAt: t0.subtract(const Duration(milliseconds: 1500)),
        sourceGeneration: gen1,
        sourceName: 'carla',
      );
      expect(coord.shouldAcceptTrafficResult(slowOld, now: t0), isFalse);
      expect(coord.staleRejectedCount, 1);

      // Source switch resets counters and rejects results from old generation
      final gen2 = coord.resetForSourceChange();
      expect(gen2, greaterThan(gen1));
      expect(coord.shouldAcceptTrafficResult(tFrame5, now: t0), isFalse);
      expect(coord.oldSourceRejectedCount, 1);

      // New generation restarts cleanly from sequence 1
      final newSourceFrame1 = FrameMetadata(
        sequenceNumber: 1,
        capturedAt: t0,
        sourceGeneration: gen2,
        sourceName: 'phone',
      );
      expect(coord.shouldAcceptTrafficResult(newSourceFrame1, now: t0), isTrue);
      expect(coord.shouldAcceptRoadResult(newSourceFrame1, now: t0), isTrue);
    });
  });

  group('Phase 2 & 3 — Overlay Mode, Painter Repaint, Scheduler & TCP Parser', () {
    test('RoadHazardOverlayPainter compares fields in shouldRepaint and supports driver vs diagnostics rendering', () {
      final sampleDet = RoadHazardDetection(
        hazardClass: RoadHazardClass.pothole,
        confidence: 0.9,
        boundingBox: const Rect.fromLTRB(0.3, 0.7, 0.5, 0.85),
        observedAt: DateTime(2026),
      );
      final pDriver = RoadHazardOverlayPainter(
        trafficDetections: const [],
        trackedObjects: const [],
        roadDetections: [sampleDet],
        trackedRoadHazards: const [],
        sourceSize: const Size(480, 360),
        overlayMode: OverlayMode.driver,
        revision: 1,
      );
      final pSame = RoadHazardOverlayPainter(
        trafficDetections: const [],
        trackedObjects: const [],
        roadDetections: [sampleDet],
        trackedRoadHazards: const [],
        sourceSize: const Size(480, 360),
        overlayMode: OverlayMode.driver,
        revision: 1,
      );
      const pDiag = RoadHazardOverlayPainter(
        trafficDetections: [],
        trackedObjects: [],
        roadDetections: [],
        trackedRoadHazards: [],
        sourceSize: Size(480, 360),
        overlayMode: OverlayMode.diagnostics,
        revision: 2,
      );

      expect(pSame.shouldRepaint(pDriver), isFalse);
      expect(pDiag.shouldRepaint(pDriver), isTrue);

      // Smoke-render both modes onto a PictureRecorder canvas
      for (final painter in [pDriver, pDiag]) {
        final recorder = ui.PictureRecorder();
        final canvas = Canvas(recorder);
        painter.paint(canvas, const Size(480, 360));
        recorder.endRecording().dispose();
      }
    });

    test('AdaptiveInferenceScheduler tracks rolling p50/p95, respects CARLA profile stride, and skips when busy or over budget', () {
      final sched = AdaptiveInferenceScheduler(profile: InferenceScheduleProfile.carlaDemo);
      expect(sched.trafficP50Ms, isNull);
      expect(sched.roadP95Ms, isNull);

      final t0 = DateTime(2026, 12, 10, 10, 0, 0);
      // Record high traffic latency over budget -> skips road scan
      sched.recordTrafficInference(durationMs: 130, now: t0);
      expect(sched.trafficP50Ms, 130);
      expect(sched.trafficP95Ms, 130);
      expect(
        sched.shouldRunRoadInferenceNext(roadBusy: false, now: t0.add(const Duration(milliseconds: 100))),
        isFalse,
      );
      expect(sched.lastSkipReason, 'traffic_over_budget');
      expect(sched.skippedRoadCount, 1);

      // Normal latency triggers on stride (min=6 for carlaDemo)
      final healthySched = AdaptiveInferenceScheduler(profile: InferenceScheduleProfile.carlaDemo);
      int scheduledCount = 0;
      for (int i = 1; i <= 12; i++) {
        final ts = t0.add(Duration(milliseconds: i * 100));
        healthySched.recordTrafficInference(durationMs: 40, now: ts);
        if (healthySched.shouldRunRoadInferenceNext(roadBusy: false, now: ts)) {
          scheduledCount++;
          healthySched.recordRoadInference(durationMs: 22, now: ts);
        }
      }
      expect(scheduledCount, inInclusiveRange(1, 3));
      expect(healthySched.roadP50Ms, 22);
    });

    test('CarlaCameraStreamService incremental parser handles multi-packet chunk, malformed recovery, oversized drop, and superseded counter', () {
      final svc = CarlaCameraStreamService();
      addTearDown(svc.dispose);
      final t0 = DateTime(2026, 12, 10, 10, 0, 0);

      final p1 = _buildCdvfPacket(runId: 'run1', seq: 1, payload: [1, 2, 3, 4]);
      final p2 = _buildCdvfPacket(runId: 'run1', seq: 2, payload: [5, 6, 7, 8]);
      final oversized = _buildCdvfPacket(
        runId: 'run1',
        seq: 3,
        payload: [1],
        overrideImgLen: CarlaCameraStreamService.maxImageSize + 10,
      );
      final p3 = _buildCdvfPacket(runId: 'run1', seq: 4, payload: [9, 10]);

      // Send p1 + p2 in one chunk without consuming p1 -> p1 gets superseded!
      svc.parseBytes(Uint8List.fromList([...p1, ...p2]), currentTime: t0);
      expect(svc.framesReceived, 2);
      expect(svc.framesSuperseded, 1);
      expect(svc.latestFrame?.sequenceNumber, 2);

      // Consuming p2 prevents next frame from incrementing superseded
      svc.markLatestFrameConsumed();
      svc.parseBytes(Uint8List.fromList([0x00, 0xFF, ...oversized, ...p3]), currentTime: t0);
      expect(svc.framesMalformed, greaterThanOrEqualTo(1));
      expect(svc.latestFrame?.sequenceNumber, 4);
      expect(svc.latestFrame?.imageBytes, Uint8List.fromList([9, 10]));
    });
  });

  group('Phase 4 — Overspeed Deadband/Confidence & Overpass Coordination', () {
    test('OverspeedMonitor filters jitter, enforces sustained windows, resets on drop, and caps low-confidence OSM limits', () {
      final monitor = OverspeedMonitor();
      final t0 = DateTime(2026, 12, 10, 10, 0, 0);

      // +2 km/h GPS jitter within +3 deadband -> none
      expect(
        monitor.update(speedKmh: 62.0, speedLimitKmh: 60, now: t0),
        OverspeedBand.none,
      );

      // +4 km/h -> advisory after 5s sustained
      expect(monitor.update(speedKmh: 64.0, speedLimitKmh: 60, now: t0), OverspeedBand.none);
      expect(
        monitor.update(speedKmh: 64.0, speedLimitKmh: 60, now: t0.add(const Duration(seconds: 4))),
        OverspeedBand.none,
      );
      expect(
        monitor.update(speedKmh: 64.0, speedLimitKmh: 60, now: t0.add(const Duration(seconds: 5))),
        OverspeedBand.advisory,
      );

      // Drop below deadband resets timers cleanly
      expect(
        monitor.update(speedKmh: 58.0, speedLimitKmh: 60, now: t0.add(const Duration(seconds: 6))),
        OverspeedBand.none,
      );

      // Low-confidence OSM limit must NEVER escalate past advisory even at +25 km/h sustained
      final tLow = t0.add(const Duration(seconds: 10));
      monitor.update(
        speedKmh: 85.0,
        speedLimitKmh: 60,
        now: tLow,
        confidence: 0.40,
        isOsmAdvisorySource: true,
      );
      expect(
        monitor.update(
          speedKmh: 85.0,
          speedLimitKmh: 60,
          now: tLow.add(const Duration(seconds: 4)),
          confidence: 0.40,
          isOsmAdvisorySource: true,
        ),
        OverspeedBand.none, // Wait for 5s advisory
      );
      expect(
        monitor.update(
          speedKmh: 85.0,
          speedLimitKmh: 60,
          now: tLow.add(const Duration(seconds: 5)),
          confidence: 0.40,
          isOsmAdvisorySource: true,
        ),
        OverspeedBand.advisory,
      );

      // High-confidence warning (+7 km/h 3s) & critical (+20 km/h 3s) trigger
      monitor.reset();
      monitor.update(speedKmh: 85.0, speedLimitKmh: 60, now: tLow, confidence: 0.90);
      expect(
        monitor.update(
          speedKmh: 85.0,
          speedLimitKmh: 60,
          now: tLow.add(const Duration(seconds: 3)),
          confidence: 0.90,
        ),
        OverspeedBand.critical,
      );

      // RiskEngine caps low-confidence OSM overspeed to Moderate
      final capped = RiskEngine().assessRisk(ContextVector(
        currentSpeed: 85,
        currentSpeedLimit: 60,
        speedLimitConfidence: 0.40,
        speedLimitSource: 'osm_overpass',
        persistentOverspeedBand: OverspeedBand.warning,
        weatherCategory: WeatherCategory.clear,
        daylightCondition: DaylightCondition.day,
        visibilityMeters: 10000,
        isWeatherAvailable: true,
        nearbyVehicles: 0,
        closestVehicleDistance: 1,
        isClosingIn: false,
        motion: MotionClassification.normal,
      ));
      expect(capped.level, RiskLevel.moderate);
    });

    test('SpeedLimitService coalesces concurrent calls, uses spatial cache, and discards outdated async responses after large movement', () async {
      var now = DateTime(2026, 12, 10, 10, 0, 0);
      var postCount = 0;

      final svc = SpeedLimitService(
        clock: () => now,
        minRequestInterval: const Duration(seconds: 30),
        spatialCacheRadiusMeters: 50.0,
        staleResponseDistanceMeters: 200.0,
        overpassPost: (uri, body) async {
          postCount++;
          await Future<void>.delayed(const Duration(milliseconds: 30));
          return http.Response(
            jsonEncode({
              'elements': [
                {
                  'tags': {'highway': 'primary', 'name': 'MG Road', 'maxspeed': '50'}
                }
              ]
            }),
            200,
          );
        },
      );

      // Coalesce two simultaneous requests into 1 Overpass POST
      await Future.wait([
        svc.updateSpeedLimit(10.0, 76.0),
        svc.updateSpeedLimit(10.0001, 76.0001),
      ]);
      expect(postCount, 1);
      expect(svc.currentSpeedLimit, 50);
      expect(svc.confidence, greaterThanOrEqualTo(0.8));
      expect(svc.roadName, 'MG Road');

      // Spatial cache hit within 50m avoids second POST
      now = now.add(const Duration(seconds: 40));
      await svc.updateSpeedLimit(10.0001, 76.0001);
      expect(postCount, 1);
      expect(svc.cacheHits, greaterThanOrEqualTo(1));

      // Outdated response rejection: move > 200m while response is slow
      var slowCalls = 0;
      final raceSvc = SpeedLimitService(
        clock: () => now,
        staleResponseDistanceMeters: 200.0,
        overpassPost: (uri, body) async {
          slowCalls++;
          await Future<void>.delayed(const Duration(milliseconds: 50));
          return http.Response(
            jsonEncode({
              'elements': [
                {
                  'tags': {'maxspeed': '90'}
                }
              ]
            }),
            200,
          );
        },
      );

      final pendingOld = raceSvc.updateSpeedLimit(10.0, 76.0);
      // Before old HTTP completes, location jumps 5km away -> generation bumps!
      await Future<void>.delayed(const Duration(milliseconds: 10));
      await raceSvc.updateSpeedLimit(10.05, 76.05);
      await pendingOld;
      expect(slowCalls, 1);
      expect(raceSvc.staleResponsesDropped, 1);
      expect(raceSvc.currentSpeedLimit, isNull);
    });
  });
}
