import 'dart:async';
import 'dart:convert';
import 'package:http/http.dart' as http;

import 'hazard_store.dart';

class SpeedLimitEstimate {
  final int limitKmh;
  final String source;
  final double confidence;
  final String? roadName;
  final DateTime fetchedAt;

  const SpeedLimitEstimate({
    required this.limitKmh,
    required this.source,
    required this.confidence,
    required this.fetchedAt,
    this.roadName,
  });
}

typedef OverpassPostFn = Future<http.Response> Function(Uri uri, String body);

/// Coordinates OpenStreetMap Overpass speed-limit lookups with:
/// - In-flight request coalescing (prevents duplicate concurrent requests)
/// - Spatial + time caching (avoids re-querying the same road segment)
/// - Outdated async response rejection (via location distance & generation ID)
/// - Ambiguity-aware road-match confidence scoring
class SpeedLimitService {
  SpeedLimitService({
    OverpassPostFn? overpassPost,
    DateTime Function()? clock,
    this.minRequestInterval = const Duration(seconds: 30),
    this.spatialCacheRadiusMeters = 50.0,
    this.cacheTtl = const Duration(minutes: 2),
    this.staleResponseDistanceMeters = 200.0,
    this.requestTimeout = const Duration(seconds: 5),
  })  : _overpassPost = overpassPost ?? _defaultPost,
        _clock = clock ?? DateTime.now;

  static Future<http.Response> _defaultPost(Uri uri, String body) =>
      http.post(uri, body: body);

  final OverpassPostFn _overpassPost;
  final DateTime Function() _clock;
  final Duration minRequestInterval;
  final double spatialCacheRadiusMeters;
  final Duration cacheTtl;
  final double staleResponseDistanceMeters;
  final Duration requestTimeout;

  static final Uri _overpassUri =
      Uri.parse('https://overpass-api.de/api/interpreter');

  SpeedLimitEstimate? _currentEstimate;
  DateTime? _lastAttemptAt;
  double? _cachedLat;
  double? _cachedLon;
  double? _latestLat;
  double? _latestLon;

  int _requestGeneration = 0;
  Future<void>? _inFlightFuture;

  int _requestsSent = 0;
  int _cacheHits = 0;
  int _staleResponsesDropped = 0;

  SpeedLimitEstimate? get currentEstimate => _currentEstimate;
  int? get currentSpeedLimit => _currentEstimate?.limitKmh;
  double get confidence => _currentEstimate?.confidence ?? 0.0;
  String get source => _currentEstimate?.source ?? 'unavailable';
  String? get roadName => _currentEstimate?.roadName;
  bool get isAvailable => _currentEstimate != null;
  bool get inFlight => _inFlightFuture != null;
  int get requestsSent => _requestsSent;
  int get cacheHits => _cacheHits;
  int get staleResponsesDropped => _staleResponsesDropped;

  void reset() {
    _requestGeneration++;
    _currentEstimate = null;
    _lastAttemptAt = null;
    _cachedLat = null;
    _cachedLon = null;
    _latestLat = null;
    _latestLon = null;
  }

  /// Fetches or coalesces an Overpass speed-limit lookup for `(lat, lon)`.
  Future<void> updateSpeedLimit(double lat, double lon) async {
    final now = _clock();

    // If vehicle moved far from an earlier in-flight query origin, bump
    // generation so any slow in-flight response for the old road is ignored.
    if (_latestLat != null && _latestLon != null) {
      final jump = HazardStore.haversineMeters(_latestLat!, _latestLon!, lat, lon);
      if (jump > staleResponseDistanceMeters) {
        _requestGeneration++;
      }
    }
    _latestLat = lat;
    _latestLon = lon;

    // 1. Spatial + temporal cache check
    if (_currentEstimate != null &&
        _cachedLat != null &&
        _cachedLon != null) {
      final age = now.difference(_currentEstimate!.fetchedAt);
      final dist = HazardStore.haversineMeters(_cachedLat!, _cachedLon!, lat, lon);
      if (age <= cacheTtl && dist <= spatialCacheRadiusMeters) {
        _cacheHits++;
        return;
      }
    }

    // 2. Throttle interval check (still invalidate expired limit)
    if (_lastAttemptAt != null &&
        now.difference(_lastAttemptAt!) < minRequestInterval) {
      if (_currentEstimate != null &&
          now.difference(_currentEstimate!.fetchedAt) > cacheTtl) {
        _currentEstimate = null;
      }
      return;
    }

    // 3. Coalesce if an identical/current query is already in flight
    if (_inFlightFuture != null) {
      await _inFlightFuture;
      return;
    }

    final reqGen = _requestGeneration;
    _lastAttemptAt = now;
    final completer = Completer<void>();
    _inFlightFuture = completer.future;

    try {
      await _performOverpassQuery(lat, lon, reqGen, now);
    } finally {
      if (!completer.isCompleted) {
        completer.complete();
      }
      _inFlightFuture = null;
    }
  }

  Future<void> _performOverpassQuery(
    double lat,
    double lon,
    int reqGen,
    DateTime startedAt,
  ) async {
    final query = '[out:json];way(around:30, $lat, $lon)["maxspeed"];out tags;';
    _requestsSent++;

    try {
      final response =
          await _overpassPost(_overpassUri, query).timeout(requestTimeout);

      // Reject outdated response if coordinates jumped or reset occurred
      final latestLat = _latestLat;
      final latestLon = _latestLon;
      final movedFar = latestLat != null &&
          latestLon != null &&
          HazardStore.haversineMeters(lat, lon, latestLat, latestLon) >
              staleResponseDistanceMeters;
      if (reqGen != _requestGeneration || movedFar) {
        _staleResponsesDropped++;
        return;
      }

      if (response.statusCode == 200) {
        final data = json.decode(response.body);
        final elements = data is Map ? (data['elements'] as List?) : null;
        if (elements != null && elements.isNotEmpty) {
          final parsed = _parseElements(elements, _clock());
          if (parsed != null) {
            _currentEstimate = parsed;
            _cachedLat = lat;
            _cachedLon = lon;
            return;
          }
        }
      }
    } catch (_) {
      // Network/timeout failures fall back cleanly to expiry handling below.
    }

    if (_currentEstimate != null &&
        _clock().difference(_currentEstimate!.fetchedAt) > cacheTtl) {
      _currentEstimate = null;
    }
  }

  SpeedLimitEstimate? _parseElements(List<dynamic> elements, DateTime now) {
    final candidates = <({int limit, String? name, bool hasHighway})>[];
    for (final el in elements) {
      if (el is! Map) continue;
      final tags = el['tags'];
      if (tags is! Map || tags['maxspeed'] == null) continue;
      final parsed = _parseMaxspeedTag(tags['maxspeed'].toString());
      if (parsed == null) continue;
      candidates.add((
        limit: parsed,
        name: tags['name']?.toString(),
        hasHighway: tags['highway'] != null,
      ));
    }
    if (candidates.isEmpty) return null;

    final primary = candidates.first;
    final distinctLimits = candidates.map((c) => c.limit).toSet();

    double conf;
    if (distinctLimits.length > 1) {
      // Ambiguous intersection with differing maxspeed tags nearby -> low confidence
      conf = 0.40;
    } else if (primary.hasHighway && primary.name != null) {
      conf = 0.85;
    } else if (primary.hasHighway) {
      conf = 0.72;
    } else {
      conf = 0.55;
    }

    return SpeedLimitEstimate(
      limitKmh: primary.limit,
      source: 'osm_overpass',
      confidence: conf,
      roadName: primary.name,
      fetchedAt: now,
    );
  }

  static int? _parseMaxspeedTag(String raw) {
    final s = raw.trim().toLowerCase();
    final digits = int.tryParse(s.replaceAll(RegExp(r'[^0-9]'), ''));
    if (digits == null || digits <= 0) return null;
    if (s.contains('mph')) {
      return (digits * 1.60934).round();
    }
    return digits;
  }
}
