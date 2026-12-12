import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../managers/risk_manager.dart';
import '../models/context_vector.dart';
import '../services/imu_service.dart';

/// Unified Risk Dashboard showing both Traffic Risk (TempoRisk) and
/// Road Surface Safety Score (RoadGuard), live smartphone IMU analytics,
/// mount calibration controls, environmental context, and recent alert history.
class RiskDashboardScreen extends StatelessWidget {
  const RiskDashboardScreen({super.key});

  @override
  Widget build(BuildContext context) {
    return Consumer<RiskManager>(
      builder: (context, riskManager, _) {
        final assessment = riskManager.currentAssessment;
        final ctx = riskManager.contextVector;
        final tempo = riskManager.latestTempoRisk;
        final road = riskManager.latestRoadAssessment;
        final sensor = riskManager.latestSensorSnapshot;
        final levelColor = _riskColor(assessment.level);

        return ListView(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
          children: [
            // 1. Unified Assessment Hero Card
            Container(
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                color: const Color(0xFF141820),
                borderRadius: BorderRadius.circular(18),
                border: Border.all(color: levelColor.withValues(alpha: 0.65), width: 1.5),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    alignment: WrapAlignment.spaceBetween,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                        decoration: BoxDecoration(
                          color: levelColor.withValues(alpha: 0.18),
                          borderRadius: BorderRadius.circular(20),
                          border: Border.all(color: levelColor),
                        ),
                        child: Text(
                          'UNIFIED RISK: ${assessment.level.name.toUpperCase()}',
                          style: TextStyle(
                            color: levelColor,
                            fontSize: 12,
                            fontWeight: FontWeight.bold,
                            letterSpacing: 0.6,
                          ),
                        ),
                      ),
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                        decoration: BoxDecoration(
                          color: Colors.white10,
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: Text(
                          _modeLabel(riskManager.evaluationMode),
                          style: const TextStyle(color: Colors.white70, fontSize: 11),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  Text(
                    assessment.whatHappened,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 16,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    assessment.whyExplanation,
                    style: const TextStyle(color: Colors.white70, fontSize: 13),
                  ),
                  const SizedBox(height: 8),
                  Container(
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: levelColor.withValues(alpha: 0.10),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Row(
                      children: [
                        Icon(Icons.directions_car, color: levelColor, size: 18),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            assessment.recommendation,
                            style: TextStyle(
                              color: levelColor,
                              fontWeight: FontWeight.w600,
                              fontSize: 13,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),

            const SizedBox(height: 14),

            // 2. Dual-Domain Cards: Traffic Risk (TempoRisk) + Road Safety (RoadGuard)
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: _buildTrafficCard(assessment, tempo, ctx),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: _buildRoadSafetyCard(assessment, road),
                ),
              ],
            ),

            const SizedBox(height: 14),

            // 3. TempoRisk Explainable Temporal Memory Breakdown
            _sectionCard(
              title: 'Temporal Collision Memory (TempoRisk)',
              icon: Icons.timeline,
              accent: Colors.cyanAccent,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Wrap(
                    spacing: 12,
                    runSpacing: 6,
                    children: [
                      _statPill('Tracks', '${tempo.sceneState.objectCount}'),
                      _statPill('In Corridor', '${tempo.sceneState.corridorObjectCount}'),
                      _statPill('Hypothesis', '${tempo.sceneState.warningHypothesis} (${tempo.sceneState.warningAge}f)'),
                      _statPill('Threshold', tempo.sceneState.calibratedThreshold.toStringAsFixed(2)),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Text(
                    'Geometric Mean: ${tempo.maxRisk.toStringAsFixed(2)}  •  '
                    'Additive: ${tempo.maxAdditiveScore.toStringAsFixed(2)}  •  '
                    'EMA: ${tempo.maxEmaScore.toStringAsFixed(2)}  •  '
                    'Frame-Only: ${tempo.maxFrameOnlyScore.toStringAsFixed(2)}',
                    style: const TextStyle(color: Colors.white60, fontSize: 11.5),
                  ),
                  if (tempo.explanation != null) ...[
                    const SizedBox(height: 8),
                    Container(
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: Colors.cyanAccent.withValues(alpha: 0.08),
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(color: Colors.cyanAccent.withValues(alpha: 0.3)),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            tempo.explanation!.summary,
                            style: const TextStyle(color: Colors.white, fontSize: 12.5),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            'Norm closure: ${tempo.explanation!.closureRateNormalizedPerSec.toStringAsFixed(2)}/s  •  '
                            'Det. conf: ${(tempo.explanation!.meanConfidence * 100).toStringAsFixed(0)}%',
                            style: const TextStyle(color: Colors.white60, fontSize: 11),
                          ),
                        ],
                      ),
                    ),
                  ],
                ],
              ),
            ),

            const SizedBox(height: 14),

            // 4. Smartphone IMU & Motion Analytics + Mount Calibration
            _sectionCard(
              title: 'IMU Sensor & Mount Calibration',
              icon: Icons.sensors,
              accent: Colors.amberAccent,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      _calibrationChip(sensor),
                      TextButton.icon(
                        icon: const Icon(Icons.explore, size: 16, color: Colors.amberAccent),
                        label: Text(
                          sensor.calibrationState == MountCalibrationState.calibrating
                              ? 'Calibrating...'
                              : 'Calibrate Mount',
                          style: const TextStyle(color: Colors.amberAccent, fontSize: 12),
                        ),
                        onPressed: sensor.calibrationState == MountCalibrationState.calibrating
                            ? null
                            : () => riskManager.imuService.startCalibration(),
                      ),
                      if (sensor.calibrationState != MountCalibrationState.uncalibrated)
                        IconButton(
                          tooltip: 'Reset IMU calibration',
                          icon: const Icon(Icons.refresh, size: 18, color: Colors.white54),
                          onPressed: () => riskManager.imuService.resetCalibration(),
                        ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Text(
                    'Accel (m/s²): X ${sensor.accelX.toStringAsFixed(2)}, '
                    'Y ${sensor.accelY.toStringAsFixed(2)}, Z ${sensor.accelZ.toStringAsFixed(2)} '
                    '| Dyn ${sensor.dynamicAccelerationMps2.toStringAsFixed(2)} '
                    '(${sensor.accelSampleRateHz.toStringAsFixed(0)} Hz)',
                    style: const TextStyle(color: Colors.white70, fontSize: 12, fontFamily: 'monospace'),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    'Gyro (rad/s): X ${sensor.gyroX.toStringAsFixed(2)}, '
                    'Y ${sensor.gyroY.toStringAsFixed(2)}, Z ${sensor.gyroZ.toStringAsFixed(2)} '
                    '| Turn: ${sensor.turningContext.name} '
                    '(${sensor.gyroSampleRateHz.toStringAsFixed(0)} Hz)',
                    style: const TextStyle(color: Colors.white70, fontSize: 12, fontFamily: 'monospace'),
                  ),
                  const SizedBox(height: 6),
                  Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    children: [
                      _statPill(
                        'Longitudinal',
                        sensor.longitudinalAccelerationMps2 != null
                            ? '${sensor.longitudinalAccelerationMps2!.toStringAsFixed(2)} m/s²'
                            : 'Uncalibrated',
                      ),
                      _statPill(
                        'Impact/Bump',
                        sensor.bumpDetected ? 'YES (${sensor.bumpIntensity.toStringAsFixed(2)})' : 'None',
                      ),
                    ],
                  ),
                ],
              ),
            ),

            const SizedBox(height: 14),

            // 5. Environmental Context & Active Advisories
            _sectionCard(
              title: 'Environment & Telemetry Context',
              icon: Icons.wb_cloudy_outlined,
              accent: Colors.blueAccent,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Wrap(
                    spacing: 10,
                    runSpacing: 6,
                    children: [
                      _statPill(
                        'Speed',
                        ctx.currentSpeed != null
                            ? '${ctx.currentSpeed!.toStringAsFixed(0)} km/h'
                            : 'N/A',
                      ),
                      _statPill(
                        'Limit',
                        ctx.currentSpeedLimit != null ? '${ctx.currentSpeedLimit} km/h' : 'Unknown',
                      ),
                      _statPill('Weather', ctx.weatherCategory.name),
                      _statPill('Daylight', ctx.daylightCondition.name),
                      _statPill(
                        'Visibility',
                        ctx.visibilityMeters != null
                            ? '${(ctx.visibilityMeters! / 1000).toStringAsFixed(1)} km'
                            : ctx.visibilityAssessment.name,
                      ),
                    ],
                  ),
                  if (assessment.advisories.isNotEmpty) ...[
                    const SizedBox(height: 10),
                    ...assessment.advisories.map(
                      (adv) => Padding(
                        padding: const EdgeInsets.only(bottom: 4),
                        child: Text(
                          '• $adv',
                          style: const TextStyle(color: Colors.white70, fontSize: 12),
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),

            if (riskManager.recentAlerts.isNotEmpty) ...[
              const SizedBox(height: 14),
              _sectionCard(
                title: 'Recent Alerts (${riskManager.recentAlerts.length})',
                icon: Icons.notifications_active_outlined,
                accent: Colors.deepOrangeAccent,
                child: Column(
                  children: riskManager.recentAlerts.take(5).map((e) {
                    final c = _riskColor(e.level);
                    return ListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      leading: Icon(Icons.warning_amber_rounded, color: c, size: 18),
                      title: Text(
                        e.reason,
                        style: const TextStyle(color: Colors.white, fontSize: 12.5),
                      ),
                      subtitle: Text(
                        '${e.domain.name} • ${e.timestamp.toIso8601String().substring(11, 19)}',
                        style: const TextStyle(color: Colors.white54, fontSize: 11),
                      ),
                    );
                  }).toList(),
                ),
              ),
            ],
          ],
        );
      },
    );
  }

  Widget _buildTrafficCard(
    RiskAssessment assessment,
    dynamic tempo,
    ContextVector ctx,
  ) {
    final color = _riskColor(assessment.trafficRiskLevel);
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
              Icon(Icons.directions_car_filled, color: color, size: 18),
              const SizedBox(width: 6),
              const Expanded(
                child: Text(
                  'Traffic Risk',
                  style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 13.5),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            '${(assessment.trafficRiskScore * 100).round()} / 100',
            style: TextStyle(color: color, fontSize: 22, fontWeight: FontWeight.bold),
          ),
          Text(
            assessment.trafficRiskLevel.name.toUpperCase(),
            style: TextStyle(color: color, fontSize: 11, fontWeight: FontWeight.w600),
          ),
          const SizedBox(height: 8),
          Text(
            'Vehicles: ${ctx.nearbyVehicles}  VRUs: ${ctx.nearbyVrus}',
            style: const TextStyle(color: Colors.white70, fontSize: 11.5),
          ),
          const SizedBox(height: 4),
          Text(
            assessment.trafficSummary,
            maxLines: 3,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(color: Colors.white54, fontSize: 11),
          ),
        ],
      ),
    );
  }

  Widget _buildRoadSafetyCard(RiskAssessment assessment, dynamic road) {
    final score = assessment.roadSafetyScore;
    final color = _safetyScoreColor(score);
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
              Icon(Icons.add_road, color: color, size: 18),
              const SizedBox(width: 6),
              const Expanded(
                child: Text(
                  'Road Safety',
                  style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 13.5),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            '${score.toStringAsFixed(0)} / 100',
            style: TextStyle(color: color, fontSize: 22, fontWeight: FontWeight.bold),
          ),
          Text(
            assessment.roadSafetyCategory,
            style: TextStyle(color: color, fontSize: 11, fontWeight: FontWeight.w600),
          ),
          const SizedBox(height: 8),
          Text(
            'Baseline: ${assessment.roadBaselineSafetyScore.toStringAsFixed(0)}/100 '
            '• Active: ${road.activeHazards.length}',
            style: const TextStyle(color: Colors.white70, fontSize: 11.5),
          ),
          const SizedBox(height: 4),
          Text(
            road.conditionExplanation?.visualMessage ?? assessment.roadSummary,
            maxLines: 3,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(color: Colors.white54, fontSize: 11),
          ),
        ],
      ),
    );
  }

  Widget _sectionCard({
    required String title,
    required IconData icon,
    required Color accent,
    required Widget child,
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
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 14,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
            ],
          ),
          const Divider(color: Colors.white12, height: 18),
          child,
        ],
      ),
    );
  }

  Widget _statPill(String label, String value) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.06),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: Colors.white12),
      ),
      child: Text(
        '$label: $value',
        style: const TextStyle(color: Colors.white, fontSize: 11.5),
      ),
    );
  }

  Widget _calibrationChip(SensorAnalyticsSnapshot s) {
    final (label, color) = switch (s.calibrationState) {
      MountCalibrationState.fullyCalibrated => ('Calibrated (Full)', Colors.greenAccent),
      MountCalibrationState.gravityCalibrated => ('Gravity Calibrated', Colors.lightGreenAccent),
      MountCalibrationState.calibrating => ('Calibrating...', Colors.amberAccent),
      MountCalibrationState.unreliable => ('Mount Shifted — Recalibrate', Colors.redAccent),
      MountCalibrationState.uncalibrated => ('Uncalibrated', Colors.orangeAccent),
    };
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: color),
      ),
      child: Text(
        '$label ${(s.calibrationConfidence * 100).round()}%',
        style: TextStyle(color: color, fontSize: 11, fontWeight: FontWeight.w600),
      ),
    );
  }

  String _modeLabel(EvaluationMode mode) => switch (mode) {
        EvaluationMode.contextDriveBaseline => 'Baseline A (v5.1)',
        EvaluationMode.paperBaselines => 'Baseline B (Papers)',
        EvaluationMode.contextDrive2 => 'ContextDrive 2.0',
      };

  Color _riskColor(RiskLevel level) => switch (level) {
        RiskLevel.critical => Colors.deepPurpleAccent,
        RiskLevel.high => Colors.redAccent,
        RiskLevel.moderate => Colors.orangeAccent,
        RiskLevel.low => Colors.greenAccent,
      };

  Color _safetyScoreColor(double score) {
    if (score <= 20) return Colors.deepPurpleAccent;
    if (score <= 40) return Colors.redAccent;
    if (score <= 60) return Colors.orangeAccent;
    if (score <= 80) return Colors.amberAccent;
    return Colors.greenAccent;
  }
}
