import 'dart:math';
import 'dart:ui';
import '../models/detected_object.dart';
import '../models/tracked_object.dart';

class ObjectTracker {
  int _nextTrackId = 1;
  final List<TrackedObject> _tracks = [];

  final double iouThreshold;
  final int maxMissedFrames;
  static const maxTrackAge = Duration(milliseconds: 900);

  ObjectTracker({
    this.iouThreshold = 0.3,
    this.maxMissedFrames = 5,
  });

  List<TrackedObject> get activeTracks => List.unmodifiable(_tracks);

  List<TrackedObject> updateTracks(
    List<DetectedObject> detections, {
    DateTime? observationTime,
  }) {
    final now = observationTime ?? DateTime.now();
    expireStale(now);

    final matchedDetections = List.filled(detections.length, false);

    // Prefer longest-lived tracks first during greedy IoU matching
    final orderedTracks = List<TrackedObject>.from(_tracks)
      ..sort((a, b) => b.visibleFrames.compareTo(a.visibleFrames));

    for (final track in orderedTracks) {
      double bestScore = -1.0;
      int bestDetectionIdx = -1;

      for (int i = 0; i < detections.length; i++) {
        if (matchedDetections[i]) continue;
        if (detections[i].type != track.type) continue;
        // Use normalized tracking group (so `car` <-> `truck` maintains ID).
        if (detections[i].trackingGroup != track.trackingGroup) continue;

        final iou = _calculateIoU(track.smoothedBox, detections[i].boundingBox);
        final isIoUMatch = iou > iouThreshold;
        final isApproachMatch = _isPlausibleApproachMatch(track, detections[i]);
        if (!isIoUMatch && !isApproachMatch) continue;

        final score = isIoUMatch ? iou + 1.0 : iou;
        if (score > bestScore) {
          bestScore = score;
          bestDetectionIdx = i;
        }
      }

      if (bestDetectionIdx != -1) {
        track.updateWithDetection(detections[bestDetectionIdx], now);
        matchedDetections[bestDetectionIdx] = true;
      } else {
        track.framesMissed++;
      }
    }

    for (int i = 0; i < detections.length; i++) {
      if (!matchedDetections[i]) {
        _tracks.add(TrackedObject(
          trackId: _nextTrackId++,
          type: detections[i].type,
          label: detections[i].label,
          trackingGroup: detections[i].trackingGroup,
          smoothedBox: detections[i].boundingBox,
          confidence: detections[i].confidence,
          lastSeen: now,
        ));
      }
    }

    _tracks.removeWhere((t) => t.framesMissed >= maxMissedFrames);
    return _tracks;
  }

  /// Expires tracks by wall-clock age as well as missed inference frames.
  void expireStale(DateTime now) {
    _tracks.removeWhere((track) => now.difference(track.lastSeen) > maxTrackAge);
  }

  bool _isPlausibleApproachMatch(TrackedObject track, DetectedObject detection) {
    if (track.trackingGroup != detection.trackingGroup || track.type != detection.type) {
      return false;
    }
    final oldArea = track.area;
    final newArea = detection.boundingBox.width * detection.boundingBox.height;
    if (oldArea <= 0 || newArea <= 0) return false;
    final ratio = newArea / oldArea;
    if (ratio < 0.25 || ratio > 4.0) return false;
    final dx = track.smoothedBox.center.dx - detection.boundingBox.center.dx;
    final dy = track.smoothedBox.center.dy - detection.boundingBox.center.dy;
    return dx * dx + dy * dy <= 0.0225; // centre movement <= 15% of frame
  }

  double _calculateIoU(Rect boxA, Rect boxB) {
    final xA = max(boxA.left, boxB.left);
    final yA = max(boxA.top, boxB.top);
    final xB = min(boxA.right, boxB.right);
    final yB = min(boxA.bottom, boxB.bottom);

    final intersectionArea = max(0.0, xB - xA) * max(0.0, yB - yA);
    final boxAArea = boxA.width * boxA.height;
    final boxBArea = boxB.width * boxB.height;
    final union = boxAArea + boxBArea - intersectionArea;
    if (union <= 0) return 0.0;
    return intersectionArea / union;
  }

  void reset() {
    _tracks.clear();
    _nextTrackId = 1;
  }
}
