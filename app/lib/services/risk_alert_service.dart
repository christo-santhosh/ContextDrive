import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../models/context_vector.dart';

/// Speaks only meaningful risk changes. The cooldown prevents a noisy camera
/// stream from repeating the same warning on every evaluation cycle.
class RiskAlertService {
  static const MethodChannel _channel = MethodChannel('contextdrive/voice_alerts');
  DateTime? _lastAnnouncementAt;
  RiskLevel? _lastAnnouncedLevel;
  RiskLevel? _cooldownLevel;

  Future<void> announce(
    RiskAssessment assessment, {
    required bool enabled,
    bool force = false,
    DateTime? nowOverride,
  }) async {
    if (!enabled ||
        !assessment.hasHazard ||
        assessment.isStale ||
        (assessment.explanation?.isPassive ?? false)) {
      return;
    }
    if (assessment.explanation != null &&
        assessment.explanation!.audioMessage.trim().isEmpty &&
        assessment.primaryDomain == 'road') {
      return;
    }

    final now = nowOverride ?? DateTime.now();
    final cooldown = (assessment.level == RiskLevel.high ||
            assessment.level == RiskLevel.critical)
        ? const Duration(seconds: 6)
        : const Duration(seconds: 12);
    final recentlyAnnounced = _lastAnnouncementAt != null &&
        now.difference(_lastAnnouncementAt!) < cooldown;

    final referenceLevel =
        _lastAnnouncedLevel ?? (recentlyAnnounced ? _cooldownLevel : null);
    final isEscalation = referenceLevel == null ||
        _severity(assessment.level) > _severity(referenceLevel);

    if (!force && recentlyAnnounced && !isEscalation) {
      return;
    }

    final prevAt = _lastAnnouncementAt;
    final prevLevel = _lastAnnouncedLevel;
    final prevCooldown = _cooldownLevel;
    _lastAnnouncementAt = now;
    _lastAnnouncedLevel = assessment.level;
    _cooldownLevel = assessment.level;

    try {
      await _channel.invokeMethod<void>('speak', {
        'message': _voiceMessage(assessment),
      });
    } catch (error) {
      _lastAnnouncementAt = prevAt;
      _lastAnnouncedLevel = prevLevel;
      _cooldownLevel = prevCooldown;
      // A missing or disabled system TTS engine must never stop the driving UI.
      debugPrint('Voice alert unavailable: $error');
    }
  }

  Future<void> stop() async {
    try {
      await _channel.invokeMethod<void>('stop');
    } catch (error) {
      debugPrint('Unable to stop voice alert: $error');
    }
  }

  void clearActiveAlert({bool preserveCooldown = false}) {
    _lastAnnouncedLevel = null;
    if (!preserveCooldown) {
      _lastAnnouncementAt = null;
      _cooldownLevel = null;
    }
  }

  Future<void> dispose() => stop();

  int _severity(RiskLevel level) {
    switch (level) {
      case RiskLevel.low:
        return 0;
      case RiskLevel.moderate:
        return 1;
      case RiskLevel.high:
        return 2;
      case RiskLevel.critical:
        return 3;
    }
  }

  String _voiceMessage(RiskAssessment assessment) {
    final structuredAudio = assessment.explanation?.audioMessage.trim() ?? '';
    if (structuredAudio.isNotEmpty) {
      return structuredAudio;
    }
    final advice = assessment.recommendation.trim();
    return advice.isNotEmpty ? advice : assessment.howExplanation.trim();
  }
}
