"""Real-road video and frame sequence replay streamer for ContextDrive 2.0.

Streams `.mp4`/`.avi` video files or ordered `.jpg`/`.png` image directories
over ContextDrive's existing USB/ADB video stream (`:8088` CDVF binary protocol)
and optional HTTP telemetry (`:8080`, marked `sessionSource: "replay"`), enabling
authentic mobile inference evaluation on real-road potholes, speed breakers, and
traffic clips without modifying the Flutter detector pipeline.
"""

import argparse
import glob
import os
import socket
import time
import uuid

from motion_math import build_telemetry_payload, pack_cdvf_packet


def iter_video_or_image_frames(source_path: str):
    """Yield `(width, height, jpeg_bytes)` for a video file or image folder."""
    import cv2

    if os.path.isdir(source_path):
        paths = []
        for ext in ("*.jpg", "*.jpeg", "*.png", "*.bmp"):
            paths.extend(glob.glob(os.path.join(source_path, ext)))
        for img_path in sorted(paths):
            img = cv2.imread(img_path)
            if img is None:
                continue
            h, w = img.shape[:2]
            ok, enc = cv2.imencode(".jpg", img, [int(cv2.IMWRITE_JPEG_QUALITY), 80])
            if ok:
                yield w, h, bytes(enc)
    elif os.path.isfile(source_path):
        cap = cv2.VideoCapture(source_path)
        if not cap.isOpened():
            raise RuntimeError(f"Unable to open video source: {source_path}")
        try:
            while True:
                ret, frame = cap.read()
                if not ret:
                    break
                h, w = frame.shape[:2]
                ok, enc = cv2.imencode(".jpg", frame, [int(cv2.IMWRITE_JPEG_QUALITY), 80])
                if ok:
                    yield w, h, bytes(enc)
        finally:
            cap.release()
    else:
        raise FileNotFoundError(f"Replay source does not exist: {source_path}")


def replay_stream(
    *,
    source_path: str,
    video_host: str = "127.0.0.1",
    video_port: int = 8088,
    telemetry_url: str | None = None,
    fps: float = 12.0,
    speed_kmh: float = 35.0,
    loop: bool = False,
) -> int:
    import requests

    run_id = f"replay_{int(time.time())}_{uuid.uuid4().hex[:6]}"
    interval = 1.0 / max(1.0, fps)
    seq = 0

    sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    sock.settimeout(4.0)
    sock.connect((video_host, video_port))
    sock.settimeout(None)
    print(f"[REPLAY] Connected to ContextDrive stream -> {video_host}:{video_port} (runId={run_id})")

    try:
        while True:
            sent_this_pass = 0
            for width, height, jpeg_bytes in iter_video_or_image_frames(source_path):
                t0 = time.time()
                seq += 1
                sent_this_pass += 1
                sim_time = seq * interval

                packet = pack_cdvf_packet(
                    {
                        "protocolVersion": 1,
                        "scenarioRunId": run_id,
                        "sequenceNumber": seq,
                        "simulationTime": round(sim_time, 3),
                        "simulationFrame": seq,
                        "width": int(width),
                        "height": int(height),
                        "format": "jpeg",
                    },
                    jpeg_bytes,
                )
                sock.sendall(packet)

                if telemetry_url:
                    payload = build_telemetry_payload(
                        scenario_run_id=run_id,
                        sequence_number=seq,
                        sim_time=sim_time,
                        sim_frame=seq,
                        speed_kmh=speed_kmh,
                        latitude=12.9716,
                        longitude=77.5946,
                        accel=(0.0, 0.0, 9.81),
                        longitudinal_accel=0.0,
                        scenario_id="REAL_ROAD_REPLAY",
                        gps_accuracy_m=5.0,
                        session_source="replay",
                    )
                    try:
                        requests.post(telemetry_url, json=payload, timeout=0.08)
                    except Exception:
                        pass

                dt = time.time() - t0
                if dt < interval:
                    time.sleep(interval - dt)

            if not loop or sent_this_pass == 0:
                break
    finally:
        sock.close()
    print(f"[REPLAY] Completed ({seq} frames streamed).")
    return seq


def main():
    parser = argparse.ArgumentParser(description="ContextDrive 2.0 Real-Road Video Replay Streamer")
    parser.add_argument("--source", required=True, help="Path to .mp4/.avi video or folder of .jpg/.png frames")
    parser.add_argument("--video-host", default="127.0.0.1")
    parser.add_argument("--video-port", type=int, default=8088)
    parser.add_argument("--phone", default=None, help="Optional phone IP for HTTP telemetry :8080")
    parser.add_argument("--stream-port", type=int, default=8080)
    parser.add_argument("--fps", type=float, default=12.0)
    parser.add_argument("--speed-kmh", type=float, default=35.0)
    parser.add_argument("--loop", action="store_true")
    args = parser.parse_args()

    telemetry_url = f"http://{args.phone}:{args.stream_port}/telemetry" if args.phone else None
    replay_stream(
        source_path=args.source,
        video_host=args.video_host,
        video_port=args.video_port,
        telemetry_url=telemetry_url,
        fps=args.fps,
        speed_kmh=args.speed_kmh,
        loop=args.loop,
    )


if __name__ == "__main__":
    main()
