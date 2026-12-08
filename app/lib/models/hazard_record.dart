import 'dart:math' as math;

import 'road_hazard.dart';

enum SyncStatus {
  pending,
  synced,
  failed,
  localOnly,
}

enum HazardFreshnessState {
  fresh,  // <= 7 days
  aging,  // 7..30 days
  stale,  // > 30 days
}

class HazardRecord {
  final int? id;
  final String dedupKey;
  final RoadHazardClass hazardClass;
  final double observationLat;
  final double observationLon;
  final double estimatedHazardLat;
  final double estimatedHazardLon;
  final double locationAccuracyMeters;
  final double? bearingDegrees;
  final double confidence;
  final int severity;
  final DateTime firstObservedAt;
  final DateTime lastConfirmedAt;
  final double? speedKmh;
  final int repeatCount;
  final bool sensorCorroborated;
  final double? bumpPeakMps2;
  final String source; // 'physical', 'carla', 'replay'
  final bool encountered;
  final SyncStatus syncStatus;

  const HazardRecord({
    this.id,
    required this.dedupKey,
    required this.hazardClass,
    required this.observationLat,
    required this.observationLon,
    required this.estimatedHazardLat,
    required this.estimatedHazardLon,
    required this.locationAccuracyMeters,
    this.bearingDegrees,
    required this.confidence,
    required this.severity,
    required this.firstObservedAt,
    required this.lastConfirmedAt,
    this.speedKmh,
    this.repeatCount = 1,
    this.sensorCorroborated = false,
    this.bumpPeakMps2,
    required this.source,
    this.encountered = false,
    this.syncStatus = SyncStatus.pending,
  });

  /// Exponential freshness decay (14-day half-life, floor 0.15) so stale hazards
  /// do not retain 100% weight forever.
  double freshnessWeight(DateTime now) {
    final ageDays = math.max(0.0, now.difference(lastConfirmedAt).inHours / 24.0);
    return math.max(0.15, math.pow(0.5, ageDays / 14.0).toDouble());
  }

  HazardFreshnessState freshnessState(DateTime now) {
    final ageDays = now.difference(lastConfirmedAt).inDays;
    if (ageDays <= 7) return HazardFreshnessState.fresh;
    if (ageDays <= 30) return HazardFreshnessState.aging;
    return HazardFreshnessState.stale;
  }

  /// Combined spatial & empirical reliability score in [0..1].
  double reliabilityScore(DateTime now) {
    final repeatBonus = (1.0 - math.exp(-0.45 * repeatCount)).clamp(0.0, 1.0);
    final accFactor = (1.0 - (locationAccuracyMeters / 40.0)).clamp(0.25, 1.0);
    final corrobBoost = sensorCorroborated ? 0.15 : 0.0;
    final raw = (0.45 * confidence + 0.30 * repeatBonus + 0.15 * accFactor + corrobBoost) *
        freshnessWeight(now);
    return raw.clamp(0.0, 1.0);
  }

  HazardRecord copyWith({
    int? id,
    double? observationLat,
    double? observationLon,
    double? estimatedHazardLat,
    double? estimatedHazardLon,
    double? locationAccuracyMeters,
    double? bearingDegrees,
    double? confidence,
    DateTime? lastConfirmedAt,
    double? speedKmh,
    int? repeatCount,
    bool? sensorCorroborated,
    double? bumpPeakMps2,
    bool? encountered,
    SyncStatus? syncStatus,
  }) =>
      HazardRecord(
        id: id ?? this.id,
        dedupKey: dedupKey,
        hazardClass: hazardClass,
        observationLat: observationLat ?? this.observationLat,
        observationLon: observationLon ?? this.observationLon,
        estimatedHazardLat: estimatedHazardLat ?? this.estimatedHazardLat,
        estimatedHazardLon: estimatedHazardLon ?? this.estimatedHazardLon,
        locationAccuracyMeters: locationAccuracyMeters ?? this.locationAccuracyMeters,
        bearingDegrees: bearingDegrees ?? this.bearingDegrees,
        confidence: confidence ?? this.confidence,
        severity: severity,
        firstObservedAt: firstObservedAt,
        lastConfirmedAt: lastConfirmedAt ?? this.lastConfirmedAt,
        speedKmh: speedKmh ?? this.speedKmh,
        repeatCount: repeatCount ?? this.repeatCount,
        sensorCorroborated: sensorCorroborated ?? this.sensorCorroborated,
        bumpPeakMps2: bumpPeakMps2 ?? this.bumpPeakMps2,
        source: source,
        encountered: encountered ?? this.encountered,
        syncStatus: syncStatus ?? this.syncStatus,
      );

  Map<String, dynamic> toDbMap() => {
        if (id != null) 'id': id,
        'dedup_key': dedupKey,
        'hazard_class': hazardClass.key,
        'observation_lat': observationLat,
        'observation_lon': observationLon,
        'estimated_hazard_lat': estimatedHazardLat,
        'estimated_hazard_lon': estimatedHazardLon,
        'location_accuracy_m': locationAccuracyMeters,
        'bearing_deg': bearingDegrees,
        'confidence': confidence,
        'severity': severity,
        'first_observed_at': firstObservedAt.toIso8601String(),
        'last_confirmed_at': lastConfirmedAt.toIso8601String(),
        'speed_kmh': speedKmh,
        'repeat_count': repeatCount,
        'sensor_corroborated': sensorCorroborated ? 1 : 0,
        'bump_peak_mps2': bumpPeakMps2,
        'source': source,
        'encountered': encountered ? 1 : 0,
        'sync_status': syncStatus.name,
      };

  factory HazardRecord.fromDbMap(Map<String, dynamic> map) {
    final cls = RoadHazardClassMetadata.fromLabel(map['hazard_class'] as String? ?? '') ??
        RoadHazardClass.pothole;
    final syncName = map['sync_status'] as String? ?? 'pending';
    return HazardRecord(
      id: map['id'] as int?,
      dedupKey: map['dedup_key'] as String? ?? '',
      hazardClass: cls,
      observationLat: (map['observation_lat'] as num).toDouble(),
      observationLon: (map['observation_lon'] as num).toDouble(),
      estimatedHazardLat: (map['estimated_hazard_lat'] as num).toDouble(),
      estimatedHazardLon: (map['estimated_hazard_lon'] as num).toDouble(),
      locationAccuracyMeters: (map['location_accuracy_m'] as num?)?.toDouble() ?? 15.0,
      bearingDegrees: (map['bearing_deg'] as num?)?.toDouble(),
      confidence: (map['confidence'] as num).toDouble(),
      severity: (map['severity'] as num?)?.toInt() ?? cls.baselineSeverity,
      firstObservedAt: DateTime.parse(map['first_observed_at'] as String),
      lastConfirmedAt: DateTime.parse(map['last_confirmed_at'] as String),
      speedKmh: (map['speed_kmh'] as num?)?.toDouble(),
      repeatCount: (map['repeat_count'] as num?)?.toInt() ?? 1,
      sensorCorroborated: (map['sensor_corroborated'] as num?)?.toInt() == 1,
      bumpPeakMps2: (map['bump_peak_mps2'] as num?)?.toDouble(),
      source: map['source'] as String? ?? 'physical',
      encountered: (map['encountered'] as num?)?.toInt() == 1,
      syncStatus: SyncStatus.values.firstWhere(
        (e) => e.name == syncName,
        orElse: () => SyncStatus.pending,
      ),
    );
  }

  /// Generates a deterministic spatial grid + class dedup key (~11 m grid cell).
  static String buildDedupKey(RoadHazardClass cls, double lat, double lon) {
    final latCell = (lat * 10000).round();
    final lonCell = (lon * 10000).round();
    return '${cls.key}_${latCell}_$lonCell';
  }
}

class TripSessionRecord {
  final int? id;
  final String sessionId;
  final String source; // 'physical', 'carla', 'replay'
  final DateTime startedAt;
  final DateTime? endedAt;
  final double distanceKm;
  final double averageSafetyScore;
  final int collisionWarnings;
  final int roadHazardsDetected;
  final int impactEvents;
  final String weatherSummary;

  const TripSessionRecord({
    this.id,
    required this.sessionId,
    required this.source,
    required this.startedAt,
    this.endedAt,
    this.distanceKm = 0.0,
    this.averageSafetyScore = 100.0,
    this.collisionWarnings = 0,
    this.roadHazardsDetected = 0,
    this.impactEvents = 0,
    this.weatherSummary = 'Unknown',
  });

  Map<String, dynamic> toDbMap() => {
        if (id != null) 'id': id,
        'session_id': sessionId,
        'source': source,
        'started_at': startedAt.toIso8601String(),
        'ended_at': endedAt?.toIso8601String(),
        'distance_km': distanceKm,
        'avg_safety_score': averageSafetyScore,
        'collision_warnings': collisionWarnings,
        'road_hazards_detected': roadHazardsDetected,
        'impact_events': impactEvents,
        'weather_summary': weatherSummary,
      };

  factory TripSessionRecord.fromDbMap(Map<String, dynamic> map) => TripSessionRecord(
        id: map['id'] as int?,
        sessionId: map['session_id'] as String,
        source: map['source'] as String? ?? 'physical',
        startedAt: DateTime.parse(map['started_at'] as String),
        endedAt: map['ended_at'] != null ? DateTime.parse(map['ended_at'] as String) : null,
        distanceKm: (map['distance_km'] as num?)?.toDouble() ?? 0.0,
        averageSafetyScore: (map['avg_safety_score'] as num?)?.toDouble() ?? 100.0,
        collisionWarnings: (map['collision_warnings'] as num?)?.toInt() ?? 0,
        roadHazardsDetected: (map['road_hazards_detected'] as num?)?.toInt() ?? 0,
        impactEvents: (map['impact_events'] as num?)?.toInt() ?? 0,
        weatherSummary: map['weather_summary'] as String? ?? 'Unknown',
      );
}
