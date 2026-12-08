import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';

import 'package:app/engine/temporal_risk_memory.dart';
import 'package:app/models/detected_object.dart';
import 'package:app/models/tracked_object.dart';

void main() {
  group('TemporalRiskMemory (TempoRisk + ContextDrive 2.0 Extensions)', () {
    test('RingBuffer maintains fixed capacity 10 FIFO', () {
      final buf = RingBuffer<int>(10);
      for (int i = 0; i < 15; i++) {
        buf.add(i);
      }
      expect(buf.length, 10);
      expect(buf.first, 5);
      expect(buf.last, 14);
    });

    test('Geometric mean collapses low component whereas additive averages over', () {
      final geom = TemporalRiskMemory.geometricMeanScore(0.95, 0.90, 0.05);
      final add = TemporalRiskMemory.additiveScore(0.95, 0.90, 0.05);
      expect(add, greaterThan(0.60));
      expect(geom, lessThan(0.40));
    });

    test('Hysteresis suppresses single-frame noise spike and triggers after persistent approach', () {
      final memory = TemporalRiskMemory(config: TempoRiskConfig.contextDrive2);
      final t0 = DateTime(2026, 5, 1, 10, 0, 0);

      final track = TrackedObject(
        trackId: 1,
        type: RoadObjectType.roadVehicle,
        label: 'car',
        smoothedBox: const Rect.fromLTRB(0.42, 0.48, 0.58, 0.62),
        confidence: 0.88,
        lastSeen: t0,
      );

      // Step rapidly across 8 frames (100ms apart) in central driving corridor
      late TemporalRiskAssessment last;
      for (int i = 1; i <= 8; i++) {
        final ts = t0.add(Duration(milliseconds: i * 100));
        final grow = i * 0.025;
        track.updateWithDetection(
          DetectedObject(
            label: 'car',
            confidence: 0.9,
            boundingBox: Rect.fromLTRB(
              0.42 - grow * 0.5,
              0.48 - grow * 0.4,
              0.58 + grow * 0.5,
              0.62 + grow * 1.1,
            ),
            type: RoadObjectType.roadVehicle,
          ),
          ts,
        );
        last = memory.updateFromTracks([track], now: ts, egoSpeedKmh: 52.0);
        if (i < 4) {
          expect(last.warningActive, isFalse);
        }
      }

      expect(last.warningActive, isTrue);
      expect(last.explanation, isNotNull);
      expect(last.explanation!.objectClass, contains('car'));
      expect(last.sceneState.estimatedMemoryBytes, greaterThan(0));
      expect(last.sceneState.estimatedMemoryBytes, lessThan(10240));
    });

    test('Corridor filter attenuates adjacent-lane pass while preserving ego-lane hazard', () {
      final t0 = DateTime(2026, 5, 1, 10, 0, 0);

      double runTrack(double centerX) {
        final mem = TemporalRiskMemory(config: TempoRiskConfig.contextDrive2);
        final track = TrackedObject(
          trackId: 7,
          type: RoadObjectType.roadVehicle,
          label: 'car',
          smoothedBox: Rect.fromCenter(center: Offset(centerX, 0.55), width: 0.14, height: 0.14),
          confidence: 0.85,
          lastSeen: t0,
        );
        var peak = 0.0;
        for (int i = 1; i <= 7; i++) {
          final ts = t0.add(Duration(milliseconds: i * 100));
          final s = 0.14 + i * 0.025;
          track.updateWithDetection(
            DetectedObject(
              label: 'car',
              confidence: 0.88,
              boundingBox: Rect.fromCenter(center: Offset(centerX, 0.55 + i * 0.02), width: s, height: s),
              type: RoadObjectType.roadVehicle,
            ),
            ts,
          );
          final res = mem.updateFromTracks([track], now: ts, egoSpeedKmh: 45.0);
          if (res.maxRisk > peak) peak = res.maxRisk;
        }
        return peak;
      }

      final centerRisk = runTrack(0.50);
      final adjacentRisk = runTrack(0.88);
      expect(centerRisk, greaterThan(adjacentRisk + 0.15));
    });

    test('Occlusion preserves entity temporarily then prunes after max missed frames', () {
      final mem = TemporalRiskMemory(config: TempoRiskConfig.contextDrive2);
      final t0 = DateTime(2026, 5, 1, 10, 0, 0);
      final track = TrackedObject(
        trackId: 2,
        type: RoadObjectType.vulnerableRoadUser,
        label: 'person',
        smoothedBox: const Rect.fromLTRB(0.45, 0.50, 0.55, 0.72),
        confidence: 0.82,
        lastSeen: t0,
      );
      mem.updateFromTracks([track], now: t0, egoSpeedKmh: 35.0);

      // 2 missed frames -> held as occluded
      var res = mem.updateFromTracks(
        const [],
        now: t0.add(const Duration(milliseconds: 200)),
        egoSpeedKmh: 35.0,
      );
      expect(res.entities.length, 1);
      expect(res.entities.first.status, EntityInteractionStatus.occluded);

      // After >1.2s / 6 missed frames -> pruned cleanly
      for (int k = 1; k <= 6; k++) {
        res = mem.updateFromTracks(
          const [],
          now: t0.add(Duration(milliseconds: 200 + k * 250)),
          egoSpeedKmh: 35.0,
        );
      }
      expect(res.entities, isEmpty);
    });
  });
}
