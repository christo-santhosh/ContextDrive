import '../models/risk_level.dart';

enum OverspeedBand {
  none,
  advisory,
  warning,
  critical,
}

class OverspeedConfig {
  /// Deadband above configured speed limit (+3 km/h avoids tiny GPS jitter).
  final double advisoryDeadbandKmh;
  final Duration advisorySustainedDuration;

  /// Clear moderate/high excess threshold (+7 km/h sustained for 3s).
  final double warningDeadbandKmh;
  final Duration warningSustainedDuration;

  /// Clearly excessive speed threshold (+20 km/h sustained for 3s).
  final double criticalDeadbandKmh;
  final Duration criticalSustainedDuration;

  /// Minimum road-matching confidence required for OSM speed limits to raise
  /// higher than an advisory alert.
  final double minHighSeverityConfidence;

  const OverspeedConfig({
    this.advisoryDeadbandKmh = 3.0,
    this.advisorySustainedDuration = const Duration(seconds: 5),
    this.warningDeadbandKmh = 7.0,
    this.warningSustainedDuration = const Duration(seconds: 3),
    this.criticalDeadbandKmh = 20.0,
    this.criticalSustainedDuration = const Duration(seconds: 3),
    this.minHighSeverityConfidence = 0.60,
  });
}

/// Evaluates persistent overspeed relative to a speed limit while filtering out
/// transient GPS spikes and low-confidence OpenStreetMap road matches.
class OverspeedMonitor {
  OverspeedMonitor({this.config = const OverspeedConfig()});

  final OverspeedConfig config;

  DateTime? _advisorySince;
  DateTime? _warningSince;
  DateTime? _criticalSince;

  void reset() {
    _advisorySince = null;
    _warningSince = null;
    _criticalSince = null;
  }

  OverspeedBand update({
    required double? speedKmh,
    required int? speedLimitKmh,
    required DateTime now,
    double confidence = 1.0,
    bool isOsmAdvisorySource = false,
  }) {
    if (speedKmh == null ||
        speedLimitKmh == null ||
        speedLimitKmh <= 0 ||
        speedKmh.isNaN) {
      reset();
      return OverspeedBand.none;
    }

    final excess = speedKmh - speedLimitKmh;
    if (excess < config.advisoryDeadbandKmh) {
      reset();
      return OverspeedBand.none;
    }

    _advisorySince ??= now;
    if (excess >= config.warningDeadbandKmh) {
      _warningSince ??= now;
    } else {
      _warningSince = null;
    }
    if (excess >= config.criticalDeadbandKmh) {
      _criticalSince ??= now;
    } else {
      _criticalSince = null;
    }

    // Treat uncertain/low-confidence map limits as advisory only: never raise a
    // high/critical warning from an ambiguous OpenStreetMap way match.
    final lowConfidenceOsm =
        isOsmAdvisorySource && confidence < config.minHighSeverityConfidence;
    if (!lowConfidenceOsm) {
      if (_criticalSince != null &&
          now.difference(_criticalSince!) >= config.criticalSustainedDuration) {
        return OverspeedBand.critical;
      }
      if (_warningSince != null &&
          now.difference(_warningSince!) >= config.warningSustainedDuration) {
        return OverspeedBand.warning;
      }
    }

    if (_advisorySince != null &&
        now.difference(_advisorySince!) >= config.advisorySustainedDuration) {
      return OverspeedBand.advisory;
    }

    return OverspeedBand.none;
  }

  static RiskLevel? riskLevelForBand(OverspeedBand band) => switch (band) {
        OverspeedBand.none => null,
        OverspeedBand.advisory => RiskLevel.moderate,
        OverspeedBand.warning => RiskLevel.high,
        OverspeedBand.critical => RiskLevel.critical,
      };
}
