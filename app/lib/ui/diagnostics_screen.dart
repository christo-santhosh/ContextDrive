import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../managers/risk_manager.dart';
import '../models/context_vector.dart';
import '../services/carla_camera_stream_service.dart';
import '../services/carla_demo_service.dart';
import '../services/gps_service.dart';

/// Real-time Runtime & Benchmarking Diagnostics screen exposing measured FPS,
/// rolling p50/p95 inference latencies, scheduling skip state, independent
/// traffic/road freshness states, speed-limit source confidence, and stream health.
class DiagnosticsScreen extends StatelessWidget {
  const DiagnosticsScreen({super.key});

  String _fmtMs(int? value) => value == null ? 'N/A' : '$value ms';

  @override
  Widget build(BuildContext context) {
    return Consumer4<RiskManager, CarlaDemoService, CarlaCameraStreamService, GpsService>(
      builder: (context, rm, carla, camStream, gps, _) {
        final sched = rm.inferenceScheduler;
        final tempo = rm.latestTempoRisk;
        final sensor = rm.latestSensorSnapshot;
        final coord = rm.perceptionCoordinator;
        final speedEst = rm.speedLimitService.currentEstimate;

        final frameAgeMs = rm.lastVisualFrameAge?.inMilliseconds;
        final incomingFps = camStream.currentFps;
        final trafficFps = sched.trafficFps;
        final roadFps = sched.roadFps;

        return SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
            // Overlay & Research Mode Controls
            _card(
              title: 'Research Evaluation Mode',
              icon: Icons.science_outlined,
              accent: Colors.purpleAccent,
              children: [
                SegmentedButton<EvaluationMode>(
                  segments: const [
                    ButtonSegment(
                      value: EvaluationMode.contextDriveBaseline,
                      label: Text('Baseline A'),
                    ),
                    ButtonSegment(
                      value: EvaluationMode.paperBaselines,
                      label: Text('Baseline B'),
                    ),
                    ButtonSegment(
                      value: EvaluationMode.contextDrive2,
                      label: Text('ContextDrive 2.0'),
                    ),
                  ],
                  selected: {rm.evaluationMode},
                  onSelectionChanged: (selected) {
                    if (selected.isNotEmpty) {
                      rm.evaluationMode = selected.first;
                    }
                  },
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    const Text(
                      'Camera Overlay:',
                      style: TextStyle(color: Colors.white60, fontSize: 12),
                    ),
                    ChoiceChip(
                      label: const Text('Driver', style: TextStyle(fontSize: 11.5)),
                      selected: rm.overlayMode == OverlayMode.driver,
                      onSelected: (_) => rm.overlayMode = OverlayMode.driver,
                    ),
                    ChoiceChip(
                      label: const Text('Diagnostics', style: TextStyle(fontSize: 11.5)),
                      selected: rm.overlayMode == OverlayMode.diagnostics,
                      onSelected: (_) => rm.overlayMode = OverlayMode.diagnostics,
                    ),
                  ],
                ),
              ],
            ),

            const SizedBox(height: 12),

            // Perception Runtime & Rolling P50/P95 Metrics
            _card(
              title: 'Dual-Model Inference Scheduler',
              icon: Icons.speed,
              accent: Colors.cyanAccent,
              children: [
                _kv('Session / Schedule Profile',
                    '${rm.currentSessionSource.toUpperCase()} (${sched.profile.name})'),
                _kv('Incoming Stream FPS',
                    camStream.framesReceived == 0 ? 'N/A' : '${incomingFps.toStringAsFixed(1)} FPS'),
                _kv('Traffic Model (YOLO26n)',
                    '${trafficFps > 0 ? trafficFps.toStringAsFixed(1) : "0.0"} FPS • '
                    'p50 ${_fmtMs(sched.trafficP50Ms)} / p95 ${_fmtMs(sched.trafficP95Ms)} (${sched.trafficDelegate})'),
                _kv('Road Model (RoadGuard INT8)',
                    '${roadFps > 0 ? roadFps.toStringAsFixed(1) : "0.0"} FPS • '
                    'p50 ${_fmtMs(sched.roadP50Ms)} / p95 ${_fmtMs(sched.roadP95Ms)} (${sched.roadDelegate})'),
                _kv('Risk Engine Latency',
                    'p50 ${_fmtMs(sched.riskEvalP50Ms)} / p95 ${_fmtMs(sched.riskEvalP95Ms)}'),
                _kv('Frame Age (Capture → Eval)', _fmtMs(frameAgeMs)),
                _kv('Road Stride / Skip State',
                    'Every ${sched.currentRoadStride} frames • Skipped=${sched.skippedRoadCount} (${sched.lastSkipReason})'),
                _kv('Async Ordering Rejects',
                    'OutOfOrder=${coord.outOfOrderRejectedCount}, Stale=${coord.staleRejectedCount}, OldSrc=${coord.oldSourceRejectedCount}'),
              ],
            ),

            const SizedBox(height: 12),

            // Perception Freshness, TempoRisk Memory & Speed Limit Source
            _card(
              title: 'TempoRisk Memory & Tracking State',
              icon: Icons.verified_outlined,
              accent: Colors.greenAccent,
              children: [
                _kv('Traffic Perception', rm.trafficAvailability.name.toUpperCase()),
                _kv('Road Perception', rm.roadAvailability.name.toUpperCase()),
                _kv('Speed Limit & Source',
                    '${rm.contextVector.currentSpeedLimit?.toString() ?? "N/A"} km/h '
                    '(${rm.contextVector.speedLimitSource ?? speedEst?.source ?? "N/A"}, '
                    'conf=${((rm.contextVector.speedLimitConfidence ?? 0.0) * 100).round()}%)'),
                _kv('Active Traffic/VRU Tracks', '${tempo.sceneState.objectCount} (Corridor=${tempo.sceneState.corridorObjectCount})'),
                _kv('Active Road Hazard Tracks', '${rm.currentRoadTracks.length}'),
                _kv('Temporal Memory',
                    '${(tempo.sceneState.estimatedMemoryBytes / 1024).toStringAsFixed(2)} KB (${tempo.sceneState.estimatedMemoryBytes} B)'),
                _kv('Hysteresis Hypothesis',
                    'Active=${tempo.sceneState.warningActive} (hyp=${tempo.sceneState.warningHypothesis}, age=${tempo.sceneState.warningAge})'),
              ],
            ),

            const SizedBox(height: 12),

            // Sensor & Stream Health
            _card(
              title: 'Sensors, GPS & CARLA Links',
              icon: Icons.podcasts,
              accent: Colors.orangeAccent,
              children: [
                _kv('Accelerometer Rate', '${sensor.accelSampleRateHz.toStringAsFixed(1)} Hz (fresh=${sensor.isAccelFresh})'),
                _kv('Gyroscope Rate', '${sensor.gyroSampleRateHz.toStringAsFixed(1)} Hz (fresh=${sensor.isGyroFresh})'),
                _kv('IMU Calibration',
                    '${sensor.calibrationState.name} (${(sensor.calibrationConfidence * 100).round()}%)'),
                _kv('GPS Accuracy / Δv_t',
                    '${gps.lastAccuracyMeters?.toStringAsFixed(1) ?? "N/A"} m • '
                    'Δv=${gps.lastSpeedVariationKmh.toStringAsFixed(1)} km/h'),
                _kv('CARLA Telemetry (:8080)',
                    '${carla.statusMessage} (${carla.isRunning ? "Listening" : "Stopped"})'),
                _kv('CARLA Video (:8088)',
                    'Rx=${camStream.framesReceived}, Drop=${camStream.framesDropped}, '
                    'Malformed=${camStream.framesMalformed}, Superseded=${camStream.framesSuperseded}'),
              ],
            ),
          ],
          ),
        );
      },
    );
  }

  Widget _card({
    required String title,
    required IconData icon,
    required Color accent,
    required List<Widget> children,
  }) {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: const Color(0xFF141820),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: Colors.white12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, color: accent, size: 18),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  title,
                  style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 14),
                ),
              ),
            ],
          ),
          const Divider(color: Colors.white12, height: 18),
          ...children,
        ],
      ),
    );
  }

  Widget _kv(String k, String v) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            flex: 4,
            child: Text(k, style: const TextStyle(color: Colors.white60, fontSize: 12)),
          ),
          const SizedBox(width: 8),
          Expanded(
            flex: 5,
            child: Text(
              v,
              textAlign: TextAlign.right,
              style: const TextStyle(color: Colors.white, fontSize: 12, fontWeight: FontWeight.w500),
            ),
          ),
        ],
      ),
    );
  }
}
