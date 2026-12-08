# Model Training, INT8 Quantization & On-Device Deployment

## 1. Deployed Models in `app/assets/models/`

1. **`yolo26n_w8a32.tflite`**:
   - Purpose: Mobile real-time traffic & VRU detector (`car`, `truck`, `bus`, `motorcycle`, `person`, `bicycle`).
   - Used in: Live physical camera `YOLOView` (`useGpu` / hardware delegates) and `CARLA`/`Replay` image predictor.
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

## 2. Native Android INT8 LiteRT Support

Bundled inside `packages/ultralytics_yolo/android/src/main/kotlin/com/ultralytics/yolo/`:
- `TfliteQuantReader.kt` extracts FlatBuffer `Tensor` type codes and `QuantizationParameters` (`scale`, `zeroPoint`) directly from any `.tflite` binary.
- `LiteRtModel.kt` quantizes `[0..1]` normalized float RGB inputs to signed `int8` (`byte`) via `q = clamp(round(x / scale + zeroPoint), -128, 127)` when the model expects `INT8`, executes on LiteRT CPU/XNNPACK (`useGpu: false`), and dequantizes `INT8` output tensors back to `FloatArray` using `(q - zeroPoint) * scale`.
- Multi-instance execution (`useMultiInstance: true`) keeps the primary traffic detector and secondary `RoadHazardDetectorService` isolated without colliding in `YOLOInstanceManager`.

## 3. Reproducible Retraining & INT8 Export Pipeline

See `research/train_roadguard_pipeline.py` for Ultralytics YOLOv8n/YOLO26n training on combined **RDD2022 (`D00`, `D10`, `D20`, `D40`)** and **BDRoad-Sense** annotations at `512x512` with full-integer INT8 post-training quantization:

```powershell
# Schema & mapping verification
py -3.13 research\train_roadguard_pipeline.py --dry-run

# Full training & INT8 TFLite export (requires local dataset & GPU)
py -3.13 research\train_roadguard_pipeline.py --data roadguard_5class.yaml --epochs 80 --imgsz 512
```
