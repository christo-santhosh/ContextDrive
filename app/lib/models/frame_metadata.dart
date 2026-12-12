/// Freshness lifecycle state for independent perception pipelines.
enum PerceptionAvailability {
  initializing,
  fresh,
  stale,
  unavailable,
}

/// Separates clean driver-facing overlays from dense developer diagnostics.
enum OverlayMode {
  driver,
  diagnostics,
}

/// Immutable capture & source metadata attached to every camera frame entering
/// traffic or road-hazard inference so asynchronous completions stay ordered
/// and isolated across source switches or session resets.
class FrameMetadata {
  final int sequenceNumber;
  final DateTime capturedAt;
  final int sourceGeneration;
  final String sourceName;
  final int? simulationFrame;
  final double? simulationTime;

  const FrameMetadata({
    required this.sequenceNumber,
    required this.capturedAt,
    required this.sourceGeneration,
    required this.sourceName,
    this.simulationFrame,
    this.simulationTime,
  });
}
