# ContextDrive 2.0 — Complete Paper Comparison, Architecture, Evaluation & Demo Reference

This unified document combines all seven ContextDrive 2.0 technical, research-parity, evaluation, deployment, and demonstration documents into a single reference so you can review every implemented capability and improvement relative to **TempoRisk** (Le & Incel, 2026) and **RoadGuard** (Mashrafi et al., 2026).

## Table of Contents

1. [Architecture Overview](#1-contextdrive-20-architecture)
2. [Paper Feature Parity Matrix](#2-research-paper-feature-parity-matrix)
3. [Novel Research Contributions Beyond the Papers](#3-novel-research-contributions-in-contextdrive-20)
4. [Research Evaluation & Ablation Protocol](#4-research-evaluation--ablation-protocol)
5. [Model Training, INT8 Quantization & On-Device Deployment](#5-model-training-int8-quantization--on-device-deployment)
6. [Live, Replay & CARLA 0.9.16 Demo Guide](#6-contextdrive-20-live--carla-0916-demo-guide)
7. [Honest Known Limitations & Future Scope](#7-honest-known-limitations--future-scope)

---

# 1. ContextDrive 2.0 Architecture

ContextDrive 2.0 unifies two complementary real-time smartphone driver-assistance paradigms inside one Flutter + Android native LiteRT application with first-class CARLA 0.9.16 integration:

1. **Temporal Collision Anticipation (`TempoRisk` — Le & Incel, 2026)**: Continuous entity-level, interaction-level, and scene-level temporal memory atop YOLO26n detections (`app/lib/engine/temporal_risk_memory.dart`, `app/lib/managers/object_tracker.dart`).
2. **Road-Surface Hazard Detection, Motion Fusion, Persistent Mapping & Routing (`RoadGuard` — Mashrafi et al., 2026)**: 5-class INT8 YOLOv8n road distress detector (`app/assets/models/roadguard_yolov8n_int8.tflite`), live 3-axis accelerometer/gyroscope mount-calibrated analytics (`app/lib/services/imu_service.dart`), 0–100 safety scoring (`app/lib/engine/roadguard_risk_engine.dart`), SQLite/Supabase geospatial persistence (`app/lib/services/hazard_store.dart`, `cloud_sync_service.dart`), interactive OSM/CARLA hazard map (`app/lib/ui/road_map_screen.dart`), and hazard-aware routing (`app/lib/services/route_recommendation_service.dart`).

## System Pipeline Diagram

```mermaid
flowchart TD
  subgraph Inputs["Perception & Telemetry Sources"]
    Cam["Phone Rear Camera (YOLOView + originalImage JPEG)"]
    CarlaCam["CARLA Virtual Camera (:8088 CDVF TCP)"]
    Replay["Real-Road Video Replay (:8088 CDVF TCP)"]
    Imu["Smartphone IMU (sensors_plus 50Hz) / CARLA IMU (:8080)"]
    Gps["Geolocator GPS / CARLA GNSS (:8080)"]
    Env["OpenWeather + TimeContext + OSM Overpass"]
  end

  subgraph Perception["Dual-Model Inference & Scheduling"]
    Sched["AdaptiveInferenceScheduler (trafficBudgetMs = 75)"]
    TrafficYolo["YOLO26n (yolo26n_w8a32.tflite): Vehicles + VRUs"]
    RoadYolo["RoadGuard YOLOv8n INT8 (roadguard_yolov8n_int8.tflite, Bottom 70% ROI)"]
  end

  subgraph Memory["Spatio-Temporal Tracking & Sensor Processing"]
    ObjTrack["ObjectTracker (IoU + trackingGroup + EMA smooth)"]
    TempoMem["TemporalRiskMemory (RingBuffer cap=10, Geom Mean, Hysteresis)"]
    RoadTrack["RoadHazardTracker (2-frame confirm + 2.5s impact corroboration)"]
    ImuProc["ImuService (Gravity LPF + Mount Calibration + Shift Guard)"]
  end

  subgraph Fusion["Unified Risk & Persistence"]
    RgEngine["RoadGuardRiskEngine (50:20:30 Baseline + Quality-Aware 2.0)"]
    RiskEng["RiskEngine (v5.1 Rules + TempoRisk + RoadGuard + Cross-Domain Escalation)"]
    Store["HazardStore (SQLite CRUD, Dedup Merge, Coverage Breadcrumbs, CSV/JSON)"]
    Sync["CloudSyncService (Optional Supabase PostgREST)"]
    Route["RouteRecommendationService (OSRM / CARLA + HRR% + Coverage Penalty)"]
  end

  subgraph UI["5-Tab Flutter UI + Voice Alerts"]
    Live["Tab 0: Live Assist HUD + RoadHazardOverlayPainter + TTS"]
    Dash["Tab 1: Risk Dashboard + IMU Calibration"]
    Map["Tab 2: Interactive Road Map + Route Comparison"]
    Hist["Tab 3: Trip History + Exports"]
    Diag["Tab 4: Live Runtime Diagnostics & EvaluationMode"]
  end

  Cam --> Sched
  CarlaCam --> Sched
  Replay --> Sched
  Sched --> TrafficYolo --> ObjTrack --> TempoMem --> RiskEng
  Sched --> RoadYolo --> RoadTrack --> RgEngine --> RiskEng
  Imu --> ImuProc --> RgEngine
  RoadTrack -->|"2.5s post-pass"| ImuProc
  Gps --> Store
  Env --> RiskEng
  RiskEng --> Live
  RiskEng --> Dash
  Store --> Map
  Route --> Map
  Store --> Hist
  Sync --> Hist
  Sched --> Diag
```

## Source Directory Map

- **Native Android LiteRT INT8 Support (`packages/ultralytics_yolo/android/src/main/kotlin/com/ultralytics/yolo/`)**:
  - `TfliteQuantReader.kt`: Pure-Kotlin FlatBuffer parser extracting tensor `scale`, `zeroPoint`, shapes, and `INT8` vs `FLOAT32` types directly from bundled `.tflite` models.
  - `LiteRtModel.kt`: Quantizes float input tensors (`q = round(x / scale) + zp`), dequantizes INT8 outputs (`(q - zp) * scale`), and resolves signature names (`serving_default_images:0`, `PartitionedCall:0`).
  - `YOLOPlugin.kt`: Exposes `"classIndex"`, `"accelerator"`, `"inferenceMs"`, `"processingTimeMs"`, and `"fps"` to Dart.
- **Core Models & Engines (`app/lib/models/`, `app/lib/engine/`)**:
  - `detected_object.dart`: Unified `RoadObjectType` (`roadVehicle`, `vulnerableRoadUser`, `roadHazard`) + `DetectionLabelNormalizer`.
  - `tracked_object.dart`: Bounded `RingBuffer<T>` (cap 10), `bottomDepthProxy`, `horizontalBearing`, and velocity/confidence histories.
  - `temporal_risk_memory.dart`: `TemporalEntityState`, `TemporalInteractionState`, `TempoSceneState`, `StructuredTrafficExplanation`, and `TemporalRiskMemory`.
  - `road_hazard.dart`: 5 `RoadHazardClass` definitions + severity/index mapping + `RoadHazardDetection` / `TrackedRoadHazard`.
  - `roadguard_risk_engine.dart`: Exact RoadGuard Algorithm 1 equations plus ContextDrive 2.0 quality-aware, speed-aware fusion.
  - `risk_engine.dart`: Unified `RiskEngine` uniting ContextDrive v5.1, TempoRisk, RoadGuard, cross-domain compounding escalation, and Baseline A/B switches.
  - `hazard_record.dart`: `HazardRecord` (distinct observation vs projected coordinates, 14-day exponential freshness decay) and `TripSessionRecord`.
- **Services & Managers (`app/lib/services/`, `app/lib/managers/`)**:
  - `imu_service.dart`, `gps_service.dart`, `weather_service.dart`, `time_context_service.dart`, `speed_limit_service.dart`, `carla_demo_service.dart`, `carla_camera_stream_service.dart`, `risk_alert_service.dart`
  - `road_hazard_detector_service.dart`, `hazard_store.dart`, `cloud_sync_service.dart`, `route_recommendation_service.dart`
  - `object_tracker.dart`, `road_hazard_tracker.dart`, `risk_manager.dart`
- **CARLA & Replay (`carla/`)**:
  - `manual_driving_rig.py`, `carla_sensors.py`, `carla_scenarios.py`, `replay_road_video.py`, `motion_math.py`.

---

# 2. Research Paper Feature Parity Matrix

This matrix audits exact implementation status for every algorithmic and application-level feature from **TempoRisk (Le & Incel, 2026)** and **RoadGuard (Mashrafi et al., 2026)**.

## 2.1 TempoRisk Feature Parity

| Paper Feature | Paper Reference | ContextDrive 2.0 Implementation | Verification |
|---|---|---|---|
| YOLO26n mobile detector | Sec. 3.1 | `yolo26n_w8a32.tflite` via `YOLOView` (Phone) & `YOLO` (`CARLA`/`Replay`) | Integrated in `home_screen.dart` |
| Lightweight IoU multi-object tracking | Sec. 3.2 | `ObjectTracker` (`object_tracker.dart`) with `trackingGroup` + IoU + rapid expansion matching | Tested in `object_tracker_test.dart` |
| Entity-level temporal state $s(e)$ | Sec. 3.3 | `TemporalEntityState` with FIFO `RingBuffer<T>` (cap 10), `visibleFrames`, `missedFrames`, `status` | Tested in `temporal_risk_memory_test.dart` |
| Interaction-level state $r(e)$ | Sec. 3.3 | `TemporalInteractionState` tracking closure rate, area growth, persistence count | Tested in `temporal_risk_memory_test.dart` |
| Scene-level state | Sec. 3.3 | `TempoSceneState`: object density, active hypothesis, age, memory footprint bytes | Tested in `temporal_risk_memory_test.dart` |
| Closure & area-growth signals $(c_t, a_t, p_t)$ | Eq. 1–4 | `TemporalRiskMemory.updateFromTracks` using sigmoid transforms ($\kappa=20.0$) & linear persistence ramp ($\tau_p=5$) | Tested in `temporal_risk_memory_test.dart` |
| Geometric mean risk fusion | Eq. 5 | `TemporalRiskMemory.geometricMeanScore` ($c_t \cdot a_t \cdot p_t)^{1/3}$ + additive/EMA ablation scores | Tested in `temporal_risk_memory_test.dart` |
| Temporal warning hysteresis | Eq. 6–7 | Increments/decrements hypothesis across frames ($\tau_h=3$, $\tau_w=0.60$) | Tested in `temporal_risk_memory_test.dart` |
| Deterministic explainable local alerts | Sec. 3.4 | `StructuredTrafficExplanation` templated exclusively from track metrics & normalized rate | Verified in `temporal_risk_memory_test.dart` |
| Bounded memory budget (~10 KB) | Sec. 4 | Fixed `RingBuffer(10)` + max 30 entities + stale occlusion pruning | Asserted `< 10240 B` in `temporal_risk_memory_test.dart` |

## 2.2 RoadGuard Feature Parity

| Paper Feature | Paper Reference | ContextDrive 2.0 Implementation | Verification |
|---|---|---|---|
| 5-Class YOLOv8n INT8 road detector | Sec. 3.2 | Bundled `roadguard_yolov8n_int8.tflite` (`[1,512,512,3]` INT8) + Kotlin `TfliteQuantReader` / `LiteRtModel` | Executed host CPU TFLite benchmark; Android APK build check |
| Class severity mapping | Alg. 1 Step 3 | Speed Breaker `25`, Pothole `20`, Alligator/Longitudinal/Transverse `15` (`road_hazard.dart`) | Tested in `road_hazard_fusion_test.dart` |
| Exact visual risk $R_{\text{vis}}$ | Eq. 1 | `RoadGuardRiskEngine.computeBaselineVisualRisk` ($\max(S(c_i)\cdot p_i)/S_{\max}$) | Tested in `road_hazard_fusion_test.dart` |
| Accelerometer, gyro, speed fusion ($R_{\text{sens}}$) | Eq. 2–5 | `computeBaselineSensorRisk` ($0.50:0.20:0.30$ normalized by $\tau_a=6, \tau_g=2, \tau_v=15$) | Tested in `road_hazard_fusion_test.dart` |
| Decision-level fusion & 0–100 score | Alg. 1 Step 6 | `computeBaselineFusion` ($0.70 R_{\text{vis}} + 0.30 R_{\text{sens}}$) + 5 SafetyScore bands | Tested in `road_hazard_fusion_test.dart` |
| Real phone IMU stream analytics | Sec. 3.3 | `ImuService` (`sensors_plus` 50Hz accel & gyro) + `GpsService` $\Delta v_t$ | Tested in `imu_service_test.dart` |
| Persistent GPS hazard storage + deduplication | Sec. 3.4 | `HazardStore` SQLite (`hazards`, `observed_segments`, `trip_sessions`, `risk_events`) with spatial-bearing merge | Tested via `sqflite_common_ffi` in `hazard_store_routing_test.dart` |
| Cloud synchronization (Supabase) | Sec. 3.4 | `CloudSyncService` offline-first PostgREST upsert (`--dart-define` / settings config, zero committed keys) | Tested with `MockClient` in `hazard_store_routing_test.dart` |
| Road risk map & heatmap | Sec. 3.5 | `RoadMapScreen` (`FlutterMap` + OSM / offline grid + class markers + `CircleLayer` heatmap + tap sheet) | Rendered & tested in `ui_verification_test.dart` |
| Hazard-aware route recommendation | Sec. 3.6 | `RouteRecommendationService` + `OsrmRouteProvider` calculating `D_r` & `HRR%` | Tested in `hazard_store_routing_test.dart` |

---

# 3. Novel Research Contributions in ContextDrive 2.0

Beyond implementing TempoRisk (Le & Incel, 2026) and RoadGuard (Mashrafi et al., 2026), ContextDrive 2.0 directly resolves key failure modes documented in both papers and introduces six concrete architectural contributions:

## Contribution 1: Multi-Domain Dual-Hazard Architecture (Traffic + Pavement + Environment)
- **Paper Limitation Addressed**: TempoRisk detects vehicles/VRUs while remaining blind to potholes, cracks, and speed breakers; RoadGuard detects pavement distress and phone shocks without tracking dynamic closing traffic.
- **ContextDrive 2.0 Solution**: Runs `AdaptiveInferenceScheduler` allocating primary frame budget to YOLO26n traffic/VRU detection (`trafficBudgetMs = 75`) and dynamically pacing `roadguard_yolov8n_int8.tflite` on a lower `70%` forward-asphalt ROI (`RoadHazardDetectorService`). `RiskEngine` merges TempoRisk, RoadGuard, ContextDrive v5.1 kinematics, weather, daylight, and visibility, escalating to **`Critical`** when active traffic collision risk compounds with an unmitigated road-surface hazard or adverse weather (`unified_risk_engine_test.dart`).

## Contribution 2: Corridor-Aware, Ego-Speed & VRU-Compensated TempoRisk Extensions
- **Paper Limitation Addressed**: TempoRisk Section 5 notes false positives from adjacent-lane traffic at large box areas, static close vehicles when stationary, dense urban congestion, and delayed reaction for small vulnerable road users (VRUs).
- **ContextDrive 2.0 Solution** (`app/lib/engine/temporal_risk_memory.dart`):
  - **Corridor Attenuation**: Weights interaction score via lateral bearing Gaussian falloff plus converging lateral-velocity gate so non-threatening adjacent-lane passes are attenuated cleanly.
  - **Ego-Speed Calibration**: Attenuates visual approach warnings when ego speed $< 5\text{ km/h}$ (`0.25x`–`0.35x`) and scales sensitivity sigmoidally at highway speed.
  - **Scene-Density Adaptation**: Increases triggering threshold incrementally in dense platoons while protecting corridor objects.
  - **VRU & Heavy-Vehicle Compensation**: Amplifies alert responsiveness for pedestrians/bicycles/motorcycles and heavy trucks/buses.

## Contribution 3: Gravity-Separated, Mount-Calibrated IMU Analytics & Shift Detection
- **Paper Limitation Addressed**: RoadGuard uses uncalibrated 3-axis accelerometer RMS magnitude without mount alignment, gravity drift filtering during corners/hills, or outlier/re-mounting guards.
- **ContextDrive 2.0 Solution** (`app/lib/services/imu_service.dart`):
  - Adaptive complementary gravity low-pass filter ($\tau \approx 0.8\text{ s}$) separating gravitational acceleration from dynamic shock.
  - Interactive stationary gravity calibration + automatic straight-line forward-axis inference (`MountCalibrationState`).
  - Orientation-shift watchdog detecting sustained $>38^\circ$ mount re-orientation and downgrading to `unreliable` while refusing uncalibrated longitudinal braking classification.

## Contribution 4: Quality-Aware Sensor-Vision Fusion & Post-Encounter Bump Corroboration
- **Paper Limitation Addressed**: Static 50:20:30 / 70:30 weights allow stationary phone handling shocks or aggressive cornering (`gyro > 1.8 rad/s`) to look identical to pothole impacts, or zero out sensor weight completely when one axis fails.
- **ContextDrive 2.0 Solution** (`app/lib/managers/road_hazard_tracker.dart`, `app/lib/engine/roadguard_risk_engine.dart`):
  - Independent modality quality weighting (`accQuality`, `gyroQuality`, `gpsQuality`, `visQuality`).
  - **2.5s Encounter Corroboration**: When a confirmed visual pothole or speed breaker exits the bottom camera edge (`bottomPosition >= 0.55`), `RoadHazardTracker.corroborateWithImpact` links any vertical bump spike occurring within `2.5s` directly to that hazard record and elevates trust.

## Contribution 5: Coverage-Aware Geospatial Deduplication, Freshness Decay & Safe Routing
- **Paper Limitation Addressed**: RoadGuard's `HazardDensity = N_r / L_r` ranks **unobserved roads with 0 recorded hazards** as safer than surveyed roads with known minor cracks—the "unobserved road trap".
- **ContextDrive 2.0 Solution** (`app/lib/services/hazard_store.dart`, `app/lib/services/route_recommendation_service.dart`):
  - Spatial-and-bearing duplicate merging (`<= 15m`, `<= 45°` heading delta) distinguishing observation GPS position from forward-projected hazard position.
  - Exponential 14-day half-life freshness decay (`floor = 0.15`) + repeat-confirmation reliability score.
  - `observed_segments` coverage breadcrumbs enforcing an explicit uncertainty penalty (`+18.0`) and warning label (`Insufficient coverage — do NOT assume safe`) whenever $<15\%$ of a candidate route has recorded telemetry.

## Contribution 6: Native Android LiteRT Full-Integer INT8 Quantization Support
- **Paper Limitation Addressed**: `ultralytics_yolo`'s bundled `LiteRtModel.kt` only wrote `FLOAT32` tensors and lacked FlatBuffer quantization metadata parsing for `best_full_integer_quant.tflite`.
- **ContextDrive 2.0 Solution** (`TfliteQuantReader.kt` + `LiteRtModel.kt`): Pure-Kotlin FlatBuffer quantization extraction enabling native on-device CPU/XNNPACK inference of `[1, 512, 512, 3]` `INT8` models alongside `yolo26n_w8a32.tflite`.

---

# 4. Research Evaluation & Ablation Protocol

## 4.1 Evaluation Modes & Baselines (`EvaluationMode`)

ContextDrive 2.0 preserves switchable baseline comparisons inside `app/lib/models/context_vector.dart`, `app/lib/engine/risk_engine.dart`, and `app/lib/engine/temporal_risk_memory.dart`:

1. **`EvaluationMode.contextDriveBaseline` (Baseline A — ContextDrive v5.1)**: Original speed/weather/daylight/braking/camera area-growth rules without TempoRisk geometric-mean scoring and without RoadGuard 5-class hazards.
2. **`EvaluationMode.paperBaselines` (Baseline B — Faithful Paper Equations)**:
   - **TempoRisk Baseline**: `TempoRiskConfig.paperBaseline` ($\kappa=20.0$, $\tau_v=5$, $\tau_p=5$, $\tau_w=0.60$, $\tau_h=3$), exact Eq. (1)–(7) without corridor/ego-speed/VRU extensions.
   - **RoadGuard Baseline**: `RoadGuardThresholds.paperBaseline` ($0.50 A_d/\tau_a + 0.20 G_t/\tau_g + 0.30 \Delta v/\tau_v$, $0.70 R_{\text{vis}} + 0.30 R_{\text{sens}}$, $0\text{–}100$ score) without quality-aware suppression.
3. **`EvaluationMode.contextDrive2` (Proposed Unified System)**: Enables corridor attenuation, ego-speed calibration, scene-density adaptation, VRU/heavy-vehicle boost, quality-aware sensor fusion, post-encounter bump corroboration, coverage-aware routing, and cross-domain compounding escalation.

## 4.2 Reproducing the 9-Configuration Ablation Suite

```powershell
# Controlled ablations + host CPU TFLite benchmark of roadguard_yolov8n_int8.tflite
py -3.13 research\run_ablations.py

# Optional external clip JSON (Nexar / DAD / CCD bbox schema)
py -3.13 research\evaluate_temporisk.py --clips-json path\to\external_clips.json
```

Outputs are saved to `research/results/ablation_results.json` and `research/results/ablation_summary.md`.

## 4.3 Observed Controlled Benchmark & Host TFLite Results

> **Integrity Separation**: The numbers below come strictly from controlled deterministic synthetic suites (`14` traffic clips, `8` fusion cases, `3` route cases) and genuine TensorFlow Lite CPU inference on `roadguard_yolov8n_int8.tflite`. They must **not** be presented as external dataset (Nexar/RDD2022) or physical on-device Snapdragon/MediaTek benchmarks.

### Temporal Collision Anticipation (Controlled 14-Clip Benchmark)

| Variant | Precision | Recall | FAR (%) | AP@500ms | AP@1000ms | AP@1500ms | mAP | mTTA (s) |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| `frame_only` | 1.000 | 0.125 | 0.0% | 0.000 | 0.000 | 0.000 | 0.000 | 0.10 |
| `simple_tracker` | 0.571 | 1.000 | 100.0% | 1.000 | 1.000 | 1.000 | 1.000 | 3.15 |
| `ema` | 0.000 | 0.000 | 0.0% | 0.000 | 0.000 | 0.000 | 0.000 | 0.00 |
| `temporisk_additive` | 0.889 | 1.000 | 16.7% | 1.000 | 1.000 | 1.000 | 1.000 | 3.05 |
| `temporisk_geom` | 0.889 | 1.000 | 16.7% | 1.000 | 1.000 | 1.000 | 1.000 | 3.05 |
| `contextdrive2` | 1.000 | 1.000 | 0.0% | 1.000 | 1.000 | 1.000 | 1.000 | 2.95 |

### RoadGuard Sensor-Vision Fusion (Controlled 8-Case Suite)

| Variant | Precision | Recall | F1 | False Positive Rate |
|---|---:|---:|---:|---:|
| `vision_only` | 1.000 | 0.750 | 0.857 | 0.000 |
| `vision_speed` | 1.000 | 0.500 | 0.667 | 0.000 |
| `vision_accel` | 1.000 | 0.750 | 0.857 | 0.000 |
| `roadguard_static_baseline` | 1.000 | 0.500 | 0.667 | 0.000 |
| `contextdrive2_quality_aware` | 1.000 | 0.500 | 0.667 | 0.000 |

### Real Host TFLite Runtime (`roadguard_yolov8n_int8.tflite`)

- Input tensor: `[1, 512, 512, 3]` `int8` (scale `0.003921568859368563`, zeroPoint `-128`)
- Output tensor: `[1, 9, 5376]` `int8` (scale `0.004264793358743191`, zeroPoint `-128`)
- Mean host CPU inference latency (`host_x86_cpu_tflite_4threads`, 8 runs after warmup): **`20.71 ms`** (`48.28 FPS`)

### Route Selection Ablation

- Naive Hazard Density ($N_r/L_r$) selected `R3_unobserved_zero` (`0.0 hazards/km`, `0%` observed coverage).
- ContextDrive 2.0 selected `R1_observed_clean` (`90%` observed coverage, HRR `56.0%` vs `R2_observed_rough`).

---

# 5. Model Training, INT8 Quantization & On-Device Deployment

## 5.1 Deployed Models in `app/assets/models/`

1. **`yolo26n_w8a32.tflite`**: Mobile real-time traffic & VRU detector (`car`, `truck`, `bus`, `motorcycle`, `person`, `bicycle`), executed in live physical camera `YOLOView` and `CARLA`/`Replay` image predictor.
2. **`roadguard_yolov8n_int8.tflite`** (3,253,707 bytes):
   - Source: `mashrafi05/RoadGuard-HazardDetection-RiderWarning-Heatmap-YOLOv8n` (`best_full_integer_quant.tflite`, MIT license).
   - Verified FlatBuffer Signature & Quantization Parameters:
     - Input: `'serving_default_images:0'`, shape `[1, 512, 512, 3]`, dtype `int8`, scale `0.003921568859368563`, zeroPoint `-128`.
     - Output: `'PartitionedCall:0'`, shape `[1, 9, 5376]`, dtype `int8`, scale `0.004264793358743191`, zeroPoint `-128`.
   - Verified `metadata.json` Class Indices (note index difference from RoadGuard paper Table 1 text):
     - `0`: `Longitudinal Crack` (severity 15)
     - `1`: `Transverse Crack` (severity 15)
     - `2`: `Alligator Crack` (severity 15)
     - `3`: `Pothole` (severity 20)
     - `4`: `Speed Breaker` (severity 25)

## 5.2 Native Android INT8 LiteRT Support

Bundled inside `packages/ultralytics_yolo/android/src/main/kotlin/com/ultralytics/yolo/`:
- `TfliteQuantReader.kt` extracts FlatBuffer `Tensor` type codes and `QuantizationParameters` (`scale`, `zeroPoint`) directly from any `.tflite` binary.
- `LiteRtModel.kt` quantizes `[0..1]` normalized float RGB inputs to signed `int8` (`byte`) via `q = clamp(round(x / scale + zeroPoint), -128, 127)` when the model expects `INT8`, executes on LiteRT CPU/XNNPACK (`useGpu: false`), and dequantizes `INT8` output tensors back to `FloatArray` using `(q - zeroPoint) * scale`.
- Multi-instance execution (`useMultiInstance: true`) keeps the primary traffic detector and secondary `RoadHazardDetectorService` isolated without colliding in `YOLOInstanceManager`.

## 5.3 Reproducible Retraining & INT8 Export Pipeline

See `research/train_roadguard_pipeline.py` for Ultralytics YOLOv8n/YOLO26n training on combined **RDD2022 (`D00`, `D10`, `D20`, `D40`)** and **BDRoad-Sense** annotations at `512x512` with full-integer INT8 post-training quantization:

```powershell
# Schema & mapping verification
py -3.13 research\train_roadguard_pipeline.py --dry-run

# Full training & INT8 TFLite export (requires local dataset & GPU)
py -3.13 research\train_roadguard_pipeline.py --data roadguard_5class.yaml --epochs 80 --imgsz 512
```

---

# 6. ContextDrive 2.0 Live & CARLA 0.9.16 Demo Guide

## 6.1 USB & Telemetry Connection Setup

- **Video Stream (CARLA / Replay -> Phone)**: TCP binary protocol (`CDVF` v1, 14-byte header) over USB-C ADB reverse/forward on port **`8088`**.
- **Telemetry Stream (CARLA / Replay -> Phone)**: HTTP JSON POST on port **`8080`** (`/telemetry`) over Wi-Fi (or local hotspot).

```powershell
# 1. Confirm phone USB connection and forward CARLA virtual camera port
adb devices
adb forward tcp:8088 tcp:8088
adb reverse tcp:8088 tcp:8088

# 2. Launch CARLA Manual Driving Rig with IMU + GNSS + Collision sensors attached
cd c:\Users\chris\Documents\projects\ContextDrive\carla
py -3.12 -u manual_driving_rig.py --stream --phone <PHONE_IP> --stream-video --video-port 8088
```

On the phone: open **Settings (bug icon)** -> enable `CARLA Demo Mode` and `CARLA Virtual Camera (USB)`, then switch the top-right AppBar badge from **`PHONE`** to **`CARLA`**.

## 6.2 Running Automated CARLA Scenarios (`carla_scenarios.py`)

```powershell
py -3.12 carla_scenarios.py --list-scenarios

# TempoRisk 12 Traffic & VRU Scenarios
py -3.12 -u carla_scenarios.py --scenario car_approach --stream --phone <PHONE_IP> --stream-video
py -3.12 -u carla_scenarios.py --scenario truck_approach --stream --phone <PHONE_IP> --stream-video
py -3.12 -u carla_scenarios.py --scenario pedestrian_crossing --stream --phone <PHONE_IP> --stream-video
py -3.12 -u carla_scenarios.py --scenario cut_in --stream --phone <PHONE_IP> --stream-video
py -3.12 -u carla_scenarios.py --scenario sudden_braking --stream --phone <PHONE_IP> --stream-video
py -3.12 -u carla_scenarios.py --scenario adjacent_safe_pass --stream --phone <PHONE_IP> --stream-video

# Environmental & Night Scenarios
py -3.12 -u carla_scenarios.py --scenario weather_heavy_rain --stream --phone <PHONE_IP> --stream-video
py -3.12 -u carla_scenarios.py --scenario weather_fog --stream --phone <PHONE_IP> --stream-video
py -3.12 -u carla_scenarios.py --scenario weather_night --stream --phone <PHONE_IP> --stream-video

# Road-Surface Props & Physical Bump Scenarios
py -3.12 -u carla_scenarios.py --scenario speed_breaker_bump --stream --phone <PHONE_IP> --stream-video
py -3.12 -u carla_scenarios.py --scenario road_pothole_prop --stream --phone <PHONE_IP> --stream-video
```

## 6.3 Real-Road Video Replay Mode (`replay_road_video.py`)

To demonstrate genuine on-device **RoadGuard 5-class inference** (`Pothole`, `Speed Breaker`, `Longitudinal/Transverse/Alligator Crack`) indoor on real-world road footage:

```powershell
adb forward tcp:8088 tcp:8088
py -3.12 -u replay_road_video.py --source path\to\real_road_video.mp4 --phone <PHONE_IP> --fps 12 --loop
```

## 6.4 Physical Smartphone Field Evaluation

1. Keep toggle on **`PHONE`** and mount the device in a fixed cradle or hold steady.
2. Open **Dashboard** tab -> tap **Calibrate Mount** while stationary for ~1.5s until state turns `Gravity Calibrated` (driving straight completes `Calibrated (Full)`).
3. Switch between **Baseline A**, **Baseline B**, and **ContextDrive 2.0** in **Diagnostics** or **Settings** to compare scores live.
4. Open **Road Map** tab -> inspect hazard markers, observed coverage breadcrumbs, heatmap circles, and tap **Compare Routes** to contrast OSRM or CARLA topology alternatives.
5. Open **History** tab -> tap **Export CSV** / **Export JSON** to export persisted SQLite hazard & session logs.

---

# 7. Honest Known Limitations & Future Scope

1. **Image-Space Depth vs Metric Distance**: Neither `yolo26n_w8a32.tflite` nor `roadguard_yolov8n_int8.tflite` performs monocular metric depth calibration or metric Time-to-Collision (TTC). All TempoRisk visual proximity (`bottomDepthProxy`), closure rate, and area-growth metrics remain explicitly normalized image-space proxies unless paired with external CARLA telemetry.
2. **Phone IMU Requires Mount Alignment for Directional Braking**: While gravity removal (`dynamicAccelerationMps2`) and vertical bump detection operate without forward orientation, longitudinal braking vs acceleration classification on a physical phone requires `MountCalibrationState.fullyCalibrated` (stationary gravity calibration + straight-line forward acceleration). When `uncalibrated` or `unreliable`, ContextDrive 2.0 refuses ungrounded directional claims rather than guessing.
3. **Synthetic vs External Evaluation Scope in Offline Sandbox**: Because no live CARLA server, attached ADB phone, or downloaded multi-gigabyte Nexar/RDD2022 datasets were attached in this workspace session, end-to-end Snapdragon/MediaTek phone FPS and external dataset mAP remain to be recorded on physical hardware/datasets using the provided `research/evaluate_temporisk.py`, `research/evaluate_roadguard.py`, and `DiagnosticsScreen` tools. Host CPU TFLite runtime timing (`20.71 ms` / `48.28 FPS`) and all 9 controlled ablation runs are actual observed executions.
4. **CARLA Synthetic Pavement Texture Domain Gap**: CARLA 0.9.16 lacks native photorealistic potholes/alligator cracks across all Town maps. `carla_scenarios.py` places static props/speed-breaker obstacles ahead and measures collision/IMU shock, while genuine visual crack/pothole inference is cleanly demonstrable via physical camera or `replay_road_video.py` on real-road recordings.
5. **External Network Services Optional & Secret-Free**: OpenWeather, Overpass speed limits, OSRM route lookup, and Supabase hazard sync require network access and runtime/`--dart-define` credentials where applicable. When offline or unconfigured, all core risk assessment, SQLite persistence, and CARLA demos operate locally without blocking or fake data.
