"""Reproducible RoadGuard / ContextDrive 2.0 5-Class Road Hazard Training & INT8 TFLite Export Pipeline.

Dataset harmonization (RDD2022 + BDRoad-Sense -> RoadGuard 5-class ontology):
- RDD2022 `D00` -> Class 0: Longitudinal Crack
- RDD2022 `D10` -> Class 1: Transverse Crack
- RDD2022 `D20` -> Class 2: Alligator Crack
- RDD2022 `D40` / BDRoad-Sense Pothole -> Class 3: Pothole
- BDRoad-Sense Speed Breaker -> Class 4: Speed Breaker

Usage:
    # Verify class mapping & YAML schema without downloading dataset:
    py -3.13 research/train_roadguard_pipeline.py --dry-run

    # Train & export full-integer INT8 TFLite (requires ultralytics + dataset):
    py -3.13 research/train_roadguard_pipeline.py --data roadguard_5class.yaml --epochs 80 --imgsz 512
"""

import argparse
import json
from pathlib import Path

CLASS_MAP = {
    0: "Longitudinal Crack",
    1: "Transverse Crack",
    2: "Alligator Crack",
    3: "Pothole",
    4: "Speed Breaker",
}

RDD2022_TO_ROADGUARD = {
    "D00": 0,  # Longitudinal Crack
    "D10": 1,  # Transverse Crack
    "D20": 2,  # Alligator Crack
    "D40": 3,  # Pothole
}


def generate_dataset_yaml(dataset_root: Path, out_yaml: Path) -> str:
    yaml_content = "\n".join(
        [
            f"path: {dataset_root.as_posix()}",
            "train: images/train",
            "val: images/val",
            "test: images/test",
            "",
            "names:",
            *[f"  {idx}: {name}" for idx, name in CLASS_MAP.items()],
        ]
    )
    out_yaml.parent.mkdir(parents=True, exist_ok=True)
    out_yaml.write_text(yaml_content + "\n", encoding="utf-8")
    return yaml_content


def train_and_export(args):
    from ultralytics import YOLO

    model = YOLO(args.base_weights)
    results = model.train(
        data=args.data,
        epochs=args.epochs,
        imgsz=args.imgsz,
        batch=args.batch,
        device=args.device,
        project=args.project,
        name=args.run_name,
        hsv_h=0.015,
        hsv_s=0.5,
        hsv_v=0.4,
        scale=0.5,
        fliplr=0.5,
    )
    best_pt = Path(results.save_dir) / "weights" / "best.pt"
    best_model = YOLO(str(best_pt))
    exported_tflite = best_model.export(
        format="tflite",
        imgsz=args.imgsz,
        int8=True,
        data=args.data,
    )
    print(f"[EXPORT] INT8 TFLite saved at: {exported_tflite}")


def main():
    parser = argparse.ArgumentParser(description="RoadGuard 5-class YOLOv8n/YOLO26n Training & INT8 Export")
    parser.add_argument("--dry-run", action="store_true", help="Verify schema and export pipeline config only")
    parser.add_argument("--data", default="roadguard_5class.yaml")
    parser.add_argument("--base-weights", default="yolov8n.pt")
    parser.add_argument("--epochs", type=int, default=80)
    parser.add_argument("--imgsz", type=int, default=512)
    parser.add_argument("--batch", type=int, default=16)
    parser.add_argument("--device", default="0")
    parser.add_argument("--project", default="runs/roadguard")
    parser.add_argument("--run-name", default="yolov8n_512_int8")
    args = parser.parse_args()

    if args.dry_run:
        summary = {
            "dry_run": True,
            "imgsz": args.imgsz,
            "quantization": "int8_full_integer",
            "class_map": CLASS_MAP,
            "rdd2022_mapping": RDD2022_TO_ROADGUARD,
            "base_weights": args.base_weights,
        }
        print(json.dumps(summary, indent=2))
        return

    train_and_export(args)


if __name__ == "__main__":
    main()
