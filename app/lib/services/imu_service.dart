import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:sensors_plus/sensors_plus.dart';

import '../models/context_vector.dart';

enum MountCalibrationState {
  uncalibrated,
  calibrating,
  gravityCalibrated,
  fullyCalibrated,
  unreliable,
}

enum TurningContext {
  straight,
  turning,
  sharpManeuver,
  unknown,
}

class SensorAnalyticsSnapshot {
  final double accelX;
  final double accelY;
  final double accelZ;
  final double rawAccelMagnitude;
  final double dynamicAccelerationMps2;
  final double? longitudinalAccelerationMps2;
  final double? verticalBumpAccelerationMps2;
  final double gyroX;
  final double gyroY;
  final double gyroZ;
  final double gyroMagnitudeRadSec;
  final bool bumpDetected;
  final double bumpIntensity;
  final bool suddenAccelerationDetected;
  final bool suddenBrakingDetected;
  final TurningContext turningContext;
  final MountCalibrationState calibrationState;
  final double calibrationConfidence;
  final double accelSampleRateHz;
  final double gyroSampleRateHz;
  final bool isAccelFresh;
  final bool isGyroFresh;
  final int rejectedOutliers;
  final DateTime? lastAccelAt;
  final DateTime? lastGyroAt;

  const SensorAnalyticsSnapshot({
    this.accelX = 0.0,
    this.accelY = 9.81,
    this.accelZ = 0.0,
    this.rawAccelMagnitude = 9.81,
    this.dynamicAccelerationMps2 = 0.0,
    this.longitudinalAccelerationMps2,
    this.verticalBumpAccelerationMps2,
    this.gyroX = 0.0,
    this.gyroY = 0.0,
    this.gyroZ = 0.0,
    this.gyroMagnitudeRadSec = 0.0,
    this.bumpDetected = false,
    this.bumpIntensity = 0.0,
    this.suddenAccelerationDetected = false,
    this.suddenBrakingDetected = false,
    this.turningContext = TurningContext.unknown,
    this.calibrationState = MountCalibrationState.uncalibrated,
    this.calibrationConfidence = 0.0,
    this.accelSampleRateHz = 0.0,
    this.gyroSampleRateHz = 0.0,
    this.isAccelFresh = false,
    this.isGyroFresh = false,
    this.rejectedOutliers = 0,
    this.lastAccelAt,
    this.lastGyroAt,
  });

  /// Overall sensor quality factor in [0.0, 1.0].
  double get sensorQualityFactor {
    if (!isAccelFresh) return 0.0;
    var score = 0.5;
    if (isGyroFresh) score += 0.2;
    score += 0.3 * calibrationConfidence.clamp(0.0, 1.0);
    return score.clamp(0.0, 1.0);
  }
}

/// Real smartphone accelerometer & gyroscope analytics with gravity removal,
/// mount-orientation calibration, bump/impact detection, turning classification,
/// and sensor validity checks.
class ImuService extends ChangeNotifier {
  static const double standardGravity = 9.80665;
  static const double maxPlausibleAccelMps2 = 60.0;
  static const double maxPlausibleGyroRadSec = 20.0;
  static const double bumpThresholdMps2 = 4.2;
  static const double turnGyroThresholdRadSec = 0.45;
  static const double sharpTurnGyroThresholdRadSec = 1.25;
  static const Duration staleTimeout = Duration(milliseconds: 1500);

  StreamSubscription<AccelerometerEvent>? _accelSub;
  StreamSubscription<GyroscopeEvent>? _gyroSub;

  // Low-pass estimated gravity vector (adapted every sample)
  double _gravX = 0.0;
  double _gravY = standardGravity;
  double _gravZ = 0.0;
  bool _gravityInitialized = false;

  // Calibrated mount unit axes (vehicle vertical & forward in phone frame)
  double _mountUpX = 0.0;
  double _mountUpY = 1.0;
  double _mountUpZ = 0.0;
  double _mountFwdX = 0.0;
  double _mountFwdY = 0.0;
  double _mountFwdZ = -1.0;

  MountCalibrationState _calibrationState = MountCalibrationState.uncalibrated;
  double _calibrationConfidence = 0.0;
  final List<({double x, double y, double z})> _calibrationBuffer = [];
  DateTime? _calibrationStartedAt;

  // Latest processed state
  double _ax = 0.0, _ay = standardGravity, _az = 0.0;
  double _gx = 0.0, _gy = 0.0, _gz = 0.0;
  double _dynamicAccel = 0.0;
  double _smoothedDynamicAccel = 0.0;
  double _smoothedGyro = 0.0;
  double? _longitudinalAccel;
  double? _verticalBumpAccel;
  bool _bumpDetected = false;
  DateTime? _bumpHoldUntil;
  DateTime? _lastAccelAt;
  DateTime? _lastGyroAt;
  int _rejectedOutliers = 0;

  // Motion event persistence tracking
  DateTime? _highDynamicSince;

  // Sampling rate estimation
  final List<DateTime> _accelTimestamps = [];
  final List<DateTime> _gyroTimestamps = [];
  bool _isStarted = false;

  bool get isDirectionalClassificationAvailable =>
      _calibrationState == MountCalibrationState.fullyCalibrated &&
      _calibrationConfidence >= 0.7;

  MountCalibrationState get calibrationState => _calibrationState;
  double get calibrationConfidence => _calibrationConfidence;

  void start() {
    if (_isStarted) return;
    _isStarted = true;
    try {
      _accelSub = accelerometerEventStream(
        samplingPeriod: SensorInterval.gameInterval,
      ).listen(
        (event) => processAccelerometerSample(
          event.x,
          event.y,
          event.z,
          DateTime.now(),
        ),
        onError: (_) {},
      );
      _gyroSub = gyroscopeEventStream(
        samplingPeriod: SensorInterval.gameInterval,
      ).listen(
        (event) => processGyroscopeSample(
          event.x,
          event.y,
          event.z,
          DateTime.now(),
        ),
        onError: (_) {},
      );
    } catch (_) {
      // Safe fallback in headless unit test environments without platform sensor channel
    }
  }

  /// Starts a stationary smartphone mount calibration sequence (~1.5s / 15+ samples).
  void startCalibration({DateTime? now}) {
    _calibrationBuffer.clear();
    _calibrationState = MountCalibrationState.calibrating;
    _calibrationConfidence = 0.0;
    _calibrationStartedAt = now ?? DateTime.now();
    notifyListeners();
  }

  void cancelCalibration() {
    if (_calibrationState == MountCalibrationState.calibrating) {
      _calibrationBuffer.clear();
      _calibrationState = MountCalibrationState.uncalibrated;
      _calibrationConfidence = 0.0;
      notifyListeners();
    }
  }

  void resetCalibration() {
    _calibrationBuffer.clear();
    _calibrationState = MountCalibrationState.uncalibrated;
    _calibrationConfidence = 0.0;
    _longitudinalAccel = null;
    notifyListeners();
  }

  /// Assigns explicit mount forward axis after calibration (e.g. learned from straight-line acceleration).
  void calibrateForwardAxis(double fx, double fy, double fz) {
    final norm = math.sqrt(fx * fx + fy * fy + fz * fz);
    if (norm < 0.2) return;
    _mountFwdX = fx / norm;
    _mountFwdY = fy / norm;
    _mountFwdZ = fz / norm;
    if (_calibrationState == MountCalibrationState.gravityCalibrated) {
      _calibrationState = MountCalibrationState.fullyCalibrated;
      _calibrationConfidence = math.min(1.0, _calibrationConfidence + 0.15);
      notifyListeners();
    }
  }

  /// Processes a single 3-axis accelerometer measurement (m/s² including gravity).
  void processAccelerometerSample(
    double x,
    double y,
    double z,
    DateTime timestamp,
  ) {
    if (x.isNaN || y.isNaN || z.isNaN || x.isInfinite || y.isInfinite || z.isInfinite) {
      _rejectedOutliers++;
      return;
    }
    final rawMag = math.sqrt(x * x + y * y + z * z);
    if (rawMag > maxPlausibleAccelMps2) {
      _rejectedOutliers++;
      return;
    }

    final dtSec = _lastAccelAt == null
        ? 0.02
        : (timestamp.difference(_lastAccelAt!).inMilliseconds / 1000.0)
            .clamp(0.005, 0.5);
    _lastAccelAt = timestamp;
    _recordSampleTimestamp(_accelTimestamps, timestamp);

    _ax = x;
    _ay = y;
    _az = z;

    if (!_gravityInitialized) {
      _gravX = x;
      _gravY = y;
      _gravZ = z;
      _gravityInitialized = true;
    } else {
      // Adaptive time-constant complementary gravity low-pass filter (~0.8s tau)
      final alpha = 0.8 / (0.8 + dtSec);
      _gravX = alpha * _gravX + (1.0 - alpha) * x;
      _gravY = alpha * _gravY + (1.0 - alpha) * y;
      _gravZ = alpha * _gravZ + (1.0 - alpha) * z;
    }

    // Dynamic linear acceleration with gravity removed
    final dx = x - _gravX;
    final dy = y - _gravY;
    final dz = z - _gravZ;
    _dynamicAccel = math.sqrt(dx * dx + dy * dy + dz * dz);
    _smoothedDynamicAccel = 0.65 * _smoothedDynamicAccel + 0.35 * _dynamicAccel;

    // Handle active mount calibration sampling
    if (_calibrationState == MountCalibrationState.calibrating) {
      _calibrationBuffer.add((x: x, y: y, z: z));
      final elapsedMs = _calibrationStartedAt == null
          ? 0
          : timestamp.difference(_calibrationStartedAt!).inMilliseconds;
      if (_calibrationBuffer.length >= 15 && elapsedMs >= 1000) {
        _finalizeGravityCalibration();
      }
    }

    // Project onto calibrated mount axes if reliable
    if (_calibrationState == MountCalibrationState.gravityCalibrated ||
        _calibrationState == MountCalibrationState.fullyCalibrated) {
      // Check if phone rotated significantly away from calibrated gravity vector
      final gNorm = math.sqrt(_gravX * _gravX + _gravY * _gravY + _gravZ * _gravZ);
      if (gNorm > 1.0) {
        final dot = (_gravX * _mountUpX + _gravY * _mountUpY + _gravZ * _mountUpZ) / gNorm;
        if (dot < 0.82) {
          // Mount shifted or user picked up the phone!
          _calibrationState = MountCalibrationState.unreliable;
          _calibrationConfidence = 0.25;
        }
      }
      _verticalBumpAccel = dx * _mountUpX + dy * _mountUpY + dz * _mountUpZ;
      _longitudinalAccel = _calibrationState == MountCalibrationState.fullyCalibrated
          ? dx * _mountFwdX + dy * _mountFwdY + dz * _mountFwdZ
          : null;
    } else {
      _verticalBumpAccel = null;
      _longitudinalAccel = null;
    }

    // Impact / bump spike detection (persistence or strong vertical impulse)
    final bumpSignal = _verticalBumpAccel?.abs() ?? _dynamicAccel;
    if (bumpSignal >= bumpThresholdMps2) {
      _highDynamicSince ??= timestamp;
      _bumpDetected = true;
      _bumpHoldUntil = timestamp.add(const Duration(milliseconds: 800));
    } else if (_bumpHoldUntil != null && timestamp.isAfter(_bumpHoldUntil!)) {
      _bumpDetected = false;
      _highDynamicSince = null;
    }

    notifyListeners();
  }

  /// Processes a single 3-axis gyroscope measurement (rad/s).
  void processGyroscopeSample(
    double gx,
    double gy,
    double gz,
    DateTime timestamp,
  ) {
    if (gx.isNaN || gy.isNaN || gz.isNaN || gx.isInfinite || gy.isInfinite || gz.isInfinite) {
      _rejectedOutliers++;
      return;
    }
    final mag = math.sqrt(gx * gx + gy * gy + gz * gz);
    if (mag > maxPlausibleGyroRadSec) {
      _rejectedOutliers++;
      return;
    }

    _lastGyroAt = timestamp;
    _recordSampleTimestamp(_gyroTimestamps, timestamp);
    _gx = gx;
    _gy = gy;
    _gz = gz;
    _smoothedGyro = 0.6 * _smoothedGyro + 0.4 * mag;
    notifyListeners();
  }

  void _finalizeGravityCalibration() {
    if (_calibrationBuffer.isEmpty) return;
    final n = _calibrationBuffer.length;
    var meanX = 0.0, meanY = 0.0, meanZ = 0.0;
    for (final s in _calibrationBuffer) {
      meanX += s.x;
      meanY += s.y;
      meanZ += s.z;
    }
    meanX /= n;
    meanY /= n;
    meanZ /= n;

    var varSum = 0.0;
    for (final s in _calibrationBuffer) {
      final ex = s.x - meanX;
      final ey = s.y - meanY;
      final ez = s.z - meanZ;
      varSum += ex * ex + ey * ey + ez * ez;
    }
    final stdDev = math.sqrt(varSum / n);
    final norm = math.sqrt(meanX * meanX + meanY * meanY + meanZ * meanZ);
    final gravityError = (norm - standardGravity).abs();

    if (gravityError > 1.5 || stdDev > 0.65 || norm < 5.0) {
      _calibrationState = MountCalibrationState.unreliable;
      _calibrationConfidence = 0.2;
      return;
    }

    _mountUpX = meanX / norm;
    _mountUpY = meanY / norm;
    _mountUpZ = meanZ / norm;
    _gravX = meanX;
    _gravY = meanY;
    _gravZ = meanZ;

    // Default forward perpendicular heuristic assuming portrait/landscape dashboard mount
    // (refined automatically if straight-line forward acceleration occurs).
    if (_mountUpZ.abs() < 0.85) {
      final rawFx = 0.0;
      final rawFy = -_mountUpZ;
      final rawFz = _mountUpY;
      final fNorm = math.sqrt(rawFx * rawFx + rawFy * rawFy + rawFz * rawFz);
      if (fNorm > 0.1) {
        _mountFwdX = rawFx / fNorm;
        _mountFwdY = rawFy / fNorm;
        _mountFwdZ = rawFz / fNorm;
      }
    }

    _calibrationConfidence =
        (1.0 - (stdDev / 0.65) * 0.25 - (gravityError / 1.5) * 0.25)
            .clamp(0.55, 0.90);
    _calibrationState = MountCalibrationState.gravityCalibrated;
  }

  /// Attempts automatic forward-axis learning during steady straight driving acceleration.
  void tryAutoCalibrateForwardAxis({
    required double? gpsSpeedKmh,
    required double? speedDeltaMps,
  }) {
    if (_calibrationState != MountCalibrationState.gravityCalibrated) return;
    if (gpsSpeedKmh == null || gpsSpeedKmh < 12.0) return;
    if (_smoothedGyro > 0.18) return; // Only during straight driving
    if (speedDeltaMps == null || speedDeltaMps < 1.0) return; // Clear forward acceleration
    if (_dynamicAccel < 1.2) return;

    final dx = _ax - _gravX;
    final dy = _ay - _gravY;
    final dz = _az - _gravZ;
    // Remove vertical component along calibrated gravity axis
    final vert = dx * _mountUpX + dy * _mountUpY + dz * _mountUpZ;
    final hx = dx - vert * _mountUpX;
    final hy = dy - vert * _mountUpY;
    final hz = dz - vert * _mountUpZ;
    calibrateForwardAxis(hx, hy, hz);
  }

  SensorAnalyticsSnapshot snapshot({
    DateTime? now,
    double? speedKmh,
  }) {
    final t = now ?? DateTime.now();
    final accelFresh =
        _lastAccelAt != null && t.difference(_lastAccelAt!) <= staleTimeout;
    final gyroFresh =
        _lastGyroAt != null && t.difference(_lastGyroAt!) <= staleTimeout;

    final turning = !gyroFresh
        ? TurningContext.unknown
        : _smoothedGyro >= sharpTurnGyroThresholdRadSec
            ? TurningContext.sharpManeuver
            : _smoothedGyro >= turnGyroThresholdRadSec
                ? TurningContext.turning
                : TurningContext.straight;

    final canClassifyDirection = isDirectionalClassificationAvailable &&
        accelFresh &&
        (speedKmh == null || speedKmh >= RiskThresholds.minimumMotionSpeedKmh);
    final suddenBrake = canClassifyDirection &&
        _longitudinalAccel != null &&
        _longitudinalAccel! <= RiskThresholds.hardBrakingMps2;
    final suddenAccel = canClassifyDirection &&
        _longitudinalAccel != null &&
        _longitudinalAccel! >= RiskThresholds.rapidAccelerationMps2;

    return SensorAnalyticsSnapshot(
      accelX: _ax,
      accelY: _ay,
      accelZ: _az,
      rawAccelMagnitude: math.sqrt(_ax * _ax + _ay * _ay + _az * _az),
      dynamicAccelerationMps2: accelFresh ? _smoothedDynamicAccel : 0.0,
      longitudinalAccelerationMps2: canClassifyDirection ? _longitudinalAccel : null,
      verticalBumpAccelerationMps2: accelFresh ? _verticalBumpAccel : null,
      gyroX: _gx,
      gyroY: _gy,
      gyroZ: _gz,
      gyroMagnitudeRadSec: gyroFresh ? _smoothedGyro : 0.0,
      bumpDetected: accelFresh && _bumpDetected,
      bumpIntensity: accelFresh
          ? (_smoothedDynamicAccel / 8.0).clamp(0.0, 1.0)
          : 0.0,
      suddenAccelerationDetected: suddenAccel,
      suddenBrakingDetected: suddenBrake,
      turningContext: turning,
      calibrationState: _calibrationState,
      calibrationConfidence: _calibrationConfidence,
      accelSampleRateHz: _estimateRateHz(_accelTimestamps, t),
      gyroSampleRateHz: _estimateRateHz(_gyroTimestamps, t),
      isAccelFresh: accelFresh,
      isGyroFresh: gyroFresh,
      rejectedOutliers: _rejectedOutliers,
      lastAccelAt: _lastAccelAt,
      lastGyroAt: _lastGyroAt,
    );
  }

  void _recordSampleTimestamp(List<DateTime> list, DateTime now) {
    list.add(now);
    while (list.isNotEmpty && now.difference(list.first).inMilliseconds > 2000) {
      list.removeAt(0);
    }
  }

  double _estimateRateHz(List<DateTime> list, DateTime now) {
    if (list.length < 2) return 0.0;
    final spanMs = list.last.difference(list.first).inMilliseconds;
    if (spanMs <= 20) return 0.0;
    return (list.length - 1) / (spanMs / 1000.0);
  }

  void stop() {
    _accelSub?.cancel();
    _accelSub = null;
    _gyroSub?.cancel();
    _gyroSub = null;
    _isStarted = false;
  }

  @override
  void dispose() {
    stop();
    super.dispose();
  }
}
