import 'dart:convert';
import 'dart:math' as math;

import 'package:http/http.dart' as http;
import 'package:latlong2/latlong.dart';

import '../models/hazard_record.dart';
import '../models/road_hazard.dart';
import 'hazard_store.dart';

class RouteOption {
  final String routeId;
  final String name;
  final double distanceKm;
  final double estimatedDurationMinutes;
  final List<LatLng> geometry;
  final bool isCarlaTopology;

  const RouteOption({
    required this.routeId,
    required this.name,
    required this.distanceKm,
    required this.estimatedDurationMinutes,
    required this.geometry,
    this.isCarlaTopology = false,
  });
}

class EvaluatedRoute {
  final RouteOption route;

  // RoadGuard exact baseline metrics: D_r = N_r / L_r
  final int hazardCount;
  final double baselineHazardDensityPerKm;
  final double? baselineDensityReductionPct;

  // ContextDrive 2.0 Coverage-Aware & Severity-Weighted metrics (Improvement 6)
  final double severityWeightedRiskPerKm;
  final double observedCoverageRatio; // [0..1] fraction of route points within 35m of observed telemetry
  final Map<RoadHazardClass, int> classDistribution;
  final double averageFreshness;
  final double averageConfidence;
  final bool hasLowCoverageWarning;
  final bool isRecommended;
  final String summaryLabel;

  const EvaluatedRoute({
    required this.route,
    required this.hazardCount,
    required this.baselineHazardDensityPerKm,
    this.baselineDensityReductionPct,
    required this.severityWeightedRiskPerKm,
    required this.observedCoverageRatio,
    required this.classDistribution,
    required this.averageFreshness,
    required this.averageConfidence,
    required this.hasLowCoverageWarning,
    required this.isRecommended,
    required this.summaryLabel,
  });
}

class RouteQueryResult {
  final List<EvaluatedRoute> routes;
  final String providerStatus;
  final bool providerAvailable;
  final String? errorMessage;

  const RouteQueryResult({
    required this.routes,
    required this.providerStatus,
    required this.providerAvailable,
    this.errorMessage,
  });
}

/// Abstract route provider allowing OSRM live street routing, CARLA map
/// topological alternative routes, and honest offline reporting.
abstract class RouteProvider {
  Future<({List<RouteOption> routes, String status, String? error})> fetchRoutes({
    required LatLng origin,
    required LatLng destination,
  });
}

class OsrmRouteProvider implements RouteProvider {
  OsrmRouteProvider({http.Client? client}) : _client = client ?? http.Client();
  final http.Client _client;

  @override
  Future<({List<RouteOption> routes, String status, String? error})> fetchRoutes({
    required LatLng origin,
    required LatLng destination,
  }) async {
    try {
      final url = Uri.parse(
        'https://router.project-osrm.org/route/v1/driving/'
        '${origin.longitude},${origin.latitude};${destination.longitude},${destination.latitude}'
        '?alternatives=true&overview=full&geometries=geojson',
      );
      final resp = await _client.get(url).timeout(const Duration(seconds: 7));
      if (resp.statusCode != 200) {
        return (
          routes: const <RouteOption>[],
          status: 'Provider HTTP ${resp.statusCode}',
          error: 'Route provider returned HTTP ${resp.statusCode}',
        );
      }
      final data = jsonDecode(resp.body) as Map<String, dynamic>;
      final rawRoutes = (data['routes'] as List<dynamic>? ?? const []);
      if (rawRoutes.isEmpty) {
        return (
          routes: const <RouteOption>[],
          status: 'No routes found',
          error: 'No drivable routes returned by provider.',
        );
      }

      final options = <RouteOption>[];
      for (int i = 0; i < rawRoutes.length; i++) {
        final r = rawRoutes[i] as Map<String, dynamic>;
        final distKm = ((r['distance'] as num?)?.toDouble() ?? 0.0) / 1000.0;
        final durMin = ((r['duration'] as num?)?.toDouble() ?? 0.0) / 60.0;
        final geom = r['geometry'] as Map<String, dynamic>?;
        final coords = (geom?['coordinates'] as List<dynamic>? ?? const []);
        final pts = coords
            .whereType<List>()
            .where((c) => c.length >= 2)
            .map((c) => LatLng((c[1] as num).toDouble(), (c[0] as num).toDouble()))
            .toList();
        if (distKm <= 0 || pts.length < 2) continue;
        options.add(RouteOption(
          routeId: 'osrm_${i + 1}',
          name: i == 0 ? 'Primary Street Route' : 'Alternative Route ${i + 1}',
          distanceKm: distKm,
          estimatedDurationMinutes: durMin,
          geometry: pts,
        ));
      }

      return (
        routes: options,
        status: 'OSRM Live Routing (${options.length} routes)',
        error: null,
      );
    } catch (e) {
      return (
        routes: const <RouteOption>[],
        status: 'Offline / Provider Unavailable',
        error: 'Unable to fetch routes while offline or provider unreachable ($e).',
      );
    }
  }
}

/// Evaluates alternative routes using both RoadGuard's baseline Hazard Density
/// (`N_r / L_r`) and ContextDrive 2.0's coverage-aware, severity/freshness-weighted
/// road-hazard exposure scoring.
class RouteRecommendationService {
  RouteRecommendationService({
    RouteProvider? provider,
  }) : _provider = provider ?? OsrmRouteProvider();

  final RouteProvider _provider;

  Future<RouteQueryResult> recommendRoutes({
    required LatLng origin,
    required LatLng destination,
    required List<HazardRecord> hazards,
    required List<({double lat, double lon, String source, DateTime observedAt})>
        observedCoverage,
    List<RouteOption>? overrideRoutes,
    DateTime? now,
  }) async {
    final evalNow = now ?? DateTime.now();

    final List<RouteOption> rawRoutes;
    final String status;
    final String? err;

    if (overrideRoutes != null) {
      rawRoutes = overrideRoutes;
      status = 'CARLA Topology Routes (${rawRoutes.length})';
      err = null;
    } else {
      final res = await _provider.fetchRoutes(origin: origin, destination: destination);
      rawRoutes = res.routes;
      status = res.status;
      err = res.error;
    }

    if (rawRoutes.isEmpty) {
      return RouteQueryResult(
        routes: const [],
        providerStatus: status,
        providerAvailable: false,
        errorMessage: err ?? 'No alternative routes available.',
      );
    }

    final evaluated = evaluateRouteOptions(
      routes: rawRoutes,
      hazards: hazards,
      observedCoverage: observedCoverage,
      now: evalNow,
    );

    return RouteQueryResult(
      routes: evaluated,
      providerStatus: status,
      providerAvailable: true,
    );
  }

  /// Pure, deterministic evaluation function testable offline without network calls.
  static List<EvaluatedRoute> evaluateRouteOptions({
    required List<RouteOption> routes,
    required List<HazardRecord> hazards,
    required List<({double lat, double lon, String source, DateTime observedAt})>
        observedCoverage,
    DateTime? now,
  }) {
    if (routes.isEmpty) return const [];
    final evalNow = now ?? DateTime.now();

    // First compute raw metrics per route
    final draft = <({
      RouteOption route,
      int count,
      double density,
      double weightedRiskPerKm,
      double coverageRatio,
      Map<RoadHazardClass, int> dist,
      double avgFresh,
      double avgConf,
    })>[];

    for (final route in routes) {
      final matchedHazards = <HazardRecord>[];
      final distMap = <RoadHazardClass, int>{};
      for (final h in hazards) {
        final minM = _minDistanceToPolylineMeters(
          LatLng(h.estimatedHazardLat, h.estimatedHazardLon),
          route.geometry,
        );
        // Include location uncertainty margin up to 35m
        final corridorRadius = math.max(25.0, math.min(h.locationAccuracyMeters + 12.0, 45.0));
        if (minM <= corridorRadius) {
          matchedHazards.add(h);
          distMap[h.hazardClass] = (distMap[h.hazardClass] ?? 0) + 1;
        }
      }

      // Compute observed telemetry coverage along sampled route points
      final samples = _sampleRoutePoints(route.geometry, maxSamples: 40);
      var covered = 0;
      if (observedCoverage.isNotEmpty && samples.isNotEmpty) {
        for (final pt in samples) {
          final isCovered = observedCoverage.any(
            (obs) =>
                HazardStore.haversineMeters(pt.latitude, pt.longitude, obs.lat, obs.lon) <=
                40.0,
          );
          if (isCovered) covered++;
        }
      }
      final coverageRatio = samples.isEmpty ? 0.0 : covered / samples.length;

      final lenKm = math.max(0.05, route.distanceKm);
      final density = matchedHazards.length / lenKm;

      var weightedSum = 0.0;
      var freshSum = 0.0;
      var confSum = 0.0;
      for (final h in matchedHazards) {
        final fresh = h.freshnessWeight(evalNow);
        final reliability = h.reliabilityScore(evalNow);
        final repeatFactor = 1.0 + math.min((h.repeatCount - 1) * 0.15, 0.75);
        weightedSum += h.severity * fresh * (0.5 + 0.5 * reliability) * repeatFactor;
        freshSum += fresh;
        confSum += h.confidence;
      }

      final weightedPerKm = weightedSum / lenKm;
      final avgFresh = matchedHazards.isEmpty ? 0.0 : freshSum / matchedHazards.length;
      final avgConf = matchedHazards.isEmpty ? 0.0 : confSum / matchedHazards.length;

      draft.add((
        route: route,
        count: matchedHazards.length,
        density: density,
        weightedRiskPerKm: weightedPerKm,
        coverageRatio: coverageRatio,
        dist: distMap,
        avgFresh: avgFresh,
        avgConf: avgConf,
      ));
    }

    // Choose best route accounting for BOTH hazard risk AND whether data coverage exists!
    // Never crown an unobserved route "Safest" over an observed low-hazard route.
    final minTime = draft.map((d) => d.route.estimatedDurationMinutes).reduce(math.min);
    final baselineMaxDensity = draft.map((d) => d.density).reduce(math.max);

    int bestIndex = 0;
    double bestCombinedScore = double.infinity;
    for (int i = 0; i < draft.length; i++) {
      final d = draft[i];
      final timePenalty = minTime > 0
          ? ((d.route.estimatedDurationMinutes - minTime) / minTime) * 4.0
          : 0.0;
      // Unknown/unobserved coverage incurs an explicit uncertainty penalty so it is not
      // naively treated as zero-risk safe asphalt.
      final uncertaintyPenalty = d.coverageRatio < 0.15 ? 18.0 : (1.0 - d.coverageRatio) * 5.0;
      final score = d.weightedRiskPerKm + timePenalty + uncertaintyPenalty;
      if (score < bestCombinedScore) {
        bestCombinedScore = score;
        bestIndex = i;
      }
    }

    final results = <EvaluatedRoute>[];
    for (int i = 0; i < draft.length; i++) {
      final d = draft[i];
      final lowCov = d.coverageRatio < 0.15;
      final hrr = baselineMaxDensity > 0
          ? ((baselineMaxDensity - d.density) / baselineMaxDensity) * 100.0
          : 0.0;
      final isBest = i == bestIndex;

      String label;
      if (lowCov && d.count == 0) {
        label = 'Insufficient coverage — do NOT assume safe';
      } else if (isBest) {
        label = 'Recommended (${d.density.toStringAsFixed(1)} hazards/km)';
      } else {
        label = '${d.count} hazards (${d.density.toStringAsFixed(1)}/km)';
      }

      results.add(EvaluatedRoute(
        route: d.route,
        hazardCount: d.count,
        baselineHazardDensityPerKm: d.density,
        baselineDensityReductionPct: hrr,
        severityWeightedRiskPerKm: d.weightedRiskPerKm,
        observedCoverageRatio: d.coverageRatio,
        classDistribution: d.dist,
        averageFreshness: d.avgFresh,
        averageConfidence: d.avgConf,
        hasLowCoverageWarning: lowCov,
        isRecommended: isBest,
        summaryLabel: label,
      ));
    }

    return results;
  }

  static List<LatLng> _sampleRoutePoints(List<LatLng> geometry, {int maxSamples = 40}) {
    if (geometry.length < 2) return geometry;
    // Interpolate evenly along every segment so sparse polylines don't over-weight endpoints.
    final interpolated = <LatLng>[];
    final perSeg = math.max(2, (maxSamples / (geometry.length - 1)).ceil());
    for (int i = 0; i < geometry.length - 1; i++) {
      final a = geometry[i];
      final b = geometry[i + 1];
      for (int k = 0; k < perSeg; k++) {
        final f = k / perSeg;
        interpolated.add(LatLng(
          a.latitude + (b.latitude - a.latitude) * f,
          a.longitude + (b.longitude - a.longitude) * f,
        ));
      }
    }
    interpolated.add(geometry.last);
    if (interpolated.length <= maxSamples) return interpolated;
    final step = interpolated.length / maxSamples;
    return List.generate(
      maxSamples,
      (i) => interpolated[(i * step).floor().clamp(0, interpolated.length - 1)],
    );
  }

  static double _minDistanceToPolylineMeters(LatLng pt, List<LatLng> line) {
    if (line.isEmpty) return double.infinity;
    var best = double.infinity;
    for (final vertex in line) {
      final d = HazardStore.haversineMeters(
        pt.latitude,
        pt.longitude,
        vertex.latitude,
        vertex.longitude,
      );
      if (d < best) best = d;
    }
    return best;
  }
}
