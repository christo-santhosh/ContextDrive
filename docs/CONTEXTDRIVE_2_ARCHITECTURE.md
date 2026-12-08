# ContextDrive 2.0 Architecture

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
