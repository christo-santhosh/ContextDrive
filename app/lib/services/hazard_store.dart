import 'dart:convert';
import 'dart:math' as math;

import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

import '../models/context_vector.dart';
import '../models/hazard_record.dart';
import '../models/risk_event.dart';
import '../models/road_hazard.dart';

/// Persistent local SQLite store for geographically associated road hazards,
/// duplicate spatial-bearing merging, recorded coverage Breadcrumbs, trip sessions,
/// and risk event history.
class HazardStore {
  HazardStore({
    this.databasePathOverride,
    this.databaseFactoryOverride,
  });

  final String? databasePathOverride;
  final DatabaseFactory? databaseFactoryOverride;

  Database? _db;

  Future<Database> get database async {
    if (_db != null && _db!.isOpen) return _db!;
    _db = await _open();
    return _db!;
  }

  Future<Database> _open() async {
    final factory = databaseFactoryOverride ?? databaseFactory;
    final String dbPath;
    if (databasePathOverride != null) {
      dbPath = databasePathOverride!;
    } else {
      final dir = await factory.getDatabasesPath();
      dbPath = p.join(dir, 'contextdrive_hazards_v2.db');
    }

    return factory.openDatabase(
      dbPath,
      options: OpenDatabaseOptions(
        version: 1,
        onCreate: (db, _) async {
          await db.execute('''
            CREATE TABLE hazards (
              id INTEGER PRIMARY KEY AUTOINCREMENT,
              dedup_key TEXT NOT NULL,
              hazard_class TEXT NOT NULL,
              observation_lat REAL NOT NULL,
              observation_lon REAL NOT NULL,
              estimated_hazard_lat REAL NOT NULL,
              estimated_hazard_lon REAL NOT NULL,
              location_accuracy_m REAL NOT NULL,
              bearing_deg REAL,
              confidence REAL NOT NULL,
              severity INTEGER NOT NULL,
              first_observed_at TEXT NOT NULL,
              last_confirmed_at TEXT NOT NULL,
              speed_kmh REAL,
              repeat_count INTEGER NOT NULL DEFAULT 1,
              sensor_corroborated INTEGER NOT NULL DEFAULT 0,
              bump_peak_mps2 REAL,
              source TEXT NOT NULL,
              encountered INTEGER NOT NULL DEFAULT 0,
              sync_status TEXT NOT NULL DEFAULT 'pending'
            )
          ''');
          await db.execute('''
            CREATE INDEX idx_hazards_class ON hazards(hazard_class)
          ''');
          await db.execute('''
            CREATE TABLE observed_segments (
              id INTEGER PRIMARY KEY AUTOINCREMENT,
              latitude REAL NOT NULL,
              longitude REAL NOT NULL,
              source TEXT NOT NULL,
              observed_at TEXT NOT NULL
            )
          ''');
          await db.execute('''
            CREATE TABLE trip_sessions (
              id INTEGER PRIMARY KEY AUTOINCREMENT,
              session_id TEXT UNIQUE NOT NULL,
              source TEXT NOT NULL,
              started_at TEXT NOT NULL,
              ended_at TEXT,
              distance_km REAL NOT NULL DEFAULT 0,
              avg_safety_score REAL NOT NULL DEFAULT 100,
              collision_warnings INTEGER NOT NULL DEFAULT 0,
              road_hazards_detected INTEGER NOT NULL DEFAULT 0,
              impact_events INTEGER NOT NULL DEFAULT 0,
              weather_summary TEXT NOT NULL DEFAULT 'Unknown'
            )
          ''');
          await db.execute('''
            CREATE TABLE risk_events (
              id INTEGER PRIMARY KEY AUTOINCREMENT,
              session_id TEXT NOT NULL,
              level TEXT NOT NULL,
              domain TEXT NOT NULL,
              reason TEXT NOT NULL,
              recommendation TEXT NOT NULL,
              evidence_json TEXT NOT NULL,
              traffic_score REAL NOT NULL DEFAULT 0,
              road_safety_score REAL NOT NULL DEFAULT 100,
              speed_kmh REAL,
              latitude REAL,
              longitude REAL,
              source TEXT NOT NULL,
              timestamp TEXT NOT NULL
            )
          ''');
        },
      ),
    );
  }

  /// Inserts or merges a road-hazard observation. Keeps GPS observation location
  /// separate from an approximate forward-projected hazard point (~8-15m along bearing
  /// when vehicle is moving and bearing is valid).
  Future<HazardRecord> recordHazardObservation({
    required RoadHazardClass hazardClass,
    required double observationLat,
    required double observationLon,
    required double locationAccuracyMeters,
    double? bearingDegrees,
    required double confidence,
    required DateTime observedAt,
    double? speedKmh,
    bool sensorCorroborated = false,
    double? bumpPeakMps2,
    required String source,
    bool encountered = false,
    double? forwardOffsetMeters,
  }) async {
    final db = await database;

    final offsetM = forwardOffsetMeters ??
        (bearingDegrees != null && !encountered && (speedKmh ?? 0) > 5.0 ? 8.0 : 0.0);
    final est = offsetM > 0 && bearingDegrees != null
        ? projectForwardCoordinate(observationLat, observationLon, bearingDegrees, offsetM)
        : (lat: observationLat, lon: observationLon);

    // Search nearby hazards of same class within adaptive accuracy radius
    final mergeRadiusMeters = math.max(15.0, math.min(locationAccuracyMeters * 1.2, 35.0));
    final candidates = await db.query(
      'hazards',
      where: 'hazard_class = ?',
      whereArgs: [hazardClass.key],
    );

    HazardRecord? match;
    var bestDist = double.infinity;
    for (final row in candidates) {
      final rec = HazardRecord.fromDbMap(row);
      final dist = haversineMeters(est.lat, est.lon, rec.estimatedHazardLat, rec.estimatedHazardLon);
      if (dist > mergeRadiusMeters) continue;

      if (bearingDegrees != null && rec.bearingDegrees != null) {
        final angleDiff = _angularDiffDegrees(bearingDegrees, rec.bearingDegrees!);
        if (angleDiff > 55.0 && dist > 10.0) continue; // Opposite carriageway
      }

      if (dist < bestDist) {
        bestDist = dist;
        match = rec;
      }
    }

    if (match != null) {
      final newCount = match.repeatCount + 1;
      final blendedConf = ((match.confidence * match.repeatCount + confidence) / newCount)
          .clamp(0.0, 1.0);
      final updated = match.copyWith(
        observationLat: observationLat,
        observationLon: observationLon,
        estimatedHazardLat:
            (match.estimatedHazardLat * match.repeatCount + est.lat) / newCount,
        estimatedHazardLon:
            (match.estimatedHazardLon * match.repeatCount + est.lon) / newCount,
        locationAccuracyMeters: math.min(match.locationAccuracyMeters, locationAccuracyMeters),
        bearingDegrees: bearingDegrees ?? match.bearingDegrees,
        confidence: sensorCorroborated ? math.min(1.0, blendedConf + 0.08) : blendedConf,
        lastConfirmedAt: observedAt,
        speedKmh: speedKmh ?? match.speedKmh,
        repeatCount: newCount,
        sensorCorroborated: match.sensorCorroborated || sensorCorroborated,
        bumpPeakMps2: bumpPeakMps2 != null
            ? math.max(match.bumpPeakMps2 ?? 0.0, bumpPeakMps2)
            : match.bumpPeakMps2,
        encountered: match.encountered || encountered,
        syncStatus: SyncStatus.pending,
      );
      await db.update(
        'hazards',
        updated.toDbMap(),
        where: 'id = ?',
        whereArgs: [match.id],
      );
      return updated;
    }

    final record = HazardRecord(
      dedupKey: HazardRecord.buildDedupKey(hazardClass, est.lat, est.lon),
      hazardClass: hazardClass,
      observationLat: observationLat,
      observationLon: observationLon,
      estimatedHazardLat: est.lat,
      estimatedHazardLon: est.lon,
      locationAccuracyMeters: locationAccuracyMeters,
      bearingDegrees: bearingDegrees,
      confidence: confidence,
      severity: hazardClass.baselineSeverity,
      firstObservedAt: observedAt,
      lastConfirmedAt: observedAt,
      speedKmh: speedKmh,
      repeatCount: 1,
      sensorCorroborated: sensorCorroborated,
      bumpPeakMps2: bumpPeakMps2,
      source: source,
      encountered: encountered,
      syncStatus: SyncStatus.pending,
    );
    final newId = await db.insert('hazards', record.toDbMap());
    return record.copyWith(id: newId);
  }

  Future<List<HazardRecord>> fetchAllHazards() async {
    final db = await database;
    final rows = await db.query('hazards', orderBy: 'last_confirmed_at DESC');
    return rows.map(HazardRecord.fromDbMap).toList();
  }

  Future<List<HazardRecord>> fetchPendingSyncHazards({int limit = 50}) async {
    final db = await database;
    final rows = await db.query(
      'hazards',
      where: 'sync_status IN (?, ?)',
      whereArgs: [SyncStatus.pending.name, SyncStatus.failed.name],
      limit: limit,
    );
    return rows.map(HazardRecord.fromDbMap).toList();
  }

  Future<void> markSyncStatus(List<int> ids, SyncStatus status) async {
    if (ids.isEmpty) return;
    final db = await database;
    final placeholders = List.filled(ids.length, '?').join(',');
    await db.update(
      'hazards',
      {'sync_status': status.name},
      where: 'id IN ($placeholders)',
      whereArgs: ids,
    );
  }

  /// Records a traversed coordinate so route recommendation knows which roads have
  /// genuine observation coverage vs unobserved roads.
  Future<void> recordObservedCoverage({
    required double latitude,
    required double longitude,
    required String source,
    required DateTime observedAt,
  }) async {
    final db = await database;
    await db.insert('observed_segments', {
      'latitude': latitude,
      'longitude': longitude,
      'source': source,
      'observed_at': observedAt.toIso8601String(),
    });
  }

  Future<List<({double lat, double lon, String source, DateTime observedAt})>>
      fetchObservedCoverage() async {
    final db = await database;
    final rows = await db.query('observed_segments', orderBy: 'observed_at DESC');
    return rows
        .map((r) => (
              lat: (r['latitude'] as num).toDouble(),
              lon: (r['longitude'] as num).toDouble(),
              source: r['source'] as String? ?? 'physical',
              observedAt: DateTime.parse(r['observed_at'] as String),
            ))
        .toList();
  }

  Future<void> upsertTripSession(TripSessionRecord session) async {
    final db = await database;
    await db.insert(
      'trip_sessions',
      session.toDbMap(),
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  Future<List<TripSessionRecord>> fetchTripSessions() async {
    final db = await database;
    final rows = await db.query('trip_sessions', orderBy: 'started_at DESC');
    return rows.map(TripSessionRecord.fromDbMap).toList();
  }

  Future<void> insertRiskEvent(String sessionId, RiskEvent event) async {
    final db = await database;
    await db.insert('risk_events', {
      'session_id': sessionId,
      'level': event.level.name,
      'domain': event.domain.name,
      'reason': event.reason,
      'recommendation': event.recommendation,
      'evidence_json': jsonEncode(event.evidence),
      'traffic_score': event.trafficRiskScore,
      'road_safety_score': event.roadSafetyScore,
      'speed_kmh': event.speedKmh,
      'latitude': event.latitude,
      'longitude': event.longitude,
      'source': event.source,
      'timestamp': event.timestamp.toIso8601String(),
    });
  }

  Future<List<RiskEvent>> fetchRiskEvents({String? sessionId, int limit = 200}) async {
    final db = await database;
    final rows = await db.query(
      'risk_events',
      where: sessionId != null ? 'session_id = ?' : null,
      whereArgs: sessionId != null ? [sessionId] : null,
      orderBy: 'timestamp DESC',
      limit: limit,
    );
    return rows.map((r) {
      final levelName = r['level'] as String? ?? 'low';
      final domainName = r['domain'] as String? ?? 'unified';
      final evidenceList = (jsonDecode(r['evidence_json'] as String? ?? '[]') as List)
          .map((e) => e.toString())
          .toList();
      return RiskEvent(
        level: RiskLevel.values.firstWhere((e) => e.name == levelName, orElse: () => RiskLevel.low),
        domain: RiskEventDomain.values.firstWhere(
          (e) => e.name == domainName,
          orElse: () => RiskEventDomain.unified,
        ),
        reason: r['reason'] as String? ?? '',
        recommendation: r['recommendation'] as String? ?? '',
        evidence: evidenceList,
        trafficRiskScore: (r['traffic_score'] as num?)?.toDouble() ?? 0.0,
        roadSafetyScore: (r['road_safety_score'] as num?)?.toDouble() ?? 100.0,
        speedKmh: (r['speed_kmh'] as num?)?.toDouble(),
        latitude: (r['latitude'] as num?)?.toDouble(),
        longitude: (r['longitude'] as num?)?.toDouble(),
        source: r['source'] as String? ?? 'physical',
        timestamp: DateTime.parse(r['timestamp'] as String),
      );
    }).toList();
  }

  Future<String> exportAsJson() async {
    final hazards = await fetchAllHazards();
    final sessions = await fetchTripSessions();
    final events = await fetchRiskEvents(limit: 500);
    return const JsonEncoder.withIndent('  ').convert({
      'exportedAt': DateTime.now().toIso8601String(),
      'sessions': sessions.map((s) => s.toDbMap()).toList(),
      'hazards': hazards.map((h) => h.toDbMap()).toList(),
      'events': events.map((e) => e.toJson()).toList(),
    });
  }

  Future<String> exportHazardsAsCsv() async {
    final hazards = await fetchAllHazards();
    final buf = StringBuffer();
    buf.writeln(
      'id,dedup_key,hazard_class,obs_lat,obs_lon,est_lat,est_lon,accuracy_m,'
      'bearing_deg,confidence,severity,repeat_count,corroborated,source,first_seen,last_confirmed',
    );
    for (final h in hazards) {
      buf.writeln([
        h.id ?? '',
        h.dedupKey,
        h.hazardClass.key,
        h.observationLat.toStringAsFixed(6),
        h.observationLon.toStringAsFixed(6),
        h.estimatedHazardLat.toStringAsFixed(6),
        h.estimatedHazardLon.toStringAsFixed(6),
        h.locationAccuracyMeters.toStringAsFixed(1),
        h.bearingDegrees?.toStringAsFixed(1) ?? '',
        h.confidence.toStringAsFixed(3),
        h.severity,
        h.repeatCount,
        h.sensorCorroborated,
        h.source,
        h.firstObservedAt.toIso8601String(),
        h.lastConfirmedAt.toIso8601String(),
      ].join(','));
    }
    return buf.toString();
  }

  Future<void> clearAllData() async {
    final db = await database;
    await db.delete('hazards');
    await db.delete('observed_segments');
    await db.delete('trip_sessions');
    await db.delete('risk_events');
  }

  Future<void> close() async {
    await _db?.close();
    _db = null;
  }

  static double haversineMeters(double lat1, double lon1, double lat2, double lon2) {
    const r = 6371000.0;
    final dLat = (lat2 - lat1) * math.pi / 180.0;
    final dLon = (lon2 - lon1) * math.pi / 180.0;
    final a = math.sin(dLat / 2) * math.sin(dLat / 2) +
        math.cos(lat1 * math.pi / 180.0) *
            math.cos(lat2 * math.pi / 180.0) *
            math.sin(dLon / 2) *
            math.sin(dLon / 2);
    return r * 2.0 * math.atan2(math.sqrt(a), math.sqrt(1.0 - a));
  }

  static ({double lat, double lon}) projectForwardCoordinate(
    double lat,
    double lon,
    double bearingDegrees,
    double distanceMeters,
  ) {
    const earthRadius = 6371000.0;
    final brng = bearingDegrees * math.pi / 180.0;
    final lat1 = lat * math.pi / 180.0;
    final lon1 = lon * math.pi / 180.0;
    final angDist = distanceMeters / earthRadius;

    final lat2 = math.asin(
      math.sin(lat1) * math.cos(angDist) +
          math.cos(lat1) * math.sin(angDist) * math.cos(brng),
    );
    final lon2 = lon1 +
        math.atan2(
          math.sin(brng) * math.sin(angDist) * math.cos(lat1),
          math.cos(angDist) - math.sin(lat1) * math.sin(lat2),
        );
    return (lat: lat2 * 180.0 / math.pi, lon: lon2 * 180.0 / math.pi);
  }

  static double _angularDiffDegrees(double a, double b) {
    final diff = ((a - b) % 360.0 + 360.0) % 360.0;
    return diff > 180.0 ? 360.0 - diff : diff;
  }
}
