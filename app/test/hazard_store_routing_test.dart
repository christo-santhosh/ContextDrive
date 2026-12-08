import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:latlong2/latlong.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:app/models/context_vector.dart';
import 'package:app/models/hazard_record.dart';
import 'package:app/models/risk_event.dart';
import 'package:app/models/road_hazard.dart';
import 'package:app/services/cloud_sync_service.dart';
import 'package:app/services/hazard_store.dart';
import 'package:app/services/route_recommendation_service.dart';

void main() {
  sqfliteFfiInit();

  group('HazardStore SQLite Persistence, Deduplication & Cloud Sync', () {
    test('Inserts, spatial-bearing merges duplicates, exports CSV/JSON & decays freshness', () async {
      final store = HazardStore(
        databaseFactoryOverride: databaseFactoryFfi,
        databasePathOverride: inMemoryDatabasePath,
      );
      final t0 = DateTime(2026, 5, 1, 9, 0, 0);

      final first = await store.recordHazardObservation(
        hazardClass: RoadHazardClass.pothole,
        observationLat: 12.97160,
        observationLon: 77.59460,
        locationAccuracyMeters: 5.0,
        bearingDegrees: 90.0,
        confidence: 0.78,
        observedAt: t0,
        speedKmh: 36.0,
        sensorCorroborated: false,
        source: 'physical',
      );
      expect(first.repeatCount, 1);
      // Forward projected coordinate must advance slightly eastward (~bearing 90)
      expect(first.estimatedHazardLon, greaterThan(first.observationLon));

      // Repeat observation 4m nearby in same direction should merge rather than duplicate
      final t1 = t0.add(const Duration(minutes: 2));
      final merged = await store.recordHazardObservation(
        hazardClass: RoadHazardClass.pothole,
        observationLat: 12.97162,
        observationLon: 77.59462,
        locationAccuracyMeters: 4.5,
        bearingDegrees: 95.0,
        confidence: 0.88,
        observedAt: t1,
        speedKmh: 38.0,
        sensorCorroborated: true,
        bumpPeakMps2: 7.4,
        source: 'physical',
      );

      final all = await store.fetchAllHazards();
      expect(all.length, 1);
      expect(merged.repeatCount, 2);
      expect(merged.sensorCorroborated, isTrue);

      // Freshness decay at 14 days (~0.5) & >30 days (stale floor >= 0.15)
      expect(all.first.freshnessWeight(t1.add(const Duration(days: 14))), closeTo(0.5, 0.05));
      expect(all.first.freshnessState(t1.add(const Duration(days: 35))), HazardFreshnessState.stale);

      await store.insertRiskEvent(
        'trip_1',
        RiskEvent(
          level: RiskLevel.high,
          domain: RiskEventDomain.roadSurface,
          reason: 'Pothole ahead',
          recommendation: 'Slow down',
          evidence: const ['pothole conf 88%'],
          timestamp: t1,
        ),
      );
      final csv = await store.exportHazardsAsCsv();
      final jsonStr = await store.exportAsJson();
      expect(csv, contains('pothole'));
      expect(jsonDecode(jsonStr)['hazards'], hasLength(1));

      await store.close();
    });

    test('CloudSyncService works offline cleanly and syncs pending rows when Supabase configured', () async {
      final store = HazardStore(
        databaseFactoryOverride: databaseFactoryFfi,
        databasePathOverride: inMemoryDatabasePath,
      );
      await store.recordHazardObservation(
        hazardClass: RoadHazardClass.speedBreaker,
        observationLat: 12.9716,
        observationLon: 77.5946,
        locationAccuracyMeters: 4.0,
        confidence: 0.90,
        observedAt: DateTime(2026, 5, 1),
        source: 'carla',
      );

      // Unconfigured => strictly localOnly, returns 0 without throwing
      final localSync = CloudSyncService(store);
      expect(localSync.state, CloudSyncState.localOnly);
      expect(await localSync.syncPendingHazards(), 0);

      // Configured with mock HTTP 201 client
      var postCalled = false;
      final mockClient = MockClient((req) async {
        postCalled = true;
        expect(req.url.toString(), contains('/rest/v1/road_hazards'));
        return http.Response('[]', 201);
      });
      final onlineSync = CloudSyncService(
        store,
        httpClient: mockClient,
      )..configure(
          url: 'https://demo.supabase.co',
          anonKey: 'anon-test',
        );
      final syncedCount = await onlineSync.syncPendingHazards();
      expect(postCalled, isTrue);
      expect(syncedCount, 1);
      expect(await store.fetchPendingSyncHazards(), isEmpty);

      await store.close();
    });

    test('RouteRecommendationService avoids unobserved-zero-hazard trap and computes HRR%', () {
      final now = DateTime(2026, 5, 1, 12, 0);
      final origin = const LatLng(12.9700, 77.5900);
      final dest = const LatLng(12.9800, 77.5900);

      final routeCleanObserved = RouteOption(
        routeId: 'r_clean',
        name: 'Observed Clean Avenue',
        distanceKm: 2.0,
        estimatedDurationMinutes: 4.0,
        geometry: [origin, const LatLng(12.9750, 77.5900), dest],
      );
      final routeRoughObserved = RouteOption(
        routeId: 'r_rough',
        name: 'Rough Construction Street',
        distanceKm: 2.0,
        estimatedDurationMinutes: 4.0,
        geometry: [origin, const LatLng(12.9750, 77.5930), dest],
      );
      final routeUnobserved = RouteOption(
        routeId: 'r_unknown',
        name: 'Unobserved Alley',
        distanceKm: 1.9,
        estimatedDurationMinutes: 3.8,
        geometry: [origin, const LatLng(12.9750, 77.5860), dest],
      );

      final hazards = [
        HazardRecord(
          dedupKey: 'h1',
          hazardClass: RoadHazardClass.alligatorCrack,
          observationLat: 12.9750,
          observationLon: 77.5900,
          estimatedHazardLat: 12.9750,
          estimatedHazardLon: 77.5900,
          locationAccuracyMeters: 5,
          confidence: 0.7,
          severity: 15,
          firstObservedAt: now,
          lastConfirmedAt: now,
          source: 'physical',
        ),
        for (int i = 0; i < 4; i++)
          HazardRecord(
            dedupKey: 'hr_$i',
            hazardClass: RoadHazardClass.pothole,
            observationLat: 12.9750,
            observationLon: 77.5930,
            estimatedHazardLat: 12.9750,
            estimatedHazardLon: 77.5930,
            locationAccuracyMeters: 5,
            confidence: 0.9,
            severity: 20,
            firstObservedAt: now,
            lastConfirmedAt: now,
            source: 'physical',
          ),
      ];

      final coverage = [
        for (int s = 0; s <= 20; s++) ...[
          (
            lat: origin.latitude + (dest.latitude - origin.latitude) * (s / 20.0),
            lon: 77.5900,
            source: 'physical',
            observedAt: now,
          ),
          (
            lat: origin.latitude + (dest.latitude - origin.latitude) * (s / 20.0),
            lon: 77.5930,
            source: 'physical',
            observedAt: now,
          ),
        ]
      ];

      final evaluated = RouteRecommendationService.evaluateRouteOptions(
        routes: [routeCleanObserved, routeRoughObserved, routeUnobserved],
        hazards: hazards,
        observedCoverage: coverage,
        now: now,
      );

      final recommended = evaluated.firstWhere((e) => e.isRecommended);
      final unobserved = evaluated.firstWhere((e) => e.route.routeId == 'r_unknown');
      expect(recommended.route.routeId, 'r_clean');
      expect(recommended.baselineDensityReductionPct, greaterThan(50.0));
      expect(unobserved.hasLowCoverageWarning, isTrue);
      expect(unobserved.summaryLabel, contains('do NOT assume safe'));
    });
  });
}
