# ContextDrive 2.0 Ablation Benchmark Results

> **Honesty Note:** Temporal collision & sensor-fusion ablations below run on deterministic 
> controlled synthetic test suites (`14` collision/negative clips, `8` sensor-vision fusion cases, 
> `3` route coverage cases). Host TFLite metrics measure real execution of `roadguard_yolov8n_int8.tflite`.

## 1. Temporal Collision Anticipation (Synthetic 14-Clip Benchmark)

| Variant | Precision | Recall | FAR (%) | AP@500ms | AP@1000ms | AP@1500ms | mAP | mTTA (s) |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| `frame_only` | 1.000 | 0.125 | 0.0% | 0.000 | 0.000 | 0.000 | 0.000 | 0.10 |
| `simple_tracker` | 0.571 | 1.000 | 100.0% | 1.000 | 1.000 | 1.000 | 1.000 | 3.15 |
| `ema` | 0.000 | 0.000 | 0.0% | 0.000 | 0.000 | 0.000 | 0.000 | 0.00 |
| `temporisk_additive` | 0.889 | 1.000 | 16.7% | 1.000 | 1.000 | 1.000 | 1.000 | 3.05 |
| `temporisk_geom` | 0.889 | 1.000 | 16.7% | 1.000 | 1.000 | 1.000 | 1.000 | 3.05 |
| `contextdrive2` | 1.000 | 1.000 | 0.0% | 1.000 | 1.000 | 1.000 | 1.000 | 2.95 |

## 2. RoadGuard Sensor-Vision Fusion Ablation (Controlled 8-Case Suite)

| Variant | Precision | Recall | F1 | False Positive Rate |
|---|---:|---:|---:|---:|
| `vision_only` | 1.000 | 0.750 | 0.857 | 0.000 |
| `vision_speed` | 1.000 | 0.500 | 0.667 | 0.000 |
| `vision_accel` | 1.000 | 0.750 | 0.857 | 0.000 |
| `roadguard_static_baseline` | 1.000 | 0.500 | 0.667 | 0.000 |
| `contextdrive2_quality_aware` | 1.000 | 0.500 | 0.667 | 0.000 |

## 3. Real Host CPU TFLite Runtime (`roadguard_yolov8n_int8.tflite`)

- **Available**: `True`
- **Input / Output**: `[1, 512, 512, 3] <class 'numpy.int8'>` -> `[1, 9, 5376] <class 'numpy.int8'>`
- **Mean Inference Latency**: `20.71 ms` (`48.28 FPS` on `host_x86_cpu_tflite_4threads`)

## 4. Hazard-Aware Routing Ablation

- **Naive Hazard Density Selected**: `R3_unobserved_zero` (safely grounded: `False`)
- **ContextDrive 2.0 Coverage-Aware Selected**: `R1_observed_clean` (safely grounded: `True`)
- **RoadGuard HRR% (`R1` vs `R2`)**: `56.0%`
