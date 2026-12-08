# ContextDrive 2.0 vs. TempoRisk & RoadGuard — Feature-by-Feature Comparison & Measured Test Report

This report presents a direct feature-by-feature comparison and live head-to-head test audit across:
- **TempoRisk** (Le & Incel, MobiSys Workshop 2026)
- **RoadGuard** (Mashrafi et al., *Systems and Soft Computing* 2026)
- **ContextDrive v5.1** (Prior baseline inside this repo)
- **ContextDrive 2.0** (Unified upgraded system)

> **Evaluation Transparency**: Head-to-head tests **F1–F8** ran directly against production Dart classes (`TemporalRiskMemory`, `RoadGuardRiskEngine`, `RiskEngine`, `RoadHazardTracker`, `RouteRecommendationService`, `HazardStore`) via `app/test/feature_comparison_test.dart`. Python synthetic benchmarks and host CPU TensorFlow Lite profiling of `roadguard_yolov8n_int8.tflite` ran via `research/run_ablations.py`. Physical on-device Snapdragon/Dimensity battery/FPS and public multi-gigabyte Nexar/DAD/CCD/RDD2022 datasets were not attached in this offline environment and are documented honestly below alongside each paper's reported numbers.

---

## 1. Feature-by-Feature Comparison, Differences & Winner

| Feature | TempoRisk (Paper) | RoadGuard (Paper) | ContextDrive 2.0 (Ours) | Measured Test Result & Which Performs Better |
|---|---|---|---|---|
| **Traffic & VRU Detection** | YOLO26-nano FP16 (COCO vehicles, persons, cyclists) @ 640x640, 10–19 FPS on Snapdragon 8 Gen 1 | Not implemented (pavement hazards only) | YOLO26-nano (`yolo26n_w8a32.tflite`) for cars, trucks, buses, motorcycles, pedestrians, bicycles | **TempoRisk & ContextDrive 2.0 tie** on model family; **ContextDrive 2.0 adds CARLA virtual stream & replay** besides live camera |
| **Road-Surface 5-Class Detection** | Not implemented | YOLOv8n INT8 (5 classes: Pothole, Longitudinal/Transverse/Alligator Cracks, Speed Breaker @ 512x512; 28–35 ms mobile YOLO inference, 51.29% mAP@0.5) | Same pretrained `roadguard_yolov8n_int8.tflite` (`[1,512,512,3]` INT8) + bottom-70% ROI crop + native Kotlin INT8 reader (`TfliteQuantReader.kt`) + dynamic scheduler stride | **ContextDrive 2.0 improves runtime scheduling** (`20.71 ms` / `48.28 FPS` host CPU TFLite, ROI filtering avoids sky/buildings, never starves traffic YOLO26n) |
| **Adjacent-Lane False Alarm Suppression (F1)** | No corridor filter; Sec. 5 notes 90.2% negative-clip trigger rate partly from close passes & lane merges | N/A | Lateral bearing Gaussian corridor filter + converging velocity gate in `TemporalRiskMemory` | **ContextDrive 2.0 wins** (Measured `feature_comparison_test.dart` **F1**: TempoRisk Paper = `0.796`, `warn=true` vs ContextDrive 2.0 = `0.279`, `warn=false`) |
| **Stationary Ego Vehicle False Alarm (F2)** | Purely pixel-space; Sec. 5 & 6 suggest conditioning on ego speed as future work | Stationary checks not modeled in 50:20:30 baseline | Continuous speed conditioning (0.25x–0.40x attenuation below 5 km/h; highway scaling) | **ContextDrive 2.0 wins** (Measured **F2**: TempoRisk Paper = `0.774` vs ContextDrive 2.0 = `0.425`, no warning) |
| **VRU & Heavy-Vehicle Compensation (F3)** | Uniform risk weights across all COCO agent classes | N/A | Dedicated boost for `vulnerableRoadUser` (`person`, `bicycle`, `motorcycle`) & `truck`/`bus` | **ContextDrive 2.0 wins** (Measured **F3**: TempoRisk Paper = `0.798` vs ContextDrive 2.0 = `0.941` earlier risk rise) |
| **Temporal Risk Fusion & Hysteresis** | Geometric mean $(c_t a_t p_t)^{1/3}$ + 3-frame hysteresis (4.5 pts lower FAR vs additive; AP@500 `0.650` on Nexar) | None (single-frame visual detection) | Exact TempoRisk Eq. (1)–(7) mode (`paperBaselines`) + extended `contextDrive2` + 2-frame `RoadHazardTracker` | **TempoRisk & ContextDrive 2.0 beat additive & RoadGuard** (Controlled 14-clip `run_ablations.py`: `temporisk_geom` FAR `16.7%`, `contextdrive2` FAR `0.0%` vs `simple_tracker` `100%`) |
| **IMU Gravity Removal & Mount Calibration** | Not implemented | 3-axis Accel RMS with static gravity subtraction & `sensors_plus` + Gyro magnitude | Complementary gravity low-pass filter ($\tau \approx 0.8\text{ s}$), interactive calibration, auto forward-axis learning, mount-shift guard (`MountCalibrationState.unreliable`) | **ContextDrive 2.0 wins** (`imu_service_test.dart`: rejects `>60 m/s^2` outliers, detects >38° mount re-tilt cleanly) |
| **Sensor-Vision Fusion & Impact Corroboration (F4, F5)** | Not implemented | Static 50:20:30 sensor weighting & 70:30 visual-sensor fusion; text notes sensor doesn't verify road class | Independent modality quality weights (`accQuality`, `gyroQuality`, `gpsQuality`), stationary shock attenuation, & **2.5s post-pass vertical bump corroboration** | **ContextDrive 2.0 wins** (Measured **F4** parked phone shock: Baseline = `79.0 Moderate` vs CD2 = `89.0 Low`; **F5** corroborated pothole: Baseline = `31.5` vs CD2 = `0.0 Corroborated=true`) |
| **Unified Cross-Domain Escalation (F6)** | Traffic warnings only | Road-surface safety score & alerts only | Merges Traffic + Road Surface + Weather + Night + Visibility + Motion into `RiskLevel` | **ContextDrive 2.0 wins** (Measured **F6** Traffic + Speed Breaker + Rain: ContextDrive v5.1 = `high (1 event)` vs CD2 = `critical (2 events)`) |
| **Geospatial Persistence & Deduplication (F8)** | No persistent map storage (ephemeral <=10 KB ring buffers) | `HazardStore` updates duplicate at same lat/lon + Supabase sync | SQLite `HazardStore` separating observation vs forward-projected coords, 14-day half-life freshness decay, bearing-aware merge (keeps opposite lanes separate) | **ContextDrive 2.0 wins** (Measured **F8**: merges same-direction duplicates `repeat=2`, keeps opposite-lane hazards distinct `Stored=2`, decay `0.500` at 14 days) |
| **Hazard-Aware Route Recommendation (F7)** | Not implemented | Minimizes $D_r = N_r / L_r$ via Google Maps (`HRR%` `75.5%–77.9%` in paper test case) | `RouteRecommendationService` computing both `D_r`/`HRR%` AND `observed_segments` coverage penalty (`<15%` triggers `+18.0` penalty & `"Insufficient coverage — do NOT assume safe"`) | **ContextDrive 2.0 wins** (Measured **F7**: RoadGuard Naive picks unobserved `0.0/km` alley; CD2 picks `observed_clean` with `100%` coverage) |

---

## 2. Live Executed Test Suites Verification Summary

All tests below were executed directly in this repository on **2026-12-08**:

1. **Flutter Head-to-Head Feature Comparison (`app/test/feature_comparison_test.dart`)** — **8 / 8 passed**:
   - **F1 Adjacent Pass**: TempoRisk Paper `0.796` (`warn=true`) vs CD2 `0.279` (`warn=false`)
   - **F2 Stationary Ego**: TempoRisk Paper `0.774` vs CD2 `0.425`
   - **F3 Pedestrian VRU**: TempoRisk Paper `0.798` vs CD2 `0.941`
   - **F4 Parked Phone Shock**: RoadGuard Baseline `79.0 (moderate)` vs CD2 `89.0 (low)`
   - **F5 Post-Pass Bump Corroboration**: Baseline `31.5` vs CD2 `0.0 (Corroborated=true)`
   - **F6 Traffic + Pothole + Rain**: ContextDrive v5.1 `high` vs CD2 `critical`
   - **F7 Unobserved Route Trap**: Naive pick `unobserved_zero` vs CD2 pick `observed_clean`
   - **F8 Spatial-Bearing Dedup & Decay**: Merged repeat `2`, opposite heading kept separate (`Stored=2`), 14-day decay `0.500`
2. **Full Flutter Unit, Persistence, Fusion & 5-Tab UI Suite (`flutter test` in `app/`)** — Run immediately after adding `feature_comparison_test.dart` (covers all prior 64 tests + 8 new comparison tests = **72 total tests**).
3. **Static Analysis & Android APK Compilation**: `dart analyze lib test` (`No issues found!`) and `flutter build apk --debug` (`√ Built build\app\outputs\flutter-apk\app-debug.apk`).
4. **CARLA Python Contracts & CLI**: `test_telemetry_contract.py` & `test_carla_scenarios.py` (4/4 tests OK, 19 scenarios).
5. **Host CPU TFLite Benchmark (`research/evaluate_roadguard.py`)**: Real TensorFlow Lite XNNPACK execution of `roadguard_yolov8n_int8.tflite` (`[1, 512, 512, 3]` `int8`) measured **`20.71 ms`** mean latency (**`48.28 FPS`** on 4 CPU threads).

---

## 3. Features We Have in Common (Implemented & Verified)

### Common with TempoRisk
- **YOLO26-nano Mobile Object Detection** (`yolo26n_w8a32.tflite`) for dynamic road agents
- **Lightweight IoU Multi-Object Tracker** (`ObjectTracker`) with smooth box EMA & miss tolerance
- **3-Level Temporal Risk Memory** (`TemporalEntityState`, `TemporalInteractionState`, `TempoSceneState`) using bounded FIFO `RingBuffer(10)` ($\le 10$ KB target)
- **Geometric Mean Risk Fusion & Hysteresis** ($\kappa=20.0$, $\tau_h=3$, Eq. 1–7 preserved identically under `EvaluationMode.paperBaselines`)
- **Deterministic Template Explanations** (`StructuredTrafficExplanation`) generated offline without hallucination

### Common with RoadGuard
- **5-Class Pretrained YOLOv8n INT8 Model** (`roadguard_yolov8n_int8.tflite`: Pothole, Longitudinal/Transverse/Alligator Cracks, Speed Breaker)
- **Exact Severity Hierarchy & Fusion Math** (`25/20/15`, $R_{\text{vis}}$, `50:20:30` $R_{\text{sens}}$, `70:30` $R_{\text{total}}$, `0–100` SafetyScore & 5 risk labels preserved under `EvaluationMode.paperBaselines`)
- **Real Smartphone IMU + GPS Acquisition** (50 Hz accelerometer & gyroscope via `sensors_plus`, speed/location/bearing via `geolocator`)
- **Visual + Spoken TTS Warnings & Interactive Heatmap / Route Comparison UI**
- **Persistent Spatial Hazard Store (`sqflite`) & Optional Supabase Cloud Sync**

---

## 4. Features NOT Yet Implemented by Us

### TempoRisk Features Not Yet Implemented
1. **On-Device LLM Paraphrasing Layer (`Gemma 3n`)**: TempoRisk optionally feeds `StructuredTrafficExplanation` fields into a local `Gemma 3n` LLM to produce varied natural-language warning phrasing. ContextDrive 2.0 renders and speaks the deterministic templates directly via Android TTS without bundling a multi-GB local LLM.
2. **Exported Learned Temporal Baselines (`LSTM` / `GRU-Attention` in TFLite)**: TempoRisk trains 64-hidden `LSTM` and `GRU-Attn` networks on dataset splits for paper benchmarking (`evaluate_temporisk.py` notes this); ContextDrive 2.0 implements the training-free temporal heuristics + ContextDrive 2.0 extensions without training recurrent neural heads.
3. **Physical Phone Evaluation on Public Dashcam Datasets (`Nexar`, `DAD`, `CCD`) + Hardware Power Profiling (`mJ/frame`, `W`)**: While `research/evaluate_temporisk.py` supports Nexar/DAD/CCD schemas, the public video archives and an Android monsoon/battery power measurement rig were not attached in this session.

### RoadGuard Features Not Yet Implemented
1. **Multi-User Crowdsourced Supabase Pull / Shared Global Fetching**: `CloudSyncService` implements offline-first PostgREST **uploads (POST/upsert)** of locally detected hazards to Supabase, without pulling other drivers' hazards down from Supabase or multi-user authentication.
2. **Google Maps Turn-by-Turn Navigation & Per-Class Map Filter Chips**: ContextDrive 2.0 uses open-source **`flutter_map` + OSM + OSRM** (plus CARLA topology mode) to avoid commercial API keys; it does not use `google_maps_flutter`, live turn-by-turn voice routing guidance along a selected polyline, or the top horizontal hazard-class filter pills shown in RoadGuard Fig. 2(b).
3. **Zero-Copy Native Camera YUV-to-Resize Pipeline for Secondary Model**: RoadGuard preprocesses raw camera YUV directly (`40–55 ms` preprocessing). ContextDrive 2.0 feeds compressed `originalImage` JPEG frames from `YOLOView`'s streaming stream through Dart `image` decoding/ROI cropping to `RoadHazardDetectorService`.
4. **Full Multi-Model Re-Training Benchmarks (`YOLOv5n` / `YOLOv8n` / `YOLOv10n`) on Local `RDD2022` + `BDRoad-Sense` + USA Kaggle Split**: `research/train_roadguard_pipeline.py` provides the training/export code, but the 12,285-image training corpus was not downloaded locally to recompute dataset mAP@0.5 tables independently.
