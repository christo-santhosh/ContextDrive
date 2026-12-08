# Novel Research Contributions in ContextDrive 2.0

Beyond implementing TempoRisk (Le & Incel, 2026) and RoadGuard (Mashrafi et al., 2026), ContextDrive 2.0 directly resolves key failure modes documented in both papers and introduces six concrete architectural contributions:

## Contribution 1: Multi-Domain Dual-Hazard Architecture (Traffic + Pavement + Environment)
- **Limitation Addressed**: TempoRisk detects vehicles/VRUs while remaining blind to potholes, cracks, and speed breakers; RoadGuard detects pavement distress and phone shocks without tracking dynamic closing traffic.
- **Design**: ContextDrive 2.0 runs `AdaptiveInferenceScheduler` allocating primary frame budget to YOLO26n traffic/VRU detection (`trafficBudgetMs = 75`) and dynamically pacing `roadguard_yolov8n_int8.tflite` on a lower `70%` forward-asphalt ROI (`RoadHazardDetectorService`). `RiskEngine` merges TempoRisk, RoadGuard, ContextDrive v5.1 kinematics, weather, daylight, and visibility, escalating to **`Critical`** when active traffic collision risk compounds with an unmitigated road-surface hazard or adverse weather (`unified_risk_engine_test.dart`).

## Contribution 2: Corridor-Aware, Ego-Speed & VRU-Compensated TempoRisk Extensions
- **Limitation Addressed**: TempoRisk Section 5 notes false positives from adjacent-lane traffic at large box areas, static close vehicles when stationary, dense urban congestion, and delayed reaction for small vulnerable road users (VRUs).
- **Design** (`app/lib/engine/temporal_risk_memory.dart`):
  - **Corridor Attenuation**: Weights interaction score via lateral bearing Gaussian falloff plus converging lateral-velocity gate so non-threatening adjacent-lane passes are attenuated cleanly.
  - **Ego-Speed Calibration**: Attenuates visual approach warnings when ego speed $< 5\text{ km/h}$ (`0.25x`–`0.35x`) and scales sensitivity sigmoidally at highway speed.
  - **Scene-Density Adaptation**: Increases triggering threshold incrementally in dense platoons while protecting corridor objects.
  - **VRU & Heavy-Vehicle Compensation**: Amplifies alert responsiveness for pedestrians/bicycles/motorcycles and heavy trucks/buses.

## Contribution 3: Gravity-Separated, Mount-Calibrated IMU Analytics & Shift Detection
- **Limitation Addressed**: RoadGuard uses uncalibrated 3-axis accelerometer RMS magnitude without mount alignment, gravity drift filtering during corners/hills, or outlier/re-mounting guards.
- **Design** (`app/lib/services/imu_service.dart`):
  - Adaptive complementary gravity low-pass filter ($\tau \approx 0.8\text{ s}$) separating gravitational acceleration from dynamic shock.
  - Interactive stationary gravity calibration + automatic straight-line forward-axis inference (`MountCalibrationState`).
  - Orientation-shift watchdog detecting sustained $>38^\circ$ mount re-orientation and downgrading to `unreliable` while refusing uncalibrated longitudinal braking classification.

## Contribution 4: Quality-Aware Sensor-Vision Fusion & Post-Encounter Bump Corroboration
- **Limitation Addressed**: Static 50:20:30 / 70:30 weights allow stationary phone handling shocks or aggressive cornering (`gyro > 1.8 rad/s`) to look identical to pothole impacts, or zero out sensor weight completely when one axis fails.
- **Design** (`app/lib/managers/road_hazard_tracker.dart`, `app/lib/engine/roadguard_risk_engine.dart`):
  - Independent modality quality weighting (`accQuality`, `gyroQuality`, `gpsQuality`, `visQuality`).
  - **2.5s Encounter Corroboration**: When a confirmed visual pothole or speed breaker exits the bottom camera edge (`bottomPosition >= 0.55`), `RoadHazardTracker.corroborateWithImpact` links any vertical bump spike occurring within `2.5s` directly to that hazard record and elevates trust.

## Contribution 5: Coverage-Aware Geospatial Deduplication, Freshness Decay & Safe Routing
- **Limitation Addressed**: RoadGuard's `HazardDensity = N_r / L_r` ranks **unobserved roads with 0 recorded hazards** as safer than surveyed roads with known minor cracks—the "unobserved road trap".
- **Design** (`app/lib/services/hazard_store.dart`, `app/lib/services/route_recommendation_service.dart`):
  - Spatial-and-bearing duplicate merging (`<= 15m`, `<= 45°` heading delta) distinguishing observation GPS position from forward-projected hazard position.
  - Exponential 14-day half-life freshness decay (`floor = 0.15`) + repeat-confirmation reliability score.
  - `observed_segments` coverage breadcrumbs enforcing an explicit uncertainty penalty (`+18.0`) and warning label (`Insufficient coverage — do NOT assume safe`) whenever $<15\%$ of a candidate route has recorded telemetry.

## Contribution 6: Native Android LiteRT Full-Integer INT8 Quantization Support
- **Limitation Addressed**: `ultralytics_yolo`'s bundled `LiteRtModel.kt` only wrote `FLOAT32` tensors and lacked FlatBuffer quantization metadata parsing for `best_full_integer_quant.tflite`.
- **Design** (`TfliteQuantReader.kt` + `LiteRtModel.kt`): Pure-Kotlin FlatBuffer quantization extraction enabling native on-device CPU/XNNPACK inference of `[1, 512, 512, 3]` `INT8` models alongside `yolo26n_w8a32.tflite`.
