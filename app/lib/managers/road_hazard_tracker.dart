import 'dart:math' as math;
import 'dart:ui';

import '../models/road_hazard.dart';

/// Tracks road-surface hazards across frames to suppress single-frame flicker,
/// avoid duplicate GPS logging, and enable post-encounter bump corroboration.
class RoadHazardTracker {
  RoadHazardTracker({
    this.confidenceThreshold = 0.25,
    this.iouThreshold = 0.20,
    this.maxMissedFrames = 4,
    this.confirmationFrames = 2,
    this.maxTrackAge = const Duration(milliseconds: 1400),
    this.encounterWindow = const Duration(milliseconds: 2500),
    this.warningCooldown = const Duration(seconds: 6),
  });

  double confidenceThreshold;
  final double iouThreshold;
  final int maxMissedFrames;
  final int confirmationFrames;
  final Duration maxTrackAge;
  final Duration encounterWindow;
  final Duration warningCooldown;

  int _nextId = 1;
  final List<TrackedRoadHazard> _tracks = [];
  final List<TrackedRoadHazard> _recentlyPassed = [];

  List<TrackedRoadHazard> get activeTracks => List.unmodifiable(_tracks);
  List<TrackedRoadHazard> get recentlyPassed => List.unmodifiable(_recentlyPassed);

  List<TrackedRoadHazard> updateDetections(
    List<RoadHazardDetection> rawDetections, {
    DateTime? observationTime,
  }) {
    final now = observationTime ?? DateTime.now();
    _expireOldPassed(now);

    final filtered = rawDetections
        .where((d) => d.confidence >= confidenceThreshold)
        .toList();
    final matched = List<bool>.filled(filtered.length, false);

    for (final track in _tracks) {
      var bestScore = -1.0;
      var bestIdx = -1;

      for (int i = 0; i < filtered.length; i++) {
        if (matched[i]) continue;
        if (filtered[i].hazardClass != track.hazardClass) continue;

        final iou = _iou(track.smoothedBox, filtered[i].boundingBox);
        final dist = (track.smoothedBox.center - filtered[i].boundingBox.center).distance;
        // Road hazards move downward rapidly as ego drives over them; allow vertical continuation.
        final downwardShift = filtered[i].boundingBox.center.dy >= track.smoothedBox.center.dy - 0.05;
        final plausible = iou >= iouThreshold || (dist <= 0.24 && downwardShift);
        if (!plausible) continue;

        final score = iou + (1.0 - dist.clamp(0.0, 1.0)) * 0.3;
        if (score > bestScore) {
          bestScore = score;
          bestIdx = i;
        }
      }

      if (bestIdx != -1) {
        track.update(filtered[bestIdx], now);
        matched[bestIdx] = true;
        if (track.visibleFrames >= confirmationFrames &&
            track.warningState == RoadHazardWarningState.none) {
          track.warningState = RoadHazardWarningState.pending;
        }
      } else {
        track.missedFrames++;
      }
    }

    for (int i = 0; i < filtered.length; i++) {
      if (matched[i]) continue;
      final track = TrackedRoadHazard(
        trackId: _nextId++,
        hazardClass: filtered[i].hazardClass,
        smoothedBox: filtered[i].boundingBox,
        confidence: filtered[i].confidence,
        firstSeen: now,
      );
      if (confirmationFrames <= 1) {
        track.warningState = RoadHazardWarningState.pending;
      }
      _tracks.add(track);
    }

    // Move tracks that disappeared near bottom of camera frame into recentlyPassed
    // so an accelerometer bump within encounterWindow can corroborate them.
    final removing = <TrackedRoadHazard>[];
    for (final t in _tracks) {
      final expired = t.missedFrames >= maxMissedFrames ||
          now.difference(t.lastSeen) > maxTrackAge;
      if (expired) {
        if (t.visibleFrames >= confirmationFrames && t.bottomPosition >= 0.55) {
          t.encountered = true;
          t.encounteredAt = now;
          t.warningState = RoadHazardWarningState.encountered;
          _recentlyPassed.add(t);
        }
        removing.add(t);
      }
    }
    for (final t in removing) {
      _tracks.remove(t);
    }

    return List.unmodifiable(_tracks);
  }

  /// Checks whether an impact/bump spike at [now] corroborates a recently seen
  /// pothole or speed breaker that just passed under the vehicle's front view.
  TrackedRoadHazard? corroborateWithImpact(DateTime now) {
    _expireOldPassed(now);
    for (int i = _recentlyPassed.length - 1; i >= 0; i--) {
      final candidate = _recentlyPassed[i];
      if (!candidate.corroboratedByImpact &&
          (candidate.hazardClass == RoadHazardClass.pothole ||
              candidate.hazardClass == RoadHazardClass.speedBreaker ||
              candidate.hazardClass == RoadHazardClass.alligatorCrack)) {
        candidate.corroboratedByImpact = true;
        return candidate;
      }
    }
    return null;
  }

  bool shouldWarn(TrackedRoadHazard track, DateTime now) {
    if (track.visibleFrames < confirmationFrames) return false;
    if (track.lastWarnedAt != null &&
        now.difference(track.lastWarnedAt!) < warningCooldown) {
      return false;
    }
    return true;
  }

  void markWarned(TrackedRoadHazard track, DateTime now) {
    track.lastWarnedAt = now;
    track.warningState = RoadHazardWarningState.warned;
  }

  void _expireOldPassed(DateTime now) {
    _recentlyPassed.removeWhere(
      (t) => t.encounteredAt != null && now.difference(t.encounteredAt!) > encounterWindow,
    );
  }

  double _iou(Rect a, Rect b) {
    final x1 = math.max(a.left, b.left);
    final y1 = math.max(a.top, b.top);
    final x2 = math.min(a.right, b.right);
    final y2 = math.min(a.bottom, b.bottom);
    final inter = math.max(0.0, x2 - x1) * math.max(0.0, y2 - y1);
    final union = a.width * a.height + b.width * b.height - inter;
    return union <= 0 ? 0.0 : inter / union;
  }

  void reset() {
    _tracks.clear();
    _recentlyPassed.clear();
    _nextId = 1;
  }
}
