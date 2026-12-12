import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:geolocator/geolocator.dart';

import '../engine/risk_engine.dart';
import '../engine/roadguard_risk_engine.dart';
import '../engine/temporal_risk_memory.dart';
import '../models/context_vector.dart';
import '../models/detected_object.dart';
import '../models/hazard_record.dart';
import '../models/risk_event.dart';
import '../models/road_hazard.dart';
import '../models/tracked_object.dart';
import '../services/carla_demo_service.dart';
import '../services/cloud_sync_service.dart';
import '../services/gps_service.dart';
import '../services/hazard_store.dart';
import '../services/imu_service.dart';
import '../services/risk_alert_service.dart';
import '../services/road_hazard_detector_service.dart';
import '../services/speed_limit_service.dart';
import '../services/time_context_service.dart';
import '../services/weather_service.dart';
import 'object_tracker.dart';
import 'overspeed_monitor.dart';
import 'perception_coordinator.dart';
import 'road_hazard_tracker.dart';

/// Visual approach already requires multiple timestamped tracker measurements.
/// Confirmation therefore varies by event instead of stacking a one-second
/// generic debounce on top of frame history and the periodic evaluator.
abstract final class RiskConfirmationPolicy {
  static Duration delayFor(RiskAssessment assessment) {
    switch (assessment.primaryReason) {
      case 'Close closing vehicle during hard braking in adverse conditions':
      case 'Rapid optical approach at close range':
      case 'Vulnerable road user approaching':
        return const Duration(milliseconds: 150);
      case 'Closing vehicle in adverse conditions':
      case 'Tracked vehicle closing in':
      case 'Temporal collision anticipation':
      case 'Speed Breaker detected':
      case 'Pothole detected':
        return const Duration(milliseconds: 250);
      case 'Tracked vehicle is closing in':
        return const Duration(milliseconds: 350);
      default:
        return const Duration(milliseconds: 500);
    }
  }
}

class RiskManager extends ChangeNotifier {
  RiskManager(
    this._gpsService,
    this._weatherService,
    this._timeContextService,
    this._carlaDemoService, {
    ImuService? imuService,
    HazardStore? hazardStore,
    CloudSyncService? cloudSyncService,
    AdaptiveInferenceScheduler? scheduler,
    SpeedLimitService? speedLimitService,
    PerceptionCoordinator? perceptionCoordinator,
    OverspeedMonitor? overspeedMonitor,
  })  : _imuService = imuService ?? ImuService(),
        _hazardStore = hazardStore ?? HazardStore(),
        _scheduler = scheduler ?? AdaptiveInferenceScheduler(),
        _speedLimitService = speedLimitService ?? SpeedLimitService(),
        _perceptionCoordinator = perceptionCoordinator ?? PerceptionCoordinator(),
        _overspeedMonitor = overspeedMonitor ?? OverspeedMonitor() {
    _cloudSyncService = cloudSyncService ?? CloudSyncService(_hazardStore);
    _wasCarlaRunning = _carlaDemoService.isRunning;
    _carlaDemoService.addListener(_onCarlaServiceChanged);
    _imuService.addListener(_onImuUpdated);
  }

  static const Duration roadFreshThreshold = Duration(seconds: 3);

  final GpsService _gpsService;
  final WeatherService _weatherService;
  final TimeContextService _timeContextService;
  final CarlaDemoService _carlaDemoService;
  final ImuService _imuService;
  final HazardStore _hazardStore;
  late final CloudSyncService _cloudSyncService;
  final AdaptiveInferenceScheduler _scheduler;
  final SpeedLimitService _speedLimitService;
  final PerceptionCoordinator _perceptionCoordinator;
  final OverspeedMonitor _overspeedMonitor;
  final RiskAlertService _riskAlertService = RiskAlertService();
  final RiskEngine _riskEngine = RiskEngine();
  final ObjectTracker _tracker = ObjectTracker();
  final TemporalRiskMemory _tempoMemory = TemporalRiskMemory();
  final RoadHazardTracker _roadHazardTracker = RoadHazardTracker();
  final RoadGuardRiskEngine _roadGuardEngine = RoadGuardRiskEngine();

  ImuService get imuService => _imuService;
  HazardStore get hazardStore => _hazardStore;
  CloudSyncService get cloudSyncService => _cloudSyncService;
  AdaptiveInferenceScheduler get inferenceScheduler => _scheduler;
  PerceptionCoordinator get perceptionCoordinator => _perceptionCoordinator;
  SpeedLimitService get speedLimitService => _speedLimitService;
  OverspeedMonitor get overspeedMonitor => _overspeedMonitor;

  OverlayMode _overlayMode = OverlayMode.driver;
  OverlayMode get overlayMode => _overlayMode;
  set overlayMode(OverlayMode mode) {
    if (_overlayMode == mode) return;
    _overlayMode = mode;
    notifyListeners();
  }

  bool _roadModelAvailable = true;
  bool get isRoadModelAvailable => _roadModelAvailable;
  void setRoadModelAvailable(bool available) {
    if (_roadModelAvailable == available) return;
    _roadModelAvailable = available;
    notifyListeners();
  }

  PerceptionAvailability trafficAvailabilityAt([DateTime? now]) {
    final t = now ?? DateTime.now();
    if (_lastVisualObservationAt == null) {
      return PerceptionAvailability.initializing;
    }
    return t.difference(_lastVisualObservationAt!) <= ObjectTracker.maxTrackAge
        ? PerceptionAvailability.fresh
        : PerceptionAvailability.stale;
  }

  PerceptionAvailability roadAvailabilityAt([DateTime? now]) {
    if (!_roadModelAvailable) {
      return PerceptionAvailability.unavailable;
    }
    if (_lastRoadObservationAt == null) {
      return PerceptionAvailability.initializing;
    }
    final t = now ?? DateTime.now();
    return t.difference(_lastRoadObservationAt!) <= roadFreshThreshold
        ? PerceptionAvailability.fresh
        : PerceptionAvailability.stale;
  }

  PerceptionAvailability get trafficAvailability => trafficAvailabilityAt();
  PerceptionAvailability get roadAvailability => roadAvailabilityAt();
  bool get isTrafficFresh => trafficAvailability == PerceptionAvailability.fresh;
  bool get isRoadFresh => roadAvailability == PerceptionAvailability.fresh;

  EvaluationMode _evaluationMode = EvaluationMode.contextDrive2;
  EvaluationMode get evaluationMode => _evaluationMode;
  set evaluationMode(EvaluationMode mode) {
    if (_evaluationMode == mode) return;
    _evaluationMode = mode;
    _tempoMemory.config = mode == EvaluationMode.paperBaselines
        ? TempoRiskConfig.paperBaseline
        : TempoRiskConfig.contextDrive2;
    forceReevaluate();
  }

  RiskAssessment _currentAssessment = const RiskAssessment(
    level: RiskLevel.low,
    dataQualityStatus: AssessmentDataQuality.limited,
    whatHappened: 'Initializing assessment inputs.',
    whyExplanation: 'No current assessment is available yet.',
    recommendation: 'Wait for available sensor data before relying on assistance.',
    primaryReason: 'Initializing',
  );
  RiskAssessment get currentAssessment => _currentAssessment;

  ContextVector _lastContextVector = ContextVector(
    currentSpeed: null,
    currentSpeedLimit: null,
    weatherCategory: WeatherCategory.unknown,
    daylightCondition: DaylightCondition.unknown,
    visibilityMeters: null,
    isWeatherAvailable: false,
    nearbyVehicles: 0,
    closestVehicleDistance: 1,
    isClosingIn: false,
    motion: MotionClassification.unknown,
  );
  ContextVector get contextVector => _lastContextVector;

  TemporalRiskAssessment _latestTempoRisk = TemporalRiskAssessment.empty;
  TemporalRiskAssessment get latestTempoRisk => _latestTempoRisk;

  RoadHazardAssessment _latestRoadAssessment = RoadHazardAssessment.clear;
  RoadHazardAssessment get latestRoadAssessment => _latestRoadAssessment;

  SensorAnalyticsSnapshot _latestSensorSnapshot = const SensorAnalyticsSnapshot();
  SensorAnalyticsSnapshot get latestSensorSnapshot => _latestSensorSnapshot;

  List<RoadHazardDetection> _latestRawRoadDetections = const [];
  List<TrackedRoadHazard> _currentRoadTracks = const [];
  List<TrackedRoadHazard> get currentRoadTracks => List.unmodifiable(_currentRoadTracks);

  final List<RiskEvent> _recentAlerts = [];
  List<RiskEvent> get recentAlerts => List.unmodifiable(_recentAlerts);
  bool _voiceAlertsEnabled = true;
  bool get voiceAlertsEnabled => _voiceAlertsEnabled;

  // Trip session state
  final String _sessionId = 'trip_${DateTime.now().millisecondsSinceEpoch}';
  final DateTime _sessionStartedAt = DateTime.now();
  double _tripDistanceKm = 0.0;
  double _safetyScoreSum = 0.0;
  int _safetyScoreSamples = 0;
  int _collisionWarningsCount = 0;
  int _roadHazardsCount = 0;
  int _impactEventsCount = 0;
  ({double lat, double lon})? _lastDistanceCoord;
  ({double lat, double lon})? _lastCoverageCoord;
  bool _persistenceEnabled = true;

  @visibleForTesting
  set persistenceEnabled(bool enabled) => _persistenceEnabled = enabled;

  String get currentSessionId => _sessionId;
  double get tripDistanceKm => _tripDistanceKm;
  int get roadHazardsLoggedCount => _roadHazardsCount;
  int get impactEventsCount => _impactEventsCount;
  String get currentSessionSource => _carlaDemoService.isCarlaActive
      ? (_carlaDemoService.latestTelemetry?.sessionSource ?? 'carla')
      : 'physical';

  // Debug-only overrides
  double? overrideSpeed;
  bool? overrideIsRaining;
  bool? overrideIsNight;
  bool? overrideIsErratic;
  int? overrideSpeedLimit;
  int _configuredSpeedLimit = 60;
  int get configuredSpeedLimit => overrideSpeedLimit ?? _configuredSpeedLimit;
  set configuredSpeedLimit(int value) {
    _configuredSpeedLimit = value;
    overrideSpeedLimit = value;
    forceReevaluate();
  }

  void forceReevaluate() {
    _evaluateRisk();
    notifyListeners();
  }

  double? _currentSpeed;
  double? _carlaPreviousSpeed;
  double _carlaSpeedVariationKmh = 0.0;
  DateTime? _lastSpeedTimestamp;
  SpeedReading? _latestSpeedReading;
  int _invalidSpeedReadings = 0;
  WeatherCondition? _weather;
  WeatherCondition? get liveWeather => _weather ?? _weatherService.currentWeather;
  int? get liveOsmSpeedLimit => _speedLimitService.currentSpeedLimit;
  Position? _latestPosition;
  Position? get latestPosition => _latestPosition;

  @visibleForTesting
  void setPositionForTesting(Position position) {
    _latestPosition = position;
    notifyListeners();
  }

  @visibleForTesting
  void setWeatherForTesting(WeatherCondition weather) {
    _weather = weather;
    notifyListeners();
  }

  List<TrackedObject> _currentTracks = [];
  DateTime? _lastVisualObservationAt;
  DateTime? _lastRoadObservationAt;
  int? _lastVisualSourceFrame;
  int? _lastVisualSequence;
  double? _lastVisualSimulationTime;
  Duration? _lastVisualFrameAge;
  DateTime? _lastRiskEvaluationAt;
  int _lastRiskEvaluationDurationMs = 0;
  int _endToEndLatencyMs = 0;
  bool _lastBumpTriggeredCorroboration = false;

  Duration? get lastVisualFrameAge => _lastVisualFrameAge;
  int? get lastVisualSourceFrame => _lastVisualSourceFrame;
  int? get lastVisualSequence => _lastVisualSequence;
  double? get lastVisualSimulationTime => _lastVisualSimulationTime;
  DateTime? get lastRiskEvaluationAt => _lastRiskEvaluationAt;
  int get lastRiskEvaluationDurationMs => _lastRiskEvaluationDurationMs;
  int get endToEndLatencyMs => _endToEndLatencyMs;
  List<TrackedObject> get currentTracks => List.unmodifiable(_currentTracks);

  StreamSubscription<Position>? _positionSubscription;
  Timer? _evaluationTimer;
  bool _isStarted = false;
  bool _wasCarlaRunning = false;
  int _sessionToken = 0;

  MotionClassification _motionCandidate = MotionClassification.unknown;
  MotionClassification _stableMotion = MotionClassification.unknown;
  DateTime? _motionCandidateSince;
  RiskLevel? _pendingLevel;
  String? _pendingDomain;
  String? _pendingReason;
  String? _pendingHazardClass;
  DateTime? _pendingSince;
  DateTime? _cooldownUntil;
  DateTime? _activeDwellUntil;
  double _activePeakTrafficScore = 0.0;
  DateTime? _clearGraceSince;
  int _clearGraceFrames = 0;

  RiskLevel? get pendingLevel => _pendingLevel;
  String? get pendingReason => _pendingReason;
  bool get isPendingConfirmation =>
      _pendingLevel != null &&
      _pendingReason != null &&
      (_currentAssessment.level != _pendingLevel ||
          _currentAssessment.primaryReason != _pendingReason);
  Duration? get pendingConfirmationRemaining {
    if (!isPendingConfirmation || _pendingSince == null) return null;
    final candidate = RiskAssessment(
      level: _pendingLevel!,
      dataQualityStatus: AssessmentDataQuality.limited,
      whatHappened: '',
      whyExplanation: '',
      recommendation: '',
      primaryReason: _pendingReason!,
    );
    final remaining =
        RiskConfirmationPolicy.delayFor(candidate) - DateTime.now().difference(_pendingSince!);
    return remaining.isNegative ? Duration.zero : remaining;
  }

  void _onCarlaServiceChanged() {
    if (_wasCarlaRunning == _carlaDemoService.isRunning) return;
    _wasCarlaRunning = _carlaDemoService.isRunning;
    _scheduler.applyProfile(
      _carlaDemoService.isRunning
          ? InferenceScheduleProfile.carlaDemo
          : InferenceScheduleProfile.physical,
    );
    _perceptionCoordinator.resetForSourceChange();
    _overspeedMonitor.reset();
    _sessionToken++;
    _pendingLevel = null;
    _pendingDomain = null;
    _pendingReason = null;
    _pendingHazardClass = null;
    _pendingSince = null;
    _cooldownUntil = null;
    _activeDwellUntil = null;
    _activePeakTrafficScore = 0.0;
    _clearGraceSince = null;
    _clearGraceFrames = 0;
    _carlaPreviousSpeed = null;
    _carlaSpeedVariationKmh = 0.0;
    _resetMotion();
    _tracker.reset();
    _tempoMemory.reset();
    _roadHazardTracker.reset();
    _currentTracks = [];
    _currentRoadTracks = [];
    _latestRawRoadDetections = const [];
    _lastVisualObservationAt = null;
    _lastRoadObservationAt = null;
    _lastVisualSourceFrame = null;
    _lastVisualSequence = null;
    _lastVisualSimulationTime = null;
    _lastVisualFrameAge = null;
    _riskAlertService.clearActiveAlert();
    notifyListeners();
  }

  void _onImuUpdated() {
    final now = DateTime.now();
    _latestSensorSnapshot = _imuService.snapshot(now: now, speedKmh: _currentSpeed);
    if (_latestSensorSnapshot.bumpDetected && !_lastBumpTriggeredCorroboration) {
      _lastBumpTriggeredCorroboration = true;
      _impactEventsCount++;
      final corroborated = _roadHazardTracker.corroborateWithImpact(now);
      if (corroborated != null) {
        _persistRoadHazard(corroborated, now, sensorCorroborated: true);
      }
      _evaluateRisk();
    } else if (!_latestSensorSnapshot.bumpDetected) {
      _lastBumpTriggeredCorroboration = false;
    }
  }

  Future<void> start({required bool locationAvailable}) async {
    if (_isStarted) return;
    _isStarted = true;
    _imuService.start();
    if (locationAvailable) {
      _positionSubscription = _gpsService.getPositionStream().listen(_onPosition);
    }
    _evaluationTimer =
        Timer.periodic(const Duration(milliseconds: 500), (_) => _evaluateRisk());
    _runPersistenceTask(_syncSessionSummary);
  }

  Future<WeatherCondition?> refreshLiveWeather() async {
    Position? pos = _latestPosition;
    if (pos == null) {
      try {
        pos = await Geolocator.getLastKnownPosition();
        pos ??= await Geolocator.getCurrentPosition(
          locationSettings: const LocationSettings(timeLimit: Duration(seconds: 4)),
        );
        _latestPosition = pos;
      } catch (e) {
        debugPrint('Geolocator exception in refreshLiveWeather: $e');
      }
    }
    if (pos != null) {
      final weather = await _weatherService.getWeather(
        pos.latitude,
        pos.longitude,
        forceRefresh: true,
      );
      _weather = weather;
      _timeContextService.updateLocation(pos.latitude, pos.longitude);
      _speedLimitService.updateSpeedLimit(pos.latitude, pos.longitude);
      notifyListeners();
      return weather;
    }
    return null;
  }

  void _onPosition(Position position) {
    if (_carlaDemoService.isRunning) return;
    _latestPosition = position;
    final session = _sessionToken;
    final reading = _gpsService.processPosition(position);
    _latestSpeedReading = reading;
    if (reading.isValid) {
      _currentSpeed = reading.valueKmh;
      _lastSpeedTimestamp = reading.timestamp;
      _invalidSpeedReadings = 0;
      _imuService.tryAutoCalibrateForwardAxis(
        gpsSpeedKmh: reading.valueKmh,
        speedDeltaMps: _gpsService.lastSpeedDeltaMps,
      );
      _updateTripTelemetry(position.latitude, position.longitude, reading.timestamp);
    } else {
      _invalidSpeedReadings++;
    }
    _timeContextService.updateLocation(position.latitude, position.longitude);
    _speedLimitService.updateSpeedLimit(position.latitude, position.longitude);
    _weatherService.getWeather(position.latitude, position.longitude).then((weather) {
      if (session != _sessionToken || _carlaDemoService.isRunning) return;
      _weather = weather;
      notifyListeners();
    });
    notifyListeners();
  }

  void _updateTripTelemetry(double lat, double lon, DateTime now) {
    if (_lastDistanceCoord != null) {
      final distM = HazardStore.haversineMeters(
        _lastDistanceCoord!.lat,
        _lastDistanceCoord!.lon,
        lat,
        lon,
      );
      if (distM > 1.5 && distM < 250.0) {
        _tripDistanceKm += distM / 1000.0;
        _lastDistanceCoord = (lat: lat, lon: lon);
      }
    } else {
      _lastDistanceCoord = (lat: lat, lon: lon);
    }

    if (_persistenceEnabled) {
      final needCoverage = _lastCoverageCoord == null ||
          HazardStore.haversineMeters(
                  _lastCoverageCoord!.lat, _lastCoverageCoord!.lon, lat, lon) >=
              18.0;
      if (needCoverage) {
        _lastCoverageCoord = (lat: lat, lon: lon);
        _runPersistenceTask(() => _hazardStore.recordObservedCoverage(
              latitude: lat,
              longitude: lon,
              source: currentSessionSource,
              observedAt: now,
            ));
      }
    }
  }

  void updateDetections(
    List<DetectedObject> detections, {
    DateTime? observationTime,
    FrameMetadata? frameMeta,
    int? sourceFrame,
    int? sequenceNumber,
    double? simulationTime,
    Duration? frameAge,
    int? trafficInferenceMs,
    String? delegate,
  }) {
    final evalNow = DateTime.now();
    if (frameMeta != null &&
        !_perceptionCoordinator.shouldAcceptTrafficResult(frameMeta, now: evalNow)) {
      return;
    }
    final now = frameMeta?.capturedAt ?? observationTime ?? evalNow;

    // Partition traffic actors vs any road-hazard labels included in a unified model
    final trafficDetections = <DetectedObject>[];
    final inlineRoadDetections = <RoadHazardDetection>[];
    for (final d in detections) {
      if (d.type == RoadObjectType.roadHazard) {
        final cls = RoadHazardClassMetadata.fromLabel(d.label);
        if (cls != null) {
          inlineRoadDetections.add(RoadHazardDetection(
            hazardClass: cls,
            confidence: d.confidence,
            boundingBox: d.boundingBox,
            observedAt: now,
          ));
        }
      } else if (d.type != RoadObjectType.ignored) {
        trafficDetections.add(d);
      }
    }

    _currentTracks = _tracker.updateTracks(trafficDetections, observationTime: now);
    _lastVisualObservationAt = now;
    _lastVisualSourceFrame = sourceFrame;
    _lastVisualSequence = sequenceNumber;
    _lastVisualSimulationTime = simulationTime;
    _lastVisualFrameAge = frameAge;

    if (trafficInferenceMs != null) {
      _scheduler.recordTrafficInference(
        durationMs: trafficInferenceMs,
        delegate: delegate,
        now: now,
      );
    }
    if (inlineRoadDetections.isNotEmpty) {
      updateRoadHazardDetections(inlineRoadDetections, observationTime: now);
      return;
    }

    _evaluateRisk();
    if (frameAge != null) {
      _endToEndLatencyMs = frameAge.inMilliseconds + _lastRiskEvaluationDurationMs;
    }
    notifyListeners();
  }

  /// Updates the road-surface hazard perception pipeline independently from
  /// traffic detection, logging confirmed hazards to SQLite asynchronously.
  void updateRoadHazardDetections(
    List<RoadHazardDetection> detections, {
    DateTime? observationTime,
    FrameMetadata? frameMeta,
    int? inferenceDurationMs,
    String? delegate,
  }) {
    final evalNow = DateTime.now();
    if (frameMeta != null &&
        !_perceptionCoordinator.shouldAcceptRoadResult(frameMeta, now: evalNow)) {
      return;
    }
    final now = frameMeta?.capturedAt ?? observationTime ?? evalNow;
    _latestRawRoadDetections = detections;
    _currentRoadTracks =
        _roadHazardTracker.updateDetections(detections, observationTime: now);
    _lastRoadObservationAt = now;

    if (inferenceDurationMs != null) {
      _scheduler.recordRoadInference(
        durationMs: inferenceDurationMs,
        delegate: delegate,
        now: now,
      );
    }

    // Persist confirmed road hazards asynchronously without blocking inference/UI
    for (final track in _currentRoadTracks) {
      if (track.isConfirmed && !track.alreadyLogged) {
        track.alreadyLogged = true;
        _roadHazardsCount++;
        _persistRoadHazard(track, now);
      }
    }

    _evaluateRisk();
    notifyListeners();
  }

  void _persistRoadHazard(
    TrackedRoadHazard track,
    DateTime now, {
    bool sensorCorroborated = false,
  }) {
    if (!_persistenceEnabled) return;

    double? lat;
    double? lon;
    double accuracyM = 15.0;
    double? bearing;
    double? speed;

    if (_carlaDemoService.isCarlaActive && _carlaDemoService.latestTelemetry != null) {
      final t = _carlaDemoService.latestTelemetry!;
      lat = t.latitude;
      lon = t.longitude;
      accuracyM = t.gpsAccuracyM ?? 5.0;
      bearing = t.headingDeg;
      speed = t.speedKmh;
    } else if (_latestPosition != null) {
      lat = _latestPosition!.latitude;
      lon = _latestPosition!.longitude;
      accuracyM = _latestPosition!.accuracy;
      bearing = _latestPosition!.heading;
      speed = _currentSpeed;
    }

    if (lat == null || lon == null) return;

    _runPersistenceTask(() async {
      await _hazardStore.recordHazardObservation(
        hazardClass: track.hazardClass,
        observationLat: lat!,
        observationLon: lon!,
        locationAccuracyMeters: accuracyM,
        bearingDegrees: bearing,
        confidence: track.meanConfidence,
        observedAt: now,
        speedKmh: speed,
        sensorCorroborated: sensorCorroborated || track.corroboratedByImpact,
        bumpPeakMps2:
            sensorCorroborated ? _latestSensorSnapshot.dynamicAccelerationMps2 : null,
        source: currentSessionSource,
        encountered: track.encountered,
      );
      if (_cloudSyncService.isConfigured) {
        await _cloudSyncService.syncPendingHazards();
      }
    });
  }

  void markVisualInputStale() {
    if (_lastVisualObservationAt == null && _currentTracks.isEmpty) return;
    _lastVisualObservationAt = null;
    _lastVisualSourceFrame = null;
    _lastVisualSequence = null;
    _lastVisualFrameAge = null;
    _lastVisualSimulationTime = null;
    _tracker.reset();
    _tempoMemory.reset();
    _roadHazardTracker.reset();
    _currentTracks = [];
    _currentRoadTracks = [];
    _latestRawRoadDetections = const [];
    _evaluateRisk();
    notifyListeners();
  }

  void resetTracking() {
    _perceptionCoordinator.resetForSourceChange();
    _overspeedMonitor.reset();
    _tracker.reset();
    _tempoMemory.reset();
    _roadHazardTracker.reset();
    _currentTracks = [];
    _currentRoadTracks = [];
    _latestRawRoadDetections = const [];
    _lastVisualObservationAt = null;
    _lastRoadObservationAt = null;
    _lastVisualSourceFrame = null;
    _lastVisualSequence = null;
    _lastVisualSimulationTime = null;
    _lastVisualFrameAge = null;
    _pendingLevel = null;
    _pendingDomain = null;
    _pendingReason = null;
    _pendingHazardClass = null;
    _pendingSince = null;
    _activeDwellUntil = null;
    _activePeakTrafficScore = 0.0;
    _clearGraceSince = null;
    _clearGraceFrames = 0;
    notifyListeners();
  }

  void setVoiceAlertsEnabled(bool enabled) {
    if (_voiceAlertsEnabled == enabled) return;
    _voiceAlertsEnabled = enabled;
    if (enabled && _currentAssessment.hasHazard && !_currentAssessment.isStale) {
      _riskAlertService.announce(_currentAssessment, enabled: true, force: true);
    } else if (!enabled) {
      _riskAlertService.stop();
    }
    notifyListeners();
  }

  void clearRecentAlerts() {
    if (_recentAlerts.isEmpty) return;
    _recentAlerts.clear();
    notifyListeners();
  }

  void _evaluateRisk() {
    final now = DateTime.now();
    _lastRiskEvaluationAt = now;
    _tracker.expireStale(now);
    _currentTracks = _currentTracks
        .where((track) => now.difference(track.lastSeen) <= ObjectTracker.maxTrackAge)
        .toList();

    if (_carlaDemoService.isRunning && !_carlaDemoService.isCarlaActive) {
      _setStaleCarlaAssessment();
      return;
    }
    if (_carlaDemoService.isCarlaActive &&
        (_carlaDemoService.latestTelemetry == null ||
            _carlaDemoService.latestTelemetry!.isStale)) {
      _setStaleCarlaAssessment();
      return;
    }

    final trackState = _trackState();
    final context = _carlaDemoService.isCarlaActive
        ? _carlaContext(now, trackState)
        : _physicalContext(now, trackState);

    _lastContextVector = context;
    final engineTimer = Stopwatch()..start();
    final assessment = _riskEngine.assessRisk(context);
    engineTimer.stop();
    _lastRiskEvaluationDurationMs = engineTimer.elapsedMicroseconds ~/ 1000;
    _scheduler.recordRiskEvaluation(durationMs: _lastRiskEvaluationDurationMs);

    _safetyScoreSum += assessment.roadSafetyScore;
    _safetyScoreSamples++;

    _applyAssessment(assessment, now);
  }

  ({
    int vehicles,
    int vrus,
    double closest,
    bool closing,
    bool developing,
    double? area,
    double? growth,
    bool fresh,
  }) _trackState() {
    var closest = 1.0;
    TrackedObject? closestTrack;
    TrackedObject? developingTrack;
    var vehicles = 0;
    var vrus = 0;

    for (final track in _currentTracks) {
      if (track.type == RoadObjectType.roadVehicle) {
        vehicles++;
      } else if (track.type == RoadObjectType.vulnerableRoadUser) {
        vrus++;
      } else {
        continue;
      }
      final visualProxy = _visualProxy(track.proximity);
      if (visualProxy < closest) {
        closest = visualProxy;
        closestTrack = track;
      }
      if (track.isDevelopingApproach &&
          (developingTrack == null || track.area > developingTrack.area)) {
        developingTrack = track;
      }
    }

    final visualFresh = _lastVisualObservationAt != null &&
        DateTime.now().difference(_lastVisualObservationAt!) <= ObjectTracker.maxTrackAge;
    final trendTrack = developingTrack ?? closestTrack;
    return (
      vehicles: vehicles,
      vrus: vrus,
      closest: closest,
      closing: closestTrack?.closingRate == ClosingRate.closing,
      developing: developingTrack != null,
      area: trendTrack?.area,
      growth: trendTrack?.growthPerSecond,
      fresh: visualFresh,
    );
  }

  ContextVector _physicalContext(
    DateTime now,
    ({
      int vehicles,
      int vrus,
      double closest,
      bool closing,
      bool developing,
      double? area,
      double? growth,
      bool fresh,
    }) tracks,
  ) {
    final staleSpeed =
        _lastSpeedTimestamp == null || now.difference(_lastSpeedTimestamp!).inSeconds > 5;
    final speed =
        overrideSpeed ?? ((_invalidSpeedReadings >= 3 || staleSpeed) ? null : _currentSpeed);
    final time = overrideIsNight == null
        ? _timeContextService.daylightCondition(now)
        : (overrideIsNight! ? DaylightCondition.night : DaylightCondition.day);
    final weather = overrideIsRaining == null
        ? _weather?.category ?? WeatherCategory.unknown
        : (overrideIsRaining! ? WeatherCategory.rain : WeatherCategory.clear);
    final adverse = weather == WeatherCategory.rain ||
        weather == WeatherCategory.heavyRain ||
        weather == WeatherCategory.fog ||
        time == DaylightCondition.night;

    final sensorSnap = _imuService.snapshot(now: now, speedKmh: speed);
    _latestSensorSnapshot = sensorSnap;

    // Directional physical motion only emitted when mount orientation is calibrated
    MotionClassification rawMotion = MotionClassification.unknown;
    if (overrideIsErratic == true) {
      rawMotion = MotionClassification.hardBraking;
    } else if (sensorSnap.longitudinalAccelerationMps2 != null) {
      rawMotion = MotionClassifier.classify(
        speedKmh: speed,
        longitudinalAcceleration: sensorSnap.longitudinalAccelerationMps2,
      );
    }
    final motion = _persistMotion(rawMotion, now);

    // Run TempoRisk & RoadGuard evaluation pipelines
    _latestTempoRisk = _tempoMemory.updateFromTracks(
      _currentTracks,
      now: now,
      egoSpeedKmh: speed,
      adverseWeather: adverse,
    );
    final roadAvail = roadAvailabilityAt(now);
    final roadFresh = roadAvail == PerceptionAvailability.fresh;
    _latestRoadAssessment = _roadGuardEngine.evaluate(
      trackedHazards: _currentRoadTracks,
      rawDetections: _latestRawRoadDetections,
      sensorSnapshot: sensorSnap,
      speedVariationKmh: _gpsService.lastSpeedVariationKmh,
      currentSpeedKmh: speed,
      gpsAccuracyMeters: _gpsService.lastAccuracyMeters,
      gpsFresh: !staleSpeed && speed != null,
      cameraFresh: roadFresh,
      adverseWeather: adverse,
    );

    final bool hasManualOverride = overrideSpeedLimit != null;
    final osmEstimate = _speedLimitService.currentEstimate;
    final int? effectiveSpeedLimit = hasManualOverride
        ? overrideSpeedLimit
        : (osmEstimate?.limitKmh ?? _configuredSpeedLimit);
    final bool isOsmLimit = !hasManualOverride && osmEstimate != null;
    final double speedLimitConf = hasManualOverride
        ? 1.0
        : (osmEstimate?.confidence ?? 0.90);
    final String speedLimitSrc = hasManualOverride
        ? 'manual_override'
        : (osmEstimate?.source ?? 'configured_default');
    final overspeedBand = _overspeedMonitor.update(
      speedKmh: speed,
      speedLimitKmh: effectiveSpeedLimit,
      now: now,
      confidence: speedLimitConf,
      isOsmAdvisorySource: isOsmLimit,
    );

    return ContextVector(
      currentSpeed: speed,
      currentSpeedLimit: effectiveSpeedLimit,
      weatherCategory: weather,
      daylightCondition: time,
      visibilityMeters: _weather?.visibilityMeters,
      isWeatherAvailable: overrideIsRaining != null || (_weather?.isAvailable ?? false),
      nearbyVehicles: tracks.vehicles,
      nearbyVrus: tracks.vrus,
      closestVehicleDistance: tracks.closest,
      isClosingIn: tracks.closing,
      isVisualApproachDeveloping: tracks.developing,
      closestVehicleArea: tracks.area,
      visualGrowthPerSecond: tracks.growth,
      visualDataFresh: tracks.fresh,
      roadDataFresh: roadFresh,
      trafficAvailability: trafficAvailabilityAt(now),
      roadAvailability: roadAvail,
      speedLimitConfidence: speedLimitConf,
      speedLimitSource: speedLimitSrc,
      persistentOverspeedBand: overspeedBand,
      motion: motion,
      longitudinalAcceleration: sensorSnap.longitudinalAccelerationMps2,
      telemetryFresh: true,
      speedQualityReason: speed == null
          ? (_latestSpeedReading?.rejectionReason ??
              (staleSpeed ? 'Stale GNSS timestamp' : 'Speed unavailable'))
          : null,
      weatherQualityReason: _weather?.isAvailable == true
          ? null
          : (_weatherService.lastError ?? 'Weather unavailable'),
      timeQualityReason:
          time == DaylightCondition.unknown ? 'Location-derived day/night context unavailable' : null,
      tempoRisk: _latestTempoRisk,
      roadHazard: _latestRoadAssessment,
      sensorAnalytics: sensorSnap,
      evaluationMode: _evaluationMode,
    );
  }

  ContextVector _carlaContext(
    DateTime now,
    ({
      int vehicles,
      int vrus,
      double closest,
      bool closing,
      bool developing,
      double? area,
      double? growth,
      bool fresh,
    }) tracks,
  ) {
    final telemetry = _carlaDemoService.latestTelemetry!;
    _updateTripTelemetry(telemetry.latitude, telemetry.longitude, now);

    if (_carlaPreviousSpeed != null) {
      _carlaSpeedVariationKmh = (telemetry.speedKmh - _carlaPreviousSpeed!).abs();
    }
    _carlaPreviousSpeed = telemetry.speedKmh;

    final weather = overrideIsRaining == null
        ? (telemetry.isRaining == null
            ? WeatherCategory.unknown
            : telemetry.isRaining!
                ? (telemetry.visibilityCategory?.toLowerCase() == 'heavy_rain'
                    ? WeatherCategory.heavyRain
                    : WeatherCategory.rain)
                : (telemetry.visibilityCategory?.toLowerCase() == 'foggy'
                    ? WeatherCategory.fog
                    : WeatherCategory.clear))
        : (overrideIsRaining! ? WeatherCategory.rain : WeatherCategory.clear);
    final day = overrideIsNight == null
        ? (telemetry.isNight == null
            ? DaylightCondition.unknown
            : telemetry.isNight!
                ? DaylightCondition.night
                : DaylightCondition.day)
        : (overrideIsNight! ? DaylightCondition.night : DaylightCondition.day);
    final adverse = weather == WeatherCategory.rain ||
        weather == WeatherCategory.heavyRain ||
        weather == WeatherCategory.fog ||
        day == DaylightCondition.night;

    final rawMotion = overrideIsErratic == true
        ? MotionClassification.hardBraking
        : MotionClassifier.classify(
            speedKmh: telemetry.speedKmh,
            longitudinalAcceleration: telemetry.longitudinalAcceleration,
          );
    final motion = _persistMotion(rawMotion, now);

    final effectiveSpeed = overrideSpeed ?? telemetry.speedKmh;
    final dynamicAccel = math.max(
      0.0,
      math.sqrt(telemetry.accelX * telemetry.accelX + telemetry.accelY * telemetry.accelY),
    );
    final carlaBump = (telemetry.collisionImpulse ?? 0.0) > 1.0 || dynamicAccel >= 6.0;
    final gyroMag = telemetry.gyroMagnitude;

    final carlaSensorSnap = SensorAnalyticsSnapshot(
      accelX: telemetry.accelX,
      accelY: telemetry.accelY,
      accelZ: telemetry.accelZ,
      rawAccelMagnitude: telemetry.accelMagnitude,
      dynamicAccelerationMps2: dynamicAccel,
      longitudinalAccelerationMps2: telemetry.longitudinalAcceleration,
      gyroX: telemetry.gyroX ?? 0.0,
      gyroY: telemetry.gyroY ?? 0.0,
      gyroZ: telemetry.gyroZ ?? 0.0,
      gyroMagnitudeRadSec: gyroMag,
      bumpDetected: carlaBump,
      bumpIntensity: (dynamicAccel / 8.0).clamp(0.0, 1.0),
      suddenAccelerationDetected: rawMotion == MotionClassification.rapidAcceleration,
      suddenBrakingDetected: rawMotion == MotionClassification.hardBraking,
      turningContext: gyroMag >= ImuService.sharpTurnGyroThresholdRadSec
          ? TurningContext.sharpManeuver
          : gyroMag >= ImuService.turnGyroThresholdRadSec
              ? TurningContext.turning
              : TurningContext.straight,
      calibrationState: MountCalibrationState.fullyCalibrated,
      calibrationConfidence: 1.0,
      accelSampleRateHz: 10.0,
      gyroSampleRateHz: telemetry.gyroX != null ? 10.0 : 0.0,
      isAccelFresh: !telemetry.isStale,
      isGyroFresh: telemetry.gyroX != null && !telemetry.isStale,
      lastAccelAt: telemetry.receivedAt,
      lastGyroAt: telemetry.gyroX != null ? telemetry.receivedAt : null,
    );
    _latestSensorSnapshot = carlaSensorSnap;

    _latestTempoRisk = _tempoMemory.updateFromTracks(
      _currentTracks,
      now: now,
      egoSpeedKmh: effectiveSpeed,
      adverseWeather: adverse,
    );
    final roadAvail = roadAvailabilityAt(now);
    final roadFresh = roadAvail == PerceptionAvailability.fresh;
    _latestRoadAssessment = _roadGuardEngine.evaluate(
      trackedHazards: _currentRoadTracks,
      rawDetections: _latestRawRoadDetections,
      sensorSnapshot: carlaSensorSnap,
      speedVariationKmh: _carlaSpeedVariationKmh,
      currentSpeedKmh: effectiveSpeed,
      gpsAccuracyMeters: telemetry.gpsAccuracyM ?? 5.0,
      gpsFresh: !telemetry.isStale,
      cameraFresh: roadFresh,
      adverseWeather: adverse,
    );

    final int effectiveSpeedLimit =
        overrideSpeedLimit ?? telemetry.speedLimit ?? _configuredSpeedLimit;
    final String speedLimitSrc = overrideSpeedLimit != null
        ? 'manual_override'
        : (telemetry.speedLimit != null ? 'carla_scenario' : 'configured_default');
    final overspeedBand = _overspeedMonitor.update(
      speedKmh: effectiveSpeed,
      speedLimitKmh: effectiveSpeedLimit,
      now: now,
      confidence: 1.0,
      isOsmAdvisorySource: false,
    );

    return ContextVector(
      currentSpeed: effectiveSpeed,
      currentSpeedLimit: effectiveSpeedLimit,
      weatherCategory: weather,
      daylightCondition: day,
      visibilityMeters: _carlaVisibilityMetres(telemetry.visibilityCategory),
      isWeatherAvailable:
          telemetry.isRaining != null ||
          telemetry.visibilityCategory != null ||
          overrideIsRaining != null,
      visibilityAssessment:
          _carlaVisibility(telemetry.visibilityCategory, weather, day),
      nearbyVehicles: tracks.vehicles,
      nearbyVrus: tracks.vrus,
      closestVehicleDistance: tracks.closest,
      isClosingIn: tracks.closing,
      isVisualApproachDeveloping: tracks.developing,
      closestVehicleArea: tracks.area,
      visualGrowthPerSecond: tracks.growth,
      visualDataFresh: tracks.fresh,
      roadDataFresh: roadFresh,
      trafficAvailability: trafficAvailabilityAt(now),
      roadAvailability: roadAvail,
      speedLimitConfidence: 1.0,
      speedLimitSource: speedLimitSrc,
      persistentOverspeedBand: overspeedBand,
      motion: motion,
      longitudinalAcceleration: telemetry.longitudinalAcceleration,
      telemetryFresh: !telemetry.isStale,
      weatherQualityReason: 'CARLA scenario weather unavailable',
      timeQualityReason: 'CARLA scenario day/night unavailable',
      tempoRisk: _latestTempoRisk,
      roadHazard: _latestRoadAssessment,
      sensorAnalytics: carlaSensorSnap,
      evaluationMode: _evaluationMode,
    );
  }

  VisibilityAssessment _carlaVisibility(
    String? category,
    WeatherCategory weather,
    DaylightCondition day,
  ) {
    final normalized = category?.toLowerCase();
    if (normalized == 'poor' || normalized == 'foggy' || normalized == 'heavy_rain') {
      return VisibilityAssessment.poor;
    }
    if (normalized == 'adequate' || normalized == 'clear') {
      return VisibilityAssessment.adequate;
    }
    return ContextVector.calculateVisibility(
      weatherCategory: weather,
      daylightCondition: day,
      visibilityMeters: null,
      isWeatherAvailable: false,
    );
  }

  int? _carlaVisibilityMetres(String? category) =>
      category?.toLowerCase() == 'poor' ? 500 : null;

  MotionClassification _persistMotion(MotionClassification candidate, DateTime now) {
    if (candidate == MotionClassification.unknown ||
        candidate == MotionClassification.normal) {
      _resetMotion();
      return candidate;
    }
    if (_motionCandidate != candidate) {
      _motionCandidate = candidate;
      _motionCandidateSince = now;
      _stableMotion = MotionClassification.unknown;
      return _stableMotion;
    }
    if (_motionCandidateSince != null &&
        now.difference(_motionCandidateSince!).inMilliseconds >= 350) {
      _stableMotion = candidate;
    }
    return _stableMotion;
  }

  void _resetMotion() {
    _motionCandidate = MotionClassification.unknown;
    _stableMotion = MotionClassification.unknown;
    _motionCandidateSince = null;
  }

  @visibleForTesting
  void processAssessmentForTesting(RiskAssessment next, {DateTime? now}) {
    _applyAssessment(next, now ?? DateTime.now());
  }

  void _applyAssessment(RiskAssessment next, DateTime now) {
    if (_evaluationMode != EvaluationMode.contextDrive2) {
      _applyBaselineAssessment(next, now);
      return;
    }

    if (!next.hasHazard) {
      _pendingLevel = null;
      _pendingDomain = null;
      _pendingReason = null;
      _pendingHazardClass = null;
      _pendingSince = null;

      if (_currentAssessment.hasHazard) {
        if (_clearGraceSince == null) {
          _clearGraceSince = now;
          _clearGraceFrames = 1;
        } else {
          _clearGraceFrames++;
        }

        final dwellElapsed =
            _activeDwellUntil == null || !now.isBefore(_activeDwellUntil!);
        final graceElapsed = _clearGraceFrames >= 2 &&
            now.difference(_clearGraceSince!) >= const Duration(milliseconds: 900);

        if (dwellElapsed && graceElapsed) {
          _currentAssessment = next;
          _activeDwellUntil = null;
          _activePeakTrafficScore = 0.0;
          _clearGraceSince = null;
          _clearGraceFrames = 0;
          _riskAlertService.clearActiveAlert(preserveCooldown: true);
        }
      } else {
        _currentAssessment = next;
      }
      notifyListeners();
      return;
    }

    _clearGraceSince = null;
    _clearGraceFrames = 0;

    final escalated = _currentAssessment.hasHazard &&
        _riskSeverity(next.level) > _riskSeverity(_currentAssessment.level);
    final imminentCollisionJump = _currentAssessment.hasHazard &&
        next.primaryDomain == 'traffic' &&
        (next.trafficRiskScore >= _activePeakTrafficScore + 0.18 ||
            (next.trafficRiskScore >= 0.85 && _activePeakTrafficScore < 0.72));

    final hazardIdentityChanged =
        _isDifferentActiveHazard(_currentAssessment, next);

    if (_currentAssessment.hasHazard &&
        _activeDwellUntil != null &&
        now.isBefore(_activeDwellUntil!) &&
        !escalated &&
        !imminentCollisionJump) {
      if (!hazardIdentityChanged) {
        _silentlyRefreshActiveAssessment(next);
      }
      notifyListeners();
      return;
    }

    final nextHazardClass = next.explanation?.hazardClass ?? '';
    final domainMismatch = _pendingDomain != null &&
        next.primaryDomain.isNotEmpty &&
        _pendingDomain != next.primaryDomain;
    final activeHazardSwitchNeedsConfirm = _currentAssessment.hasHazard &&
        hazardIdentityChanged &&
        ((_pendingHazardClass != null &&
                nextHazardClass.isNotEmpty &&
                _pendingHazardClass != nextHazardClass) ||
            (_pendingReason != null && _pendingReason != next.primaryReason));
    if (_pendingLevel != next.level ||
        domainMismatch ||
        activeHazardSwitchNeedsConfirm) {
      _pendingLevel = next.level;
      _pendingDomain = next.primaryDomain;
      _pendingReason = next.primaryReason;
      _pendingHazardClass = nextHazardClass.isNotEmpty ? nextHazardClass : null;
      _pendingSince = now;
      notifyListeners();
      return;
    }
    _pendingDomain ??= next.primaryDomain;
    _pendingReason = next.primaryReason;
    if (nextHazardClass.isNotEmpty) {
      _pendingHazardClass ??= nextHazardClass;
    }

    if (_pendingSince != null &&
        now.difference(_pendingSince!) >= RiskConfirmationPolicy.delayFor(next)) {
      final materialChange = !_currentAssessment.hasHazard ||
          imminentCollisionJump ||
          hazardIdentityChanged;

      if (materialChange) {
        _currentAssessment = next.copyWith(
          raisedAt: now,
          previousLevel: _currentAssessment.level,
        );
        _activeDwellUntil = now.add(const Duration(milliseconds: 2500));
        _activePeakTrafficScore = next.trafficRiskScore;
        _pendingHazardClass = nextHazardClass.isNotEmpty ? nextHazardClass : null;
        _recordAlert(_currentAssessment);
        _riskAlertService.announce(
          _currentAssessment,
          enabled: _voiceAlertsEnabled,
          nowOverride: now,
        );
      } else {
        _silentlyRefreshActiveAssessment(next);
      }
    }
    notifyListeners();
  }

  bool _isDifferentActiveHazard(RiskAssessment current, RiskAssessment next) {
    if (!current.hasHazard || !next.hasHazard) return true;
    if (current.level != next.level) return true;
    if (current.primaryDomain.isNotEmpty &&
        next.primaryDomain.isNotEmpty &&
        current.primaryDomain != next.primaryDomain) {
      return true;
    }
    final curCls = current.explanation?.hazardClass ?? '';
    final nextCls = next.explanation?.hazardClass ?? '';
    if (curCls.isNotEmpty && nextCls.isNotEmpty && curCls != nextCls) {
      return true;
    }
    final curTitle = current.explanation?.title ?? '';
    final nextTitle = next.explanation?.title ?? '';
    if (curTitle.isNotEmpty && nextTitle.isNotEmpty && curTitle != nextTitle) {
      return true;
    }
    return current.primaryReason != next.primaryReason;
  }

  void _silentlyRefreshActiveAssessment(RiskAssessment next) {
    final curExp = _currentAssessment.explanation;
    final nextExp = next.explanation;
    final explanationChanged =
        _currentAssessment.whatHappened != next.whatHappened ||
        _currentAssessment.recommendation != next.recommendation ||
        curExp?.direction != nextExp?.direction ||
        curExp?.approachDescription != nextExp?.approachDescription ||
        curExp?.trackedDuration != nextExp?.trackedDuration;

    if (explanationChanged) {
      _currentAssessment = next.copyWith(
        raisedAt: _currentAssessment.raisedAt,
        previousLevel: _currentAssessment.previousLevel,
      );
    }
    _activePeakTrafficScore =
        math.max(_activePeakTrafficScore, next.trafficRiskScore);
  }

  void _applyBaselineAssessment(RiskAssessment next, DateTime now) {
    if (!next.hasHazard) {
      _pendingLevel = null;
      _pendingReason = null;
      _pendingSince = null;
      if (_cooldownUntil == null || now.isAfter(_cooldownUntil!)) {
        _currentAssessment = next;
        _riskAlertService.clearActiveAlert();
      }
      notifyListeners();
      return;
    }
    if (_pendingLevel != next.level || _pendingReason != next.primaryReason) {
      _pendingLevel = next.level;
      _pendingReason = next.primaryReason;
      _pendingSince = now;
      notifyListeners();
      return;
    }
    if (_pendingSince != null &&
        now.difference(_pendingSince!) >= RiskConfirmationPolicy.delayFor(next)) {
      final changed = _currentAssessment.level != next.level ||
          _currentAssessment.primaryReason != next.primaryReason;
      _currentAssessment = next.copyWith(
        raisedAt: changed ? now : _currentAssessment.raisedAt,
        previousLevel: changed ? _currentAssessment.level : _currentAssessment.previousLevel,
      );
      _cooldownUntil = now.add(const Duration(seconds: 3));
      if (changed) {
        _recordAlert(_currentAssessment);
        _riskAlertService.announce(
          _currentAssessment,
          enabled: _voiceAlertsEnabled,
          nowOverride: now,
        );
      }
    }
    notifyListeners();
  }

  int _riskSeverity(RiskLevel level) => switch (level) {
        RiskLevel.low => 0,
        RiskLevel.moderate => 1,
        RiskLevel.high => 2,
        RiskLevel.critical => 3,
      };

  void _setStaleCarlaAssessment() {
    _lastContextVector = ContextVector(
      currentSpeed: null,
      currentSpeedLimit: null,
      weatherCategory: WeatherCategory.unknown,
      daylightCondition: DaylightCondition.unknown,
      visibilityMeters: null,
      isWeatherAvailable: false,
      nearbyVehicles: 0,
      closestVehicleDistance: 1,
      isClosingIn: false,
      motion: MotionClassification.unknown,
      telemetryFresh: false,
      visualDataFresh: false,
      speedQualityReason: 'CARLA telemetry unavailable',
    );
    _currentAssessment = const RiskAssessment(
      level: RiskLevel.low,
      dataQualityStatus: AssessmentDataQuality.stale,
      whatHappened: 'CARLA telemetry is paused or disconnected.',
      whyExplanation: 'Assistance cannot evaluate new hazards from stale simulation data.',
      recommendation: 'Verify the CARLA simulation and telemetry connection before relying on assistance.',
      primaryReason: 'CARLA telemetry unavailable',
      isStale: true,
      dataQuality: ['CARLA telemetry unavailable'],
      explanation: AlertExplanation(
        level: RiskLevel.low,
        domain: 'system',
        hazardClass: 'Stale Data',
        title: 'Simulation Paused',
        visualMessage: 'CARLA telemetry is paused or disconnected.',
        audioMessage: '',
        recommendedAction: 'Verify the CARLA simulation and telemetry connection before relying on assistance.',
        isPassive: true,
      ),
    );
    _pendingLevel = null;
    _pendingDomain = null;
    _pendingReason = null;
    _pendingSince = null;
    _activeDwellUntil = null;
    _activePeakTrafficScore = 0.0;
    _clearGraceSince = null;
    _clearGraceFrames = 0;
    _riskAlertService.clearActiveAlert();
    notifyListeners();
  }

  double _visualProxy(ProximityCategory proximity) => switch (proximity) {
        ProximityCategory.veryNear => 0.1,
        ProximityCategory.near => 0.3,
        ProximityCategory.medium => 0.6,
        ProximityCategory.far || ProximityCategory.unknown => 1.0,
      };

  void _recordAlert(RiskAssessment assessment) {
    final pos = _carlaDemoService.isCarlaActive && _carlaDemoService.latestTelemetry != null
        ? (
            lat: _carlaDemoService.latestTelemetry!.latitude,
            lon: _carlaDemoService.latestTelemetry!.longitude,
          )
        : _latestPosition != null
            ? (lat: _latestPosition!.latitude, lon: _latestPosition!.longitude)
            : null;

    final domain = assessment.roadRiskLevel != RiskLevel.low &&
            assessment.roadRiskLevel == assessment.level
        ? RiskEventDomain.roadSurface
        : RiskEventDomain.traffic;
    if (domain == RiskEventDomain.traffic) {
      _collisionWarningsCount++;
    }

    final event = RiskEvent(
      level: assessment.level,
      domain: domain,
      reason: assessment.primaryReason,
      recommendation: assessment.recommendation,
      evidence: List.unmodifiable(assessment.evidenceReasons),
      timestamp: assessment.raisedAt ?? DateTime.now(),
      trafficRiskScore: assessment.trafficRiskScore,
      roadSafetyScore: assessment.roadSafetyScore,
      speedKmh: _lastContextVector.currentSpeed,
      latitude: pos?.lat,
      longitude: pos?.lon,
      source: currentSessionSource,
    );

    _recentAlerts.insert(0, event);
    if (_recentAlerts.length > 50) _recentAlerts.removeLast();

    _runPersistenceTask(() => _hazardStore.insertRiskEvent(_sessionId, event));
    _runPersistenceTask(_syncSessionSummary);
  }

  void _runPersistenceTask(Future<void> Function() task) {
    if (!_persistenceEnabled) return;
    unawaited(
      task().catchError((Object e) {
        if (e is StateError) {
          _persistenceEnabled = false;
        }
        debugPrint('[RiskManager] Persistence skipped: $e');
      }),
    );
  }

  Future<void> _syncSessionSummary() async {
    final avgSafety =
        _safetyScoreSamples == 0 ? 100.0 : _safetyScoreSum / _safetyScoreSamples;
    await _hazardStore.upsertTripSession(TripSessionRecord(
      sessionId: _sessionId,
      source: currentSessionSource,
      startedAt: _sessionStartedAt,
      endedAt: DateTime.now(),
      distanceKm: _tripDistanceKm,
      averageSafetyScore: avgSafety,
      collisionWarnings: _collisionWarningsCount,
      roadHazardsDetected: _roadHazardsCount,
      impactEvents: _impactEventsCount,
      weatherSummary: _lastContextVector.weatherCategory.name,
    ));
  }

  @override
  void dispose() {
    _carlaDemoService.removeListener(_onCarlaServiceChanged);
    _imuService.removeListener(_onImuUpdated);
    _imuService.dispose();
    _positionSubscription?.cancel();
    _evaluationTimer?.cancel();
    _riskAlertService.dispose();
    super.dispose();
  }
}
