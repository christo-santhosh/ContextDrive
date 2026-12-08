# Research Paper Feature Parity Matrix

This matrix audits exact implementation status for every algorithmic and application-level feature from **TempoRisk (Le & Incel, 2026)** and **RoadGuard (Mashrafi et al., 2026)**.

## 1. TempoRisk Feature Parity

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

## 2. RoadGuard Feature Parity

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
