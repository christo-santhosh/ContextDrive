import 'dart:collection';

import '../models/frame_metadata.dart';

/// Rolling integer latency window (e.g. inference or risk-eval duration ms)
/// yielding p50/p95 without allocating on every query.
class RollingLatencyStats {
  RollingLatencyStats({this.capacity = 30});

  final int capacity;
  final ListQueue<int> _samples = ListQueue<int>();

  int get count => _samples.length;
  int? get latestMs => _samples.isEmpty ? null : _samples.last;

  void add(int durationMs) {
    final safeMs = durationMs < 0 ? 0 : durationMs;
    if (_samples.length >= capacity) {
      _samples.removeFirst();
    }
    _samples.addLast(safeMs);
  }

  int? get p50Ms => _percentile(0.50);
  int? get p95Ms => _percentile(0.95);

  int? _percentile(double q) {
    if (_samples.isEmpty) return null;
    final sorted = _samples.toList()..sort();
    final idx = ((sorted.length - 1) * q).round().clamp(0, sorted.length - 1);
    return sorted[idx];
  }

  void clear() => _samples.clear();
}

/// Coordinates independent asynchronous perception pipelines (Traffic YOLO26n
/// and RoadGuard INT8) so:
/// - Out-of-order results within the same pipeline are rejected.
/// - Slow results older than [maxFrameAge] are dropped.
/// - Results from an obsolete camera source/session generation cannot corrupt
///   current state.
/// - Traffic and road ordering remain independent (a newer traffic result does
///   not block a valid in-flight road observation for a slightly older frame).
class PerceptionCoordinator {
  PerceptionCoordinator({
    this.maxFrameAge = const Duration(milliseconds: 1200),
  });

  final Duration maxFrameAge;

  int _sourceGeneration = 1;
  int _nextPhoneSequence = 0;

  int _lastAcceptedTrafficSeq = 0;
  int _lastAcceptedRoadSeq = 0;

  int _staleRejectedCount = 0;
  int _outOfOrderRejectedCount = 0;
  int _oldSourceRejectedCount = 0;

  int get sourceGeneration => _sourceGeneration;
  int get lastAcceptedTrafficSeq => _lastAcceptedTrafficSeq;
  int get lastAcceptedRoadSeq => _lastAcceptedRoadSeq;
  int get staleRejectedCount => _staleRejectedCount;
  int get outOfOrderRejectedCount => _outOfOrderRejectedCount;
  int get oldSourceRejectedCount => _oldSourceRejectedCount;

  /// Generates a fresh monotonic [FrameMetadata] token for physical phone frames.
  FrameMetadata nextPhoneFrame({DateTime? capturedAt}) {
    _nextPhoneSequence++;
    return FrameMetadata(
      sequenceNumber: _nextPhoneSequence,
      capturedAt: capturedAt ?? DateTime.now(),
      sourceGeneration: _sourceGeneration,
      sourceName: 'phone',
    );
  }

  /// Advances the active source/session generation and resets per-pipeline
  /// sequence watermarks so any late completion from the old source is ignored.
  int resetForSourceChange() {
    _sourceGeneration++;
    _nextPhoneSequence = 0;
    _lastAcceptedTrafficSeq = 0;
    _lastAcceptedRoadSeq = 0;
    return _sourceGeneration;
  }

  bool isValidMetadata(FrameMetadata meta, {DateTime? now}) {
    final current = now ?? DateTime.now();
    if (meta.sourceGeneration != _sourceGeneration) {
      _oldSourceRejectedCount++;
      return false;
    }
    if (current.difference(meta.capturedAt) > maxFrameAge) {
      _staleRejectedCount++;
      return false;
    }
    return true;
  }

  bool shouldAcceptTrafficResult(FrameMetadata meta, {DateTime? now}) {
    if (!isValidMetadata(meta, now: now)) return false;
    if (meta.sequenceNumber <= _lastAcceptedTrafficSeq) {
      _outOfOrderRejectedCount++;
      return false;
    }
    _lastAcceptedTrafficSeq = meta.sequenceNumber;
    return true;
  }

  bool shouldAcceptRoadResult(FrameMetadata meta, {DateTime? now}) {
    if (!isValidMetadata(meta, now: now)) return false;
    if (meta.sequenceNumber <= _lastAcceptedRoadSeq) {
      _outOfOrderRejectedCount++;
      return false;
    }
    _lastAcceptedRoadSeq = meta.sequenceNumber;
    return true;
  }
}
