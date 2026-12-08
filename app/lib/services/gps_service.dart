import 'package:geolocator/geolocator.dart';

class SpeedReading {
  final double valueKmh;
  final bool isValid;
  final DateTime timestamp;
  final String? rejectionReason;
  final double? accuracyMeters;
  final double? bearingDegrees;
  final double? speedVariationKmh;

  SpeedReading({
    required this.valueKmh,
    required this.isValid,
    required this.timestamp,
    this.rejectionReason,
    this.accuracyMeters,
    this.bearingDegrees,
    this.speedVariationKmh,
  });
}

class GpsService {
  final List<double> _speedBuffer = [0.0, 0.0, 0.0];
  Position? _lastAcceptedPosition;
  double? _previousValidSpeedKmh;
  double _lastSpeedVariationKmh = 0.0;
  double? _lastSpeedDeltaMps;

  double get lastSpeedVariationKmh => _lastSpeedVariationKmh;
  double? get lastSpeedDeltaMps => _lastSpeedDeltaMps;
  double? get lastAccuracyMeters => _lastAcceptedPosition?.accuracy;
  double? get lastBearingDegrees => _lastAcceptedPosition?.heading;
  Position? get lastAcceptedPosition => _lastAcceptedPosition;

  Future<bool> requestPermission() async {
    final serviceEnabled = await Geolocator.isLocationServiceEnabled();
    if (!serviceEnabled) {
      return false;
    }

    var permission = await Geolocator.checkPermission();
    if (permission == LocationPermission.denied) {
      permission = await Geolocator.requestPermission();
      if (permission == LocationPermission.denied) {
        return false;
      }
    }

    if (permission == LocationPermission.deniedForever) {
      return false;
    }
    return true;
  }

  Stream<Position> getPositionStream() {
    return Geolocator.getPositionStream(
      locationSettings: const LocationSettings(
        accuracy: LocationAccuracy.high,
        distanceFilter: 0, // continuous 1Hz updates to feed the median filter
      ),
    );
  }

  SpeedReading processPosition(Position position, {DateTime? currentTime}) {
    final now = currentTime ?? DateTime.now();

    if (position.speed.isNaN || position.speed < 0) {
      return SpeedReading(
        valueKmh: 0,
        isValid: false,
        timestamp: now,
        rejectionReason: "Negative speed",
        accuracyMeters: position.accuracy,
      );
    }

    if (position.accuracy.isNaN || position.accuracy > 20.0) {
      return SpeedReading(
        valueKmh: 0,
        isValid: false,
        timestamp: now,
        rejectionReason: "Poor horizontal accuracy",
        accuracyMeters: position.accuracy,
      );
    }
    if (position.speedAccuracy.isNaN || position.speedAccuracy > 2.0) {
      return SpeedReading(
        valueKmh: 0,
        isValid: false,
        timestamp: now,
        rejectionReason: "Poor speed accuracy",
        accuracyMeters: position.accuracy,
      );
    }

    if (now.difference(position.timestamp).inSeconds > 2) {
      return SpeedReading(
        valueKmh: 0,
        isValid: false,
        timestamp: now,
        rejectionReason: "Stale GNSS timestamp",
        accuracyMeters: position.accuracy,
      );
    }

    final rawKmh = position.speed * 3.6;
    double? deltaMps;

    if (_lastAcceptedPosition != null) {
      final timeDiff =
          position.timestamp.difference(_lastAcceptedPosition!.timestamp).inMilliseconds /
              1000.0;
      if (timeDiff > 0.0) {
        final speedDiffMs = (position.speed - _lastAcceptedPosition!.speed).abs();
        final accel = speedDiffMs / timeDiff;
        if (accel > 10.0) {
          return SpeedReading(
            valueKmh: 0,
            isValid: false,
            timestamp: now,
            rejectionReason: "Impossible acceleration",
            accuracyMeters: position.accuracy,
          );
        }
        deltaMps = (position.speed - _lastAcceptedPosition!.speed) / timeDiff;
      }
    }

    _speedBuffer.add(rawKmh);
    if (_speedBuffer.length > 5) {
      _speedBuffer.removeAt(0);
    }

    final sorted = List<double>.from(_speedBuffer)..sort();
    var medianKmh = sorted[sorted.length ~/ 2];

    if (medianKmh < 3.0) {
      medianKmh = 0.0;
    }

    final variationKmh = _previousValidSpeedKmh == null
        ? 0.0
        : (medianKmh - _previousValidSpeedKmh!).abs();
    _previousValidSpeedKmh = medianKmh;
    _lastSpeedVariationKmh = variationKmh;
    _lastSpeedDeltaMps = deltaMps;
    _lastAcceptedPosition = position;

    return SpeedReading(
      valueKmh: medianKmh,
      isValid: true,
      timestamp: now,
      accuracyMeters: position.accuracy,
      bearingDegrees: position.heading,
      speedVariationKmh: variationKmh,
    );
  }
}
