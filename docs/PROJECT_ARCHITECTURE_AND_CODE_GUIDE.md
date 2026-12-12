# ContextDrive — Project Structure & Code-Level Guide

This document explains the complete architecture, directory layout, and code-level responsibilities of every file in **ContextDrive** (`app/` and `carla/`).

---

## 1. High-Level Program Flow

ContextDrive is a real-time smartphone driver-assistance application (Flutter/Dart + Android native TFLite/LiteRT) that works with both:
1. **Physical Smartphone Mode:** Rear camera (`YOLOView`), phone GPS, phone IMU (accelerometer + gyroscope), OpenWeatherMap, and OpenStreetMap speed limits.
2. **CARLA 0.9.16 Simulation Mode:** Virtual CARLA RGB camera frames streamed over USB/ADB (`TCP :8088` using the `CDVF` binary protocol) and vehicle telemetry streamed over HTTP (`:8080`).

### End-to-End Execution Pipeline

```text
[Camera Frame (Phone or CARLA TCP :8088)]
   ├──► YOLO26-nano (Traffic: car, truck, bus, motorcycle, person, bicycle)
   │       └──► ObjectTracker (IoU matching + EMA box smoothing)
   │               └──► TemporalRiskMemory (10-frame ring buffers, closure rate,
   │                                       area growth, persistence, geometric mean)
   │
   └──► RoadGuard YOLOv8n INT8 (Road surface: pothole, speed breaker, 3 crack types)
           └──► RoadHazardTracker (confirmation frames + post-pass impact matching)
                   └──► RoadGuardRiskEngine (50:20:30 sensor risk, 70:30 baseline,
                                             adaptive quality-aware fusion, 0–100 SafetyScore)

[Telemetry (Phone GPS/IMU/Weather/OSM or CARLA HTTP :8080)]
   └──► RiskManager builds immutable ContextVector
           └──► RiskEngine.assessRisk(ContextVector)
                   ├── Evaluates Traffic (TempoRisk), Road (RoadGuard), Motion, Environment
                   ├── Filters passive cracks out of interruptive alerts
                   ├── Sorts candidates by Severity, then Domain (Traffic > Road > Motion > Env)
                   └── Generates deterministic AlertExplanation (visual + audio)
           └──► RiskManager._applyAssessment(...)
                   ├── 150–500ms confirmation delay
                   ├── 2.5s active-alert dwell (interruptible by escalation / collision jump)
                   ├── >=2 frames / >=900ms clear-grace
                   └── RiskAlertService.announce(...) (Android TTS with 6s/12s cooldown)
```

---

## 2. Directory Structure

```text
ContextDrive/
├── app/
│   ├── lib/
│   │   ├── main.dart                     # App entry point, Provider setup, Android TTS & service wiring
│   │   ├── models/                       # Pure data models (immutable state & DTOs)
│   │   ├── engine/                       # Deterministic risk, temporal memory & explanation logic
│   │   ├── managers/                     # Stateful trackers & central RiskManager coordinator
│   │   ├── services/                     # Hardware, network, CARLA, SQLite, TTS & ML inference
│   │   └── ui/                           # Screens, HUD overlays & diagnostic widgets
│   └── test/                             # Automated unit & widget tests (98 tests)
├── carla/                                # CARLA 0.9.16 Python driving rig, scenarios & stream tests
└── packages/ultralytics_yolo/            # Local Android/Flutter YOLO plugin (background inference)
```

---

## 3. Flutter Application (`app/lib/`)

### Entry Point
- **`app/lib/main.dart`**: Initializes `GpsService`, `WeatherService`, `TimeContextService`, `CarlaDemoService`, `CarlaCameraStreamService`, and `RiskManager`, wraps the app in `MultiProvider`, and launches `HomeScreen`.

---

### `app/lib/models/` — Data Models

| File | What It Does |
|---|---|
| `risk_level.dart` | Defines `enum RiskLevel { low, moderate, high, critical }`. Kept dependency-free to prevent circular imports. |
| `alert_explanation.dart` | Defines `AlertExplanation` (the single source of truth for `title`, `hazardClass`, `direction`, `approachDescription`, `trackedDuration`, `visualMessage`, `audioMessage`, `recommendedAction`, and `isPassive`). |
| `context_vector.dart` | Defines `ContextVector` (the immutable snapshot of speed, speed limit, weather, daylight, visibility, traffic tracks, TempoRisk, RoadGuard, IMU, and `EvaluationMode`) and `RiskAssessment` (the final output consumed by the UI and TTS). |
| `detected_object.dart` | Defines `DetectedObject`, `RoadObjectType` (`roadVehicle`, `vulnerableRoadUser`, `roadHazard`, `ignored`), and `DetectionLabelNormalizer` (maps raw YOLO labels like `car`, `truck`, `person`, `bicycle` consistently). |
| `tracked_object.dart` | Defines `TrackedObject` (track ID, EMA-smoothed bounding box, area history, `ClosingRate`, `isDevelopingApproach`, `bottomDepthProxy`, `horizontalBearing`). |
| `road_hazard.dart` | Defines `RoadHazardClass` (5 RoadGuard classes + severities: Speed Breaker=25, Pothole=20, Cracks=15), `RoadHazardDetection`, and `TrackedRoadHazard`. |
| `hazard_record.dart` | Defines `HazardRecord` for persistent SQLite storage and route-risk calculation (GPS coordinates, accuracy, repeat count, freshness, confidence, source). |
| `risk_event.dart` | Defines `RiskEvent` for trip session history and CSV/JSON export. |
| `app_state.dart` | Defines `AppStateModel` (`starting`, `requestingPermissions`, `initializingModel`, `ready`, `cameraUnavailable`, `error`). |

---

### `app/lib/engine/` — Risk & Explanation Engines

| File | What It Does |
|---|---|
| `temporal_risk_memory.dart` | Implements **TempoRisk** (Le & Incel, 2026): 10-frame `RingBuffer` per tracked entity (`TemporalEntityState`), interaction state (`TemporalInteractionState` with closure rate & area growth), scene state (`TempoSceneState` with density & Phase 4 hysteresis), geometric-mean risk `(C × A × P)^(1/3)`, and ContextDrive 2.0 extensions (forward-corridor filtering, VRU boost, ego-speed calibration). |
| `roadguard_risk_engine.dart` | Implements **RoadGuard** (Mashrafi et al., 2026): exact baseline `R_vis`, `R_sens = 0.50*R_acc + 0.20*R_gyro + 0.30*R_speed`, `R_total = 0.70*R_vis + 0.30*R_sens`, and `0–100 SafetyScore`, plus ContextDrive 2.0 quality-aware adaptive fusion, stationary suppression, and `1.15x` impact corroboration. |
| `risk_engine.dart` | The unified arbitration engine (`RiskEngine.assessRisk`). Collects candidates from TempoRisk, RoadGuard, motion (`hardBraking`, `rapidAcceleration`, `sharpManeuver`), and environment (`speeding`, `poorVisibility`), filters passive cracks out of interruptive alerts in `contextDrive2`, sorts by severity then domain (`traffic > road > motion > environment`), and builds the final `RiskAssessment`. |
| `alert_explanation_generator.dart` | Deterministic template generator (`AlertExplanationGenerator`) that converts the winning candidate's verified state into matching `visualMessage`, `audioMessage`, and `recommendedAction` without `px/s`, `m/s`, TTC, or LLM calls. |

---

### `app/lib/managers/` — Trackers & Central State Manager

| File | What It Does |
|---|---|
| `object_tracker.dart` | Lightweight greedy IoU tracker (`iouThreshold = 0.3`, `maxMissedFrames = 5`, `maxTrackAge = 900ms`) that maintains persistent track IDs, smooths bounding boxes with EMA, and detects developing visual approaches. |
| `road_hazard_tracker.dart` | Tracks RoadGuard detections across frames, requires `confirmationFrames = 2` before confirming a hazard, and matches recently passed hazards to physical IMU bump/impact events. |
| `risk_manager.dart` | Central `ChangeNotifier` coordinating all inputs (`GPS`, `IMU`, `Weather`, `Time`, `SpeedLimit`, `CARLA`, `ObjectTracker`, `RoadHazardTracker`). Runs `_evaluateRisk()`, enforces confirmation delays (`RiskConfirmationPolicy`), `2.5s` active dwell, `>=2 frames / >=900ms` clear-grace, silent in-place explanation refreshes, and SQLite hazard persistence. |

---

### `app/lib/services/` — Hardware, Network, Storage & Inference

| File | What It Does |
|---|---|
| `carla_camera_stream_service.dart` | TCP server on port `8088` that parses binary `CDVF` packets (`14B header + JSON metadata + JPEG`), maintains a latest-frame-only reference (`_latestFrame`), tracks FPS, and marks the stream stale after `>1000ms` inactivity. |
| `carla_demo_service.dart` | HTTP server on port `8080` receiving CARLA telemetry JSON (`CarlaTelemetry`: speed, accel, gyro, GPS, weather, collision impulse) with a `1000ms` stale watchdog. |
| `road_hazard_detector_service.dart` | Loads `roadguard_yolov8n_int8.tflite`, crops the lower `70%` forward road ROI in a background Dart `Isolate.run`, runs inference, and un-maps normalized boxes back to full-frame coordinates. Also defines `AdaptiveInferenceScheduler` to prioritize traffic inference over road inference. |
| `imu_service.dart` | Reads smartphone accelerometer and gyroscope streams, removes gravity, supports mount orientation calibration, and detects bumps, hard braking, rapid acceleration, and sharp turns. |
| `gps_service.dart` | Filters noisy GPS readings, computes speed and speed variation (`DeltaV`), and rejects position jumps. |
| `weather_service.dart` | Fetches live weather and visibility from OpenWeatherMap in physical driving mode. |
| `time_context_service.dart` | Computes `day`, `dawnDusk`, or `night` from local time and coordinates. |
| `speed_limit_service.dart` | Queries OpenStreetMap (Overpass) for road speed limits in physical driving mode. |
| `hazard_store.dart` | Offline-first SQLite database storing confirmed road hazards, deduplicating nearby repeat observations, and logging road coverage. |
| `cloud_sync_service.dart` | Optional Supabase synchronization queue for uploading pending local hazard records when configured. |
| `route_recommendation_service.dart` | Evaluates alternative routes using RoadGuard's `HazardDensity` plus severity-weighted, freshness-aware, and coverage-aware risk. |
| `risk_alert_service.dart` | Sends spoken alerts to Android TTS over `MethodChannel('contextdrive/voice_alerts')`, enforcing `6s` (`Critical`) and `12s` (`High`/`Moderate`) cooldowns with escalation-only bypass, and blocking TTS on passive cracks. |

---

### `app/lib/ui/` — User Interface

| File | What It Does |
|---|---|
| `home_screen.dart` | Main 5-tab container and **Live Assist** screen: switches between Phone Camera (`YOLOView`) and CARLA Virtual Camera (`Image.memory` + `RoadHazardOverlayPainter`), runs `YOLO('yolo26n')` on CARLA frames, and renders the live alert HUD banner. |
| `risk_dashboard_screen.dart` | **Risk Dashboard** tab: shows overall assessment, Traffic Risk card, Road Safety card (including passive crack records), TempoRisk temporal memory diagnostics, IMU calibration controls, and recent alerts. |
| `road_map_screen.dart` | **Road Map** tab: displays recorded hazards, severity markers, heatmap density, and hazard-aware route comparison. |
| `trip_history_screen.dart` | **Trip History** tab: lists recorded risk events and exports session logs to CSV/JSON. |
| `diagnostics_screen.dart` | **Diagnostics** tab: displays live traffic/road FPS, inference latency, active tracks, sensor rates, calibration state, and session source. |
| `debug_settings_sheet.dart` | Bottom sheet for toggling `EvaluationMode` (`contextDriveBaseline`, `paperBaselines`, `contextDrive2`), CARLA overrides, and debug diagnostics. |
| `widgets/road_hazard_painter.dart` | CustomPainter drawing tracked vehicle boxes, track IDs, road-hazard boxes, and the road ROI boundary. |
| `widgets/diagnostic_panel.dart` | Reusable diagnostic readout widget. |

---

## 4. CARLA Simulation Side (`carla/`)

| File | What It Does |
|---|---|
| `manual_driving_rig.py` | Main Pygame + CARLA 0.9.16 manual driving script. Spawns the ego vehicle, attaches `CameraManager` (Pygame display), `VirtualCameraStreamer` (1-slot latest-frame mailbox encoding `640x480` JPEG `CDVF` packets over TCP `:8088`), `CarlaSensorSuite`, and streams telemetry over HTTP `:8080`. |
| `carla_sensors.py` | Attaches CARLA GNSS, IMU (accelerometer + gyroscope), and collision sensors to the ego vehicle. |
| `carla_telemetry_streamer.py` | Builds versioned JSON telemetry payloads (`build_telemetry_payload`) consumed by `CarlaDemoService`. |
| `motion_math.py` | Projects 3D world acceleration onto the vehicle's forward vector (`signed_longitudinal_acceleration`). |
| `carla_scenarios.py` | Defines repeatable CARLA weather, traffic, and road-hazard test scenarios. |
| `scenario_manager.py` | Manages scenario spawning, lead-vehicle placement, and resets. |
| `demo_controller.py` | Interactive controller for switching CARLA scenarios during demonstrations. |
| `replay_road_video.py` | Streams real-world road-damage video frames over the same `CDVF` `:8088` protocol for testing RoadGuard crack/pothole detection. |
| `stream_test_continuous.py` | Continuous synthetic stream utility for testing connection stability. |

---

## 5. Automated Test Suite (`app/test/` & `carla/`)

- **Flutter (`app/test/`, 98 tests):**
  - `alert_explanation_test.dart`: Verifies `AlertExplanationGenerator` across traffic, road, passive cracks, motion, and environment.
  - `alert_stability_test.dart`: Verifies 2.5s dwell, clear-grace, duplicate candidate removal, and TTS cooldowns.
  - `alert_update_and_pipeline_test.dart`: Verifies same-domain hazard transitions (`Car -> Truck`, `Pothole -> Speed Breaker`, `Hard braking -> Sharp turning`), silent refreshes, and CARLA `roadFresh`.
  - `temporal_risk_memory_test.dart` & `road_hazard_fusion_test.dart`: Verify TempoRisk and RoadGuard math, tracking, and ROI un-mapping.
  - `risk_engine_test.dart`, `unified_risk_engine_test.dart`, `feature_comparison_test.dart`: Verify unified risk rules and baseline vs ContextDrive 2.0 behavior.
  - `risk_manager_mode_test.dart`, `risk_confirmation_policy_test.dart`, `risk_alert_service_test.dart`: Verify CARLA/physical isolation, confirmation delays, and TTS behavior.
  - `carla_camera_stream_test.dart`, `carla_telemetry_test.dart`: Verify `CDVF` binary parsing and telemetry contracts.
  - `gps_service_test.dart`, `imu_service_test.dart`, `object_tracker_test.dart`, `hazard_store_routing_test.dart`: Verify sensor filtering, IoU tracking, SQLite deduplication, and routing.
  - `ui_verification_test.dart`, `widget_test.dart`: Verify `HomeScreen` layout, 5-tab navigation, and debug sheet rendering.
- **Python (`carla/`):**
  - `test_virtual_camera_streamer.py`, `test_telemetry_contract.py`, `test_stream_transport.py`, `test_carla_scenarios.py`.
