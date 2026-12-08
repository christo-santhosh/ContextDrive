import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../managers/risk_manager.dart';
import '../models/context_vector.dart';
import '../services/carla_camera_stream_service.dart';
import '../services/carla_demo_service.dart';
import '../services/gps_service.dart';

/// Real-time Runtime & Benchmarking Diagnostics screen exposing measured FPS,
/// dual-model latencies, active inference delegates, TempoRisk memory budget,
/// IMU sampling rates, evaluation mode toggle, and source health.
class DiagnosticsScreen extends StatelessWidget {
  const DiagnosticsScreen({super.key});

  @override
  Widget build(BuildContext context) {
    return Consumer4<RiskManager, CarlaDemoService, CarlaCameraStreamService, GpsService>(
      builder: (context, rm, carla, camStream, gps, _) {
        final sched = rm.inferenceScheduler;
        final tempo = rm.latestTempoRisk;
        final sensor = rm.latestSensorSnapshot;

        return ListView(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
          children: [
            // Evaluation Mode Selector (Research Baselines vs ContextDrive 2.0)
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
                Text(
                  switch (rm.evaluationMode) {
                    EvaluationMode.contextDriveBaseline =>
                      'Baseline A: Original ContextDrive v5.1 risk engine (traffic + context rules).',
                    EvaluationMode.paperBaselines =>
                      'Baseline B: Exact TempoRisk (Eq. 1–7, no corridor/VRU) + RoadGuard (50:20:30 / 70:30) paper equations.',
                    EvaluationMode.contextDrive2 =>
                      'ContextDrive 2.0: Unified corridor/ego-speed/VRU TempoRisk + quality-aware RoadGuard + cross-domain escalation.',
                  },
                  style: const TextStyle(color: Colors.white70, fontSize: 12),
                ),
              ],
            ),

            const SizedBox(height: 12),

            // Perception Runtime & Inference Metrics
            _card(
              title: 'Dual-Model Inference Scheduler',
              icon: Icons.speed,
              accent: Colors.cyanAccent,
              children: [
                _kv('Session Source', rm.currentSessionSource.toUpperCase()),
                _kv('Traffic Model (YOLO26n)',
                    '${sched.trafficFps.toStringAsFixed(1)} FPS • ${sched.lastTrafficLatencyMs} ms (${sched.trafficDelegate})'),
                _kv('Road Model (RoadGuard INT8)',
                    '${sched.roadFps.toStringAsFixed(1)} FPS • ${sched.lastRoadLatencyMs} ms (${sched.roadDelegate})'),
                _kv('Adaptive Road Frame Stride', 'Every ${sched.currentRoadStride} frames'),
              ],
            ),

            const SizedBox(height: 12),

            // TempoRisk Memory Footprint
            _card(
              title: 'TempoRisk Memory & Tracking State',
              icon: Icons.memory,
              accent: Colors.greenAccent,
              children: [
                _kv('Active Traffic/VRU Tracks', '${tempo.sceneState.objectCount}'),
                _kv('In-Corridor Tracks', '${tempo.sceneState.corridorObjectCount}'),
                _kv('Active Road Hazard Tracks', '${rm.currentRoadTracks.length}'),
                _kv('Temporal Memory Footprint',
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
                _kv('Rejected IMU Outliers', '${sensor.rejectedOutliers}'),
                _kv('GPS Accuracy / Δv_t',
                    '${gps.lastAccuracyMeters?.toStringAsFixed(1) ?? "N/A"} m • '
                    'Δv=${gps.lastSpeedVariationKmh.toStringAsFixed(1)} km/h'),
                _kv('CARLA Telemetry (:8080)', '${carla.statusMessage} (${carla.isRunning ? "Listening" : "Stopped"})'),
                _kv('CARLA Video Stream (:8088)',
                    '${(camStream.status == CarlaStreamStatus.connected && !(camStream.latestFrame?.isStale ?? true)) ? "Fresh frame #${camStream.latestFrame?.sequenceNumber}" : "No active frame"} (${camStream.statusMessage})'),
              ],
            ),
          ],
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
