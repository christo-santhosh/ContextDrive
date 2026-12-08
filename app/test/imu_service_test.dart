import 'package:flutter_test/flutter_test.dart';

import 'package:app/services/imu_service.dart';

void main() {
  group('ImuService Gravity Removal, Calibration & Event Detection', () {
    test('Stationary calibration learns gravity vector and suppresses false dynamic motion', () {
      final imu = ImuService();
      final t0 = DateTime(2026, 5, 1, 10, 0, 0);

      imu.startCalibration(now: t0);
      expect(imu.calibrationState, MountCalibrationState.calibrating);

      // Feed 30 stationary samples (~2s at 15 Hz) with upright gravity Y=9.81
      for (int i = 0; i < 30; i++) {
        imu.processAccelerometerSample(
          0.02,
          9.81,
          -0.01,
          t0.add(Duration(milliseconds: i * 80)),
        );
      }
      final snap = imu.snapshot(now: t0.add(const Duration(milliseconds: 2400)));
      expect(snap.calibrationState, MountCalibrationState.gravityCalibrated);
      expect(snap.calibrationConfidence, greaterThan(0.5));
      expect(snap.dynamicAccelerationMps2, lessThan(0.5));
      expect(snap.bumpDetected, isFalse);

      // Directional classification requires forward calibration too; tryAutoCalibrate completes it
      expect(snap.longitudinalAccelerationMps2, isNull);
      imu.processAccelerometerSample(
        0.02,
        9.81,
        2.4,
        t0.add(const Duration(milliseconds: 2480)),
      );
      imu.tryAutoCalibrateForwardAxis(gpsSpeedKmh: 24.0, speedDeltaMps: 2.0);
      expect(imu.calibrationState, MountCalibrationState.fullyCalibrated);
    });

    test('Physical vertical bump shock sets bumpDetected while NaN / extreme outliers are rejected', () {
      final imu = ImuService();
      final t0 = DateTime(2026, 5, 1, 10, 0, 0);

      for (int i = 0; i < 10; i++) {
        imu.processAccelerometerSample(0.0, 9.81, 0.0, t0.add(Duration(milliseconds: i * 40)));
      }
      // Impossible outlier (> 60 m/s2) & NaN should be rejected
      imu.processAccelerometerSample(double.nan, 9.81, 0.0, t0.add(const Duration(milliseconds: 420)));
      imu.processAccelerometerSample(95.0, 9.81, 0.0, t0.add(const Duration(milliseconds: 440)));

      // Genuine speed-breaker vertical bump spike (~8.5 m/s2 above gravity)
      imu.processAccelerometerSample(0.3, 18.3, 0.2, t0.add(const Duration(milliseconds: 480)));
      imu.processAccelerometerSample(0.2, 17.5, 0.1, t0.add(const Duration(milliseconds: 500)));
      final snap = imu.snapshot(now: t0.add(const Duration(milliseconds: 520)));
      expect(snap.rejectedOutliers, 2);
      expect(snap.bumpDetected, isTrue);
      expect(snap.dynamicAccelerationMps2, greaterThan(3.0));
    });

    test('Gyroscope angular velocity distinguishes turning vs sharp maneuver', () {
      final imu = ImuService();
      final t0 = DateTime(2026, 5, 1, 10, 0, 0);

      for (int i = 0; i < 6; i++) {
        imu.processGyroscopeSample(0.0, 0.0, 0.55, t0.add(Duration(milliseconds: i * 50)));
      }
      var snap = imu.snapshot(now: t0.add(const Duration(milliseconds: 300)));
      expect(snap.turningContext, TurningContext.turning);

      for (int i = 6; i < 14; i++) {
        imu.processGyroscopeSample(0.1, 0.2, 1.85, t0.add(Duration(milliseconds: i * 50)));
      }
      snap = imu.snapshot(now: t0.add(const Duration(milliseconds: 700)));
      expect(snap.turningContext, TurningContext.sharpManeuver);
    });

    test('Large mount orientation shift while stationary invalidates calibration to unreliable', () {
      final imu = ImuService();
      final t0 = DateTime(2026, 5, 1, 10, 0, 0);

      imu.calibrateForwardAxis(0.0, 0.0, 1.0);
      imu.startCalibration(now: t0);
      for (int i = 0; i < 28; i++) {
        imu.processAccelerometerSample(0.0, 9.81, 0.0, t0.add(Duration(milliseconds: i * 80)));
      }
      expect(imu.calibrationState, MountCalibrationState.gravityCalibrated);

      // Sustained mount re-tilt (>1.2s at 90 degrees sideways, i.e., gravity moved to X axis)
      for (int i = 0; i < 25; i++) {
        imu.processAccelerometerSample(
          9.81,
          0.0,
          0.0,
          t0.add(Duration(milliseconds: 2500 + i * 80)),
        );
      }
      expect(imu.calibrationState, MountCalibrationState.unreliable);
    });
  });
}
