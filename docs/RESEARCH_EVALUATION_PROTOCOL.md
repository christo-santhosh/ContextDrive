# Research Evaluation & Ablation Protocol

This document defines the exact evaluation methodology, dataset separation rules, baseline definitions, and observed benchmark outputs in `research/results/`.

## 1. Evaluation Modes & Baselines (`EvaluationMode`)

ContextDrive 2.0 separates baseline comparisons inside `app/lib/models/context_vector.dart`, `app/lib/engine/risk_engine.dart`, and `app/lib/engine/temporal_risk_memory.dart`:

1. **`EvaluationMode.contextDriveBaseline` (Baseline A — ContextDrive v5.1)**:
   - Original speed/weather/daylight/braking/camera area-growth rules without TempoRisk geometric-mean scoring and without RoadGuard 5-class hazards.
2. **`EvaluationMode.paperBaselines` (Baseline B — Faithful Paper Equations)**:
   - **TempoRisk Baseline**: `TempoRiskConfig.paperBaseline` ($\kappa=20.0$, $\tau_v=5$, $\tau_p=5$, $\tau_w=0.60$, $\tau_h=3$), exact Eq. (1)–(7) without corridor/ego-speed/VRU extensions.
   - **RoadGuard Baseline**: `RoadGuardThresholds.paperBaseline` ($0.50 A_d/\tau_a + 0.20 G_t/\tau_g + 0.30 \Delta v/\tau_v$, $0.70 R_{\text{vis}} + 0.30 R_{\text{sens}}$, $0\text{–}100$ score) without quality-aware suppression.
3. **`EvaluationMode.contextDrive2` (Proposed Unified System)**:
   - Enables corridor attenuation, ego-speed calibration, scene-density adaptation, VRU/heavy-vehicle boost, quality-aware sensor fusion, post-encounter bump corroboration, coverage-aware routing, and cross-domain compounding escalation.

## 2. How to Reproduce the 9-Configuration Ablation Suite

```powershell
# Controlled ablations + host CPU TFLite benchmark of roadguard_yolov8n_int8.tflite
py -3.13 research\run_ablations.py

# Optional external clip JSON (Nexar / DAD / CCD bbox schema)
py -3.13 research\evaluate_temporisk.py --clips-json path\to\external_clips.json
```

Outputs are saved to `research/results/ablation_results.json` and `research/results/ablation_summary.md`.

## 3. Observed Controlled Benchmark & Host TFLite Results

> **Integrity Separation**: The numbers below come strictly from controlled deterministic synthetic suites (`14` traffic clips, `8` fusion cases, `3` route cases) and genuine TensorFlow Lite CPU inference on `roadguard_yolov8n_int8.tflite`. They must **not** be presented as external dataset (Nexar/RDD2022) or physical on-device Snapdragon/MediaTek benchmarks.

### 3.1 Temporal Collision Anticipation (Controlled 14-Clip Benchmark)

| Variant | Precision | Recall | FAR (%) | AP@500ms | AP@1000ms | AP@1500ms | mAP | mTTA (s) |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| `frame_only` | 1.000 | 0.125 | 0.0% | 0.000 | 0.000 | 0.000 | 0.000 | 0.10 |
| `simple_tracker` | 0.571 | 1.000 | 100.0% | 1.000 | 1.000 | 1.000 | 1.000 | 3.15 |
| `ema` | 0.000 | 0.000 | 0.0% | 0.000 | 0.000 | 0.000 | 0.000 | 0.00 |
| `temporisk_additive` | 0.889 | 1.000 | 16.7% | 1.000 | 1.000 | 1.000 | 1.000 | 3.05 |
| `temporisk_geom` | 0.889 | 1.000 | 16.7% | 1.000 | 1.000 | 1.000 | 1.000 | 3.05 |
| `contextdrive2` | 1.000 | 1.000 | 0.0% | 1.000 | 1.000 | 1.000 | 1.000 | 2.95 |

### 3.2 RoadGuard Sensor-Vision Fusion (Controlled 8-Case Suite)

| Variant | Precision | Recall | F1 | False Positive Rate |
|---|---:|---:|---:|---:|
| `vision_only` | 1.000 | 0.750 | 0.857 | 0.000 |
| `vision_speed` | 1.000 | 0.500 | 0.667 | 0.000 |
| `vision_accel` | 1.000 | 0.750 | 0.857 | 0.000 |
| `roadguard_static_baseline` | 1.000 | 0.500 | 0.667 | 0.000 |
| `contextdrive2_quality_aware` | 1.000 | 0.500 | 0.667 | 0.000 |

### 3.3 Real Host TFLite Runtime (`roadguard_yolov8n_int8.tflite`)

- Input tensor: `[1, 512, 512, 3]` `int8` (scale `0.003921568859368563`, zeroPoint `-128`)
- Output tensor: `[1, 9, 5376]` `int8` (scale `0.004264793358743191`, zeroPoint `-128`)
- Mean host CPU inference latency (`host_x86_cpu_tflite_4threads`, 8 runs after warmup): **`20.71 ms`** (`48.28 FPS`)

### 3.4 Route Selection Ablation

- Naive Hazard Density ($N_r/L_r$) selected `R3_unobserved_zero` (`0.0 hazards/km`, `0%` observed coverage).
- ContextDrive 2.0 selected `R1_observed_clean` (`90%` observed coverage, HRR `56.0%` vs `R2_observed_rough`).
