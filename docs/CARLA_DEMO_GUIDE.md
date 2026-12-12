# ContextDrive 2.0 Live & CARLA 0.9.16 Demo Guide

## 1. USB & Telemetry Connection Setup

Preserve the proven ContextDrive 2.0 transport architecture:
- **Video Stream (CARLA / Replay -> Phone)**: TCP binary protocol (`CDVF` v1, 14-byte header) over USB-C ADB reverse/forward on port **`8088`**.
- **Telemetry Stream (CARLA / Replay -> Phone)**: HTTP JSON POST on port **`8080`** (`/telemetry`) over Wi-Fi (or local hotspot).

```powershell
# 1. Confirm phone USB connection and forward CARLA virtual camera port
adb devices
adb forward tcp:8088 tcp:8088
adb reverse tcp:8088 tcp:8088

# 2. Launch CARLA Manual Driving Rig with IMU + GNSS + Collision sensors attached
cd c:\Users\chris\Documents\projects\ContextDrive\carla
py -3.12 -u manual_driving_rig.py --stream --phone <PHONE_IP> --stream-video --video-port 8088
```

On the phone:
1. Open the **Settings (bug icon)** sheet -> turn **ON** `CARLA Demo Mode` and `CARLA Virtual Camera (USB)`.
2. Switch the top-right AppBar badge from **`PHONE`** to **`CARLA`**.

## 2. Running All Automated CARLA Scenarios (`carla_scenarios.py`)

List every available scenario:

```powershell
py -3.12 carla_scenarios.py --list-scenarios
```

### TempoRisk 12 Traffic & VRU Scenarios
```powershell
py -3.12 -u carla_scenarios.py --scenario car_approach --stream --phone <PHONE_IP> --stream-video
py -3.12 -u carla_scenarios.py --scenario truck_approach --stream --phone <PHONE_IP> --stream-video
py -3.12 -u carla_scenarios.py --scenario pedestrian_crossing --stream --phone <PHONE_IP> --stream-video
py -3.12 -u carla_scenarios.py --scenario cut_in --stream --phone <PHONE_IP> --stream-video
py -3.12 -u carla_scenarios.py --scenario sudden_braking --stream --phone <PHONE_IP> --stream-video
py -3.12 -u carla_scenarios.py --scenario adjacent_safe_pass --stream --phone <PHONE_IP> --stream-video
```

### Environmental & Night Scenarios
```powershell
py -3.12 -u carla_scenarios.py --scenario weather_heavy_rain --stream --phone <PHONE_IP> --stream-video
py -3.12 -u carla_scenarios.py --scenario weather_fog --stream --phone <PHONE_IP> --stream-video
py -3.12 -u carla_scenarios.py --scenario weather_night --stream --phone <PHONE_IP> --stream-video
```

### Road-Surface Props & Physical Bump Scenarios
```powershell
py -3.12 -u carla_scenarios.py --scenario speed_breaker_bump --stream --phone <PHONE_IP> --stream-video
py -3.12 -u carla_scenarios.py --scenario road_pothole_prop --stream --phone <PHONE_IP> --stream-video
```

## 3. Real-Road Video Replay Mode (`replay_road_video.py`)

To demonstrate genuine on-device **RoadGuard 5-class inference** (`Pothole`, `Speed Breaker`, `Longitudinal/Transverse/Alligator Crack`) indoor on real-world road footage:

```powershell
adb forward tcp:8088 tcp:8088
py -3.12 -u replay_road_video.py --source path\to\real_road_video.mp4 --phone <PHONE_IP> --fps 12 --loop
```

In the app:
- Switch perception toggle to **`CARLA`** (receives `:8088` `CDVF` stream; telemetry sets `sessionSource = "replay"`).
- Real YOLO26n + RoadGuard INT8 TFLite execute directly on the phone on every streamed frame—never simulated boxes!

## 4. Physical Smartphone Road / Walk / Table Evaluation

1. Keep toggle on **`PHONE`** and mount the device in a fixed cradle or hold steady.
2. Open **Dashboard** tab -> tap **Calibrate Mount** while stationary for ~1.5 seconds until state turns `Gravity Calibrated` (driving straight completes `Calibrated (Full)`).
3. Switch between **Baseline A**, **Baseline B**, and **ContextDrive 2.0** in **Diagnostics** or **Settings** to compare scores live.
4. Open **Road Map** tab -> inspect hazard markers, observed coverage breadcrumbs, heatmap circles, and tap **Compare Routes** to contrast OSRM or CARLA topology alternatives.
5. Open **History** tab -> tap **Export CSV** / **Export JSON** to export persisted SQLite hazard & session logs.

## 5. Python 3.12 Environment Setup & Streamer Verification

CARLA `0.9.16` in this setup runs on **Python 3.12** (`carla/requirements.txt`). For video replay without CARLA installed, install `carla/requirements-replay.txt`.

```powershell
cd c:\Users\chris\Documents\projects\ContextDrive\carla

# Verify Python 3.12, CARLA 0.9.16, OpenCV, Pygame, and local modules
py -3.12 validate_env.py

# Run CARLA telemetry, stream transport, and 1-slot mailbox streamer tests
py -3.12 -m unittest discover -s . -p "test_*.py" -v
```

`manual_driving_rig.py` defaults to `--video-profile carla-perf` (`480x360 @ 12 FPS`, JPEG quality `60`). Pass `--video-profile high-quality` (or explicit `--video-res`, `--video-fps`, `--video-quality`) when higher resolution is desired.
