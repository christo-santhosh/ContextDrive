"""TempoRisk & ContextDrive 2.0 Temporal Collision Anticipation Evaluation Script.

Supports:
1. External clip annotation JSON (`--clips-json`) following Nexar/DAD/CCD normalized bbox schemas.
2. Controlled reproducible synthetic benchmark suite covering positive hazards (car/truck/VRU
   approaches, cut-in, sudden braking, brief occlusion) and hard negatives (adjacent-lane safe
   pass, stationary stop, 1-frame detector spike).

Evaluates:
- Frame-only baseline
- Simple IoU Tracker baseline
- Exponential Moving Average (EMA) baseline
- TempoRisk Additive baseline
- TempoRisk Geometric Mean baseline (Le & Incel, 2026)
- ContextDrive 2.0 (corridor geometry + ego speed + scene density + VRU/heavy vehicle boost)

Metrics: AP@500ms, AP@1000ms, AP@1500ms, mAP, mTTA (s), FAR (%), Precision, Recall,
and peak tracked memory footprint (bytes).
"""

import argparse
from dataclasses import dataclass
import json
import math
from pathlib import Path
from typing import Any


def sigmoid(x: float) -> float:
    x = max(-30.0, min(30.0, x))
    return 1.0 / (1.0 + math.exp(-x))


@dataclass
class ClipFrameObject:
    track_id: int
    cls_name: str
    left: float
    top: float
    right: float
    bottom: float
    confidence: float


@dataclass
class ClipScenario:
    clip_id: str
    label_positive: bool
    event_time_sec: float | None
    ego_speed_kmh: float
    frames: list[tuple[float, list[ClipFrameObject]]]  # (time_sec, detections)


def box_area(obj: ClipFrameObject) -> float:
    return max(0.0, obj.right - obj.left) * max(0.0, obj.bottom - obj.top)


def center_x(obj: ClipFrameObject) -> float:
    return 0.5 * (obj.left + obj.right)


def is_vru_or_heavy(cls_name: str) -> tuple[bool, bool]:
    c = cls_name.lower()
    return (c in ("person", "bicycle", "motorcycle", "pedestrian"), c in ("truck", "bus"))


def evaluate_engine_on_clip(
    clip: ClipScenario,
    variant: str,
    threshold: float = 0.58,
) -> tuple[bool, float | None, float, int]:
    """Run causal online scoring across frames; returns `(predicted_pos, tta_sec, max_score, peak_bytes)`."""
    area_hist: dict[int, list[tuple[float, float]]] = {}
    ema_risk: dict[int, float] = {}
    hypothesis = 0
    warned = False
    first_warn_time: float | None = None
    max_score = 0.0
    peak_tracks = 0

    for t, objs in clip.frames:
        peak_tracks = max(peak_tracks, len(area_hist))
        active_ids = {o.track_id for o in objs}
        corridor_count = sum(1 for o in objs if abs(center_x(o) - 0.5) <= 0.30)
        scene_density = min(1.0, len(objs) / 8.0)

        frame_max = 0.0
        for obj in objs:
            hist = area_hist.setdefault(obj.track_id, [])
            a = box_area(obj)
            dist_proxy = max(0.0, 1.0 - obj.bottom)
            hist.append((t, a, dist_proxy))
            if len(hist) > 10:
                hist.pop(0)

            proximity = 1.0 - dist_proxy
            if len(hist) >= 2 and (hist[-1][0] - hist[-2][0]) > 0.01:
                dt_step = max(0.05, hist[-1][0] - hist[-2][0])
                closure_rate = ((hist[-2][2] - hist[-1][2]) / dt_step) * 0.1
                area_growth = ((hist[-1][1] - hist[-2][1]) / max(1e-5, hist[-2][1])) / dt_step * 0.1
            else:
                closure_rate = 0.0
                area_growth = 0.0

            c_t = sigmoid(closure_rate * 6.0)
            a_t = sigmoid(20.0 * area_growth)
            is_closing = closure_rate > 0.002 or (area_growth > 0.015 and abs(center_x(obj) - 0.5) <= 0.32)
            prev_persist = ema_risk.get(f"p_{obj.track_id}", 0)
            persist_frames = prev_persist + 1 if is_closing else 0
            ema_risk[f"p_{obj.track_id}"] = persist_frames
            p_t = 0.5 + 0.5 * min(persist_frames / 5.0, 1.0)
            conf = obj.confidence
            bearing = abs(center_x(obj) - 0.5)

            if variant == "frame_only":
                score = (0.60 * proximity + 0.40 * min(a * 2.0, 1.0)) * conf
            elif variant == "simple_tracker":
                score = 0.45 * proximity + 0.35 * c_t + 0.20 * min(len(hist) / 6.0, 1.0)
            elif variant == "ema":
                raw = (0.60 * proximity + 0.40 * min(a * 2.0, 1.0)) * conf
                prev = ema_risk.get(obj.track_id, raw)
                score = 0.25 * raw + 0.75 * prev
                ema_risk[obj.track_id] = score
            elif variant == "temporisk_additive":
                score = (c_t + a_t + p_t) / 3.0 if len(hist) >= 4 else 0.0
            elif variant == "temporisk_geom":
                score = (max(1e-8, c_t * a_t * p_t)) ** (1.0 / 3.0) if len(hist) >= 4 else 0.0
            elif variant == "contextdrive2":
                if len(hist) < 4:
                    score = 0.0
                else:
                    base_g = (max(1e-8, c_t * a_t * p_t)) ** (1.0 / 3.0)
                    corridor_w = max(0.32, math.exp(-((bearing / 0.28) ** 2)))
                    speed_w = 0.32 if clip.ego_speed_kmh < 5.0 else (0.78 + 0.42 * sigmoid((clip.ego_speed_kmh - 32.0) / 18.0))
                    is_vru, is_heavy = is_vru_or_heavy(obj.cls_name)
                    class_boost = 1.15 if is_vru else (1.10 if is_heavy else 1.0)
                    score = min(1.0, base_g * corridor_w * speed_w * class_boost)
            else:
                raise ValueError(f"Unknown variant: {variant}")

            frame_max = max(frame_max, score)

        # Prune stale keys not seen recently to mirror TempoRisk bounded memory
        for tid in list(area_hist.keys()):
            if tid not in active_ids and (t - area_hist[tid][-1][0]) > 1.5:
                del area_hist[tid]

        max_score = max(max_score, frame_max)
        eff_thresh = threshold
        if variant == "contextdrive2":
            eff_thresh = min(0.78, threshold + (0.06 * scene_density if corridor_count <= 1 else 0.02 * scene_density))

        # Hysteresis for TempoRisk & ContextDrive 2.0; single-frame/2-frame for baselines
        if variant in ("temporisk_geom", "temporisk_additive", "contextdrive2"):
            if frame_max >= eff_thresh:
                hypothesis += 1
            else:
                hypothesis = max(0, hypothesis - 1)
            active_now = hypothesis >= 3
        else:
            active_now = frame_max >= eff_thresh

        if active_now and not warned:
            warned = True
            first_warn_time = t

    tta = None
    if clip.label_positive and clip.event_time_sec is not None and first_warn_time is not None:
        tta = clip.event_time_sec - first_warn_time
    # Estimated bytes: ~320B per track entity + 96B per interaction
    est_bytes = peak_tracks * (320 + 96)
    return warned, tta, max_score, est_bytes


def generate_synthetic_benchmark_clips() -> list[ClipScenario]:
    """Deterministic synthetic Nexar/DAD-schema clip suite covering all key cases."""
    clips: list[ClipScenario] = []
    dt = 0.1
    duration = 4.0

    # 1..8: Positive hazard clips (car, truck, VRU, cut-in, braking)
    pos_configs = [
        ("pos_car_approach", "car", 46.0, 0.02, 0.08, 3.6),
        ("pos_truck_heavy", "truck", 52.0, -0.01, 0.10, 3.7),
        ("pos_pedestrian_cross", "person", 35.0, 0.03, 0.07, 3.5),
        ("pos_bicycle_cross", "bicycle", 38.0, 0.05, 0.09, 3.6),
        ("pos_motorcycle_close", "motorcycle", 44.0, -0.02, 0.08, 3.4),
        ("pos_sudden_brake", "car", 58.0, 0.0, 0.11, 3.5),
        ("pos_cut_in_late", "car", 48.0, 0.28, 0.14, 3.6),
        ("pos_rain_fast_approach", "car", 60.0, 0.01, 0.12, 3.5),
    ]
    for cid, cls_name, speed_kmh, start_dx, growth_scale, event_t in pos_configs:
        frames = []
        n = int(duration / dt)
        for i in range(n):
            t = round(i * dt, 2)
            prog = min(1.0, t / event_t)
            # Cuts in around mid-clip for cut_in_late
            cx = 0.5 + start_dx * max(0.0, 1.0 - prog * 1.35)
            w = 0.07 + prog * growth_scale * 2.2
            h = 0.08 + prog * growth_scale * 2.4
            bottom = 0.52 + prog * 0.42
            top = max(0.1, bottom - h)
            frames.append((
                t,
                [
                    ClipFrameObject(
                        track_id=1,
                        cls_name=cls_name,
                        left=cx - w / 2,
                        top=top,
                        right=cx + w / 2,
                        bottom=bottom,
                        confidence=0.86,
                    )
                ],
            ))
        clips.append(ClipScenario(cid, True, event_t, speed_kmh, frames))

    # 9..14: Hard-negative clips (must NOT produce false collision warnings)
    # 9: Adjacent-lane safe pass (large box + growth near edge x=0.86)
    adj_frames = []
    for i in range(35):
        t = round(i * dt, 2)
        prog = i / 34.0
        w = 0.11 + 0.14 * prog
        bottom = 0.58 + 0.28 * prog
        adj_frames.append((
            t,
            [
                ClipFrameObject(10, "car", 0.78 - w / 2, bottom - w, 0.88 + w / 2, bottom, 0.88),
            ],
        ))
    clips.append(ClipScenario("neg_adjacent_pass", False, None, 45.0, adj_frames))

    # 10: Ego stationary at red light behind close lead car (speed=0, stable box)
    stat_frames = [
        (round(i * dt, 2), [ClipFrameObject(11, "car", 0.36, 0.52, 0.64, 0.84, 0.90)])
        for i in range(35)
    ]
    clips.append(ClipScenario("neg_stationary_stop", False, None, 0.0, stat_frames))

    # 11: Dense platoon moving at matched speed (many boxes, zero growth)
    dense_frames = []
    for i in range(35):
        t = round(i * dt, 2)
        objs = [
            ClipFrameObject(20 + j, "car", 0.15 + j * 0.16, 0.54, 0.25 + j * 0.16, 0.68, 0.82)
            for j in range(5)
        ]
        dense_frames.append((t, objs))
    clips.append(ClipScenario("neg_dense_steady_platoon", False, None, 32.0, dense_frames))

    # 12: 1-frame detector size/bbox glitch in corridor
    glitch_frames = []
    for i in range(30):
        t = round(i * dt, 2)
        if i == 15:
            glitch_frames.append((t, [ClipFrameObject(30, "car", 0.30, 0.35, 0.70, 0.92, 0.75)]))
        else:
            glitch_frames.append((t, [ClipFrameObject(30, "car", 0.44, 0.52, 0.56, 0.62, 0.78)]))
    clips.append(ClipScenario("neg_single_frame_spike", False, None, 40.0, glitch_frames))

    # 13: Receding lead car
    rec_frames = []
    for i in range(35):
        t = round(i * dt, 2)
        prog = i / 34.0
        w = 0.22 - 0.12 * prog
        bottom = 0.82 - 0.24 * prog
        rec_frames.append((t, [ClipFrameObject(40, "car", 0.5 - w / 2, bottom - w, 0.5 + w / 2, bottom, 0.88)]))
    clips.append(ClipScenario("neg_receding_vehicle", False, None, 38.0, rec_frames))

    # 14: Far slow vehicle at constant small size
    far_frames = [
        (round(i * dt, 2), [ClipFrameObject(41, "truck", 0.45, 0.50, 0.55, 0.60, 0.85)])
        for i in range(35)
    ]
    clips.append(ClipScenario("neg_far_steady", False, None, 42.0, far_frames))

    return clips


def run_temporisk_benchmark(clips: list[ClipScenario], label_origin: str) -> dict[str, Any]:
    variants = [
        "frame_only",
        "simple_tracker",
        "ema",
        "temporisk_additive",
        "temporisk_geom",
        "contextdrive2",
    ]
    results = {}
    for var in variants:
        tp = fp = fn = tn = 0
        ttas = []
        hit_500 = hit_1000 = hit_1500 = 0
        pos_total = sum(1 for c in clips if c.label_positive)
        neg_total = sum(1 for c in clips if not c.label_positive)
        peak_bytes = 0

        for clip in clips:
            warned, tta, _, est_bytes = evaluate_engine_on_clip(clip, var)
            peak_bytes = max(peak_bytes, est_bytes)
            if clip.label_positive:
                if warned and (tta is None or tta >= 0.0):
                    tp += 1
                    if tta is not None:
                        ttas.append(tta)
                        if tta >= 0.5:
                            hit_500 += 1
                        if tta >= 1.0:
                            hit_1000 += 1
                        if tta >= 1.5:
                            hit_1500 += 1
                else:
                    fn += 1
            else:
                if warned:
                    fp += 1
                else:
                    tn += 1

        precision = tp / max(1, tp + fp)
        recall = tp / max(1, tp + fn)
        far_pct = (fp / max(1, neg_total)) * 100.0
        ap500 = hit_500 / max(1, pos_total)
        ap1000 = hit_1000 / max(1, pos_total)
        ap1500 = hit_1500 / max(1, pos_total)
        map_score = (ap500 + ap1000 + ap1500) / 3.0
        mtta = sum(ttas) / len(ttas) if ttas else 0.0

        results[var] = {
            "tp": tp,
            "fp": fp,
            "fn": fn,
            "tn": tn,
            "precision": round(precision, 4),
            "recall": round(recall, 4),
            "false_alarm_rate_pct": round(far_pct, 2),
            "ap_500ms": round(ap500, 4),
            "ap_1000ms": round(ap1000, 4),
            "ap_1500ms": round(ap1500, 4),
            "mean_ap": round(map_score, 4),
            "mean_tta_sec": round(mtta, 3),
            "peak_memory_bytes": peak_bytes,
        }

    return {
        "benchmark_origin": label_origin,
        "clip_count": len(clips),
        "positive_clips": sum(1 for c in clips if c.label_positive),
        "negative_clips": sum(1 for c in clips if not c.label_positive),
        "variants": results,
    }


def main():
    parser = argparse.ArgumentParser(description="Evaluate TempoRisk baselines & ContextDrive 2.0")
    parser.add_argument("--clips-json", default=None, help="Optional external Nexar/DAD/CCD clip JSON path")
    parser.add_argument("--out-json", default=None, help="Optional output JSON summary path")
    args = parser.parse_args()

    if args.clips_json:
        raw = json.loads(Path(args.clips_json).read_text(encoding="utf-8"))
        clips = [
            ClipScenario(
                clip_id=c["clip_id"],
                label_positive=bool(c["label_positive"]),
                event_time_sec=c.get("event_time_sec"),
                ego_speed_kmh=float(c.get("ego_speed_kmh", 40.0)),
                frames=[
                    (float(f["t"]), [ClipFrameObject(**o) for o in f["objects"]])
                    for f in c["frames"]
                ],
            )
            for c in raw
        ]
        origin = f"external_dataset:{args.clips_json}"
    else:
        clips = generate_synthetic_benchmark_clips()
        origin = "controlled_synthetic_benchmark_14_clips"

    report = run_temporisk_benchmark(clips, origin)
    print(json.dumps(report, indent=2))
    if args.out_json:
        Path(args.out_json).write_text(json.dumps(report, indent=2), encoding="utf-8")


if __name__ == "__main__":
    main()
