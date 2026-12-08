import 'context_vector.dart';

enum RiskEventDomain {
  traffic,
  roadSurface,
  vehicleMotion,
  environment,
  unified,
}

/// A structured session alert record stored in memory and persisted to SQLite
/// for trip history visualization and CSV/JSON export.
class RiskEvent {
  const RiskEvent({
    required this.level,
    required this.reason,
    required this.recommendation,
    required this.evidence,
    required this.timestamp,
    this.domain = RiskEventDomain.unified,
    this.trafficRiskScore = 0.0,
    this.roadSafetyScore = 100.0,
    this.speedKmh,
    this.latitude,
    this.longitude,
    this.source = 'physical',
  });

  final RiskLevel level;
  final String reason;
  final String recommendation;
  final List<String> evidence;
  final DateTime timestamp;
  final RiskEventDomain domain;
  final double trafficRiskScore;
  final double roadSafetyScore;
  final double? speedKmh;
  final double? latitude;
  final double? longitude;
  final String source;

  Map<String, dynamic> toJson() => {
        'level': level.name,
        'domain': domain.name,
        'reason': reason,
        'recommendation': recommendation,
        'evidence': evidence,
        'timestamp': timestamp.toIso8601String(),
        'trafficRiskScore': trafficRiskScore,
        'roadSafetyScore': roadSafetyScore,
        'speedKmh': speedKmh,
        'latitude': latitude,
        'longitude': longitude,
        'source': source,
      };
}
