"""
ContextDrive — CARLA Manual Driving Rig
=======================================
Rock-solid, crash-resilient manual driving rig for CARLA 0.9.16.

Stability safeguards implemented:
- Capped sensor capture rate (30 FPS) via `sensor_tick` to avoid GPU memory exhaustion.
- Rigid camera attachment (no PhysX SpringArm calculation crashes).
- Pure default vehicle physics (no PhysX sweep-wheel mutation).
- Automatic Sync/Async mode detection and recovery.
- Throttled spectator positioning to avoid RPC queue congestion.
- Thread-safe Pygame frame blitting with GIL protection.
- On-screen telemetry HUD with window focus detection.
"""

import sys
import time
import math
import argparse
import weakref
import threading
import uuid
import socket
import struct
import queue
import json

from motion_math import build_telemetry_payload, signed_longitudinal_acceleration
from carla_sensors import CarlaSensorSuite

import os
import glob

try:
    import carla
except ImportError:
    # Auto-detect CARLA PythonAPI in standard user locations
    candidate_dirs = [
        r"C:\Users\chris\Downloads\Compressed\CARLA_0.9.16\PythonAPI\carla\dist",
        r"C:\Users\chris\Downloads\CARLA_0.9.16\PythonAPI\carla\dist",
        r"C:\carla\PythonAPI\carla\dist",
    ]
    for c_dir in candidate_dirs:
        if os.path.isdir(c_dir):
            for pattern in [f"*cp{sys.version_info.major}{sys.version_info.minor}*.whl", f"*{sys.version_info.major}.{sys.version_info.minor}*.egg", "*.egg", "*.whl"]:
                for match in glob.glob(os.path.join(c_dir, pattern)):
                    if match not in sys.path:
                        sys.path.append(match)
            parent_dir = os.path.dirname(c_dir)
            if parent_dir not in sys.path:
                sys.path.append(parent_dir)
    try:
        import carla
    except ImportError:
        pass

if 'carla' not in sys.modules:
    print(f"\n[ERROR] Python {sys.version.split()[0]} cannot find the 'carla' package.")
    print("If you created a virtual environment earlier, activate it:")
    print("   conda activate carla   (or your venv)")
    print("Or install the CARLA wheel into this Python environment:")
    print(r"   pip install C:\Users\chris\Downloads\Compressed\CARLA_0.9.16\PythonAPI\carla\dist\carla-0.9.16-cp310-cp310-win_amd64.whl")
    print(r"   (Choose the .whl matching your python version in that dist folder)")
    sys.exit(1)

try:
    import pygame
    from pygame.locals import (
        K_w, K_a, K_s, K_d, K_UP, K_DOWN, K_LEFT, K_RIGHT,
        K_SPACE, K_ESCAPE, K_r, K_v, K_TAB, K_f, K_BACKSPACE
    )
except ImportError:
    raise ImportError("Pygame module not found. Run: pip install pygame")

try:
    import numpy as np
except ImportError:
    raise ImportError("NumPy module not found. Run: pip install numpy")

# ── Window & Sensor Settings ──
VIEW_WIDTH = 1280
VIEW_HEIGHT = 720  # Crisp 720p HD 16:9 widescreen view
VIEW_FOV = 90
SENSOR_FPS = 30  # Cap sensor rendering to 30 FPS to prevent GPU buffer exhaustion


def get_or_spawn_ego_vehicle(world):
    """Cleanly spawn a fresh ego vehicle or reset an existing one."""
    print("[STEP] Cleaning up any stale ego vehicles from prior sessions...")
    existing_heroes = [v for v in world.get_actors().filter('vehicle.*') 
                       if v.attributes.get('role_name') in ['hero', 'ego_vehicle']]
    for old_v in existing_heroes:
        try:
            print(f"[CLEANUP] Removing stale vehicle (Actor ID: {old_v.id})...")
            old_v.destroy()
        except Exception:
            pass

    print("[STEP] Spawning fresh ego vehicle...")
    bp_library = world.get_blueprint_library()
    model3_bps = bp_library.filter('vehicle.tesla.model3')
    if model3_bps:
        bp = model3_bps[0]
    else:
        bp = bp_library.filter('vehicle.*')[0]

    bp.set_attribute('role_name', 'hero')
    if bp.has_attribute('color'):
        bp.set_attribute('color', '30,144,255')

    spawn_points = world.get_map().get_spawn_points()
    if not spawn_points:
        print("[ERROR] Map has no spawn points available.")
        sys.exit(1)

    vehicle = None
    for sp in spawn_points:
        # Elevate by 0.5m so tires do not clip into road ground collision mesh
        elevated_sp = carla.Transform(
            carla.Location(x=sp.location.x, y=sp.location.y, z=sp.location.z + 0.5),
            sp.rotation
        )
        vehicle = world.try_spawn_actor(bp, elevated_sp)
        if vehicle is not None:
            print(f"[OK] Spawned fresh Ego Vehicle: {vehicle.type_id} (Actor ID: {vehicle.id})")
            break

    if vehicle is None:
        print("[ERROR] Failed to spawn vehicle across available spawn points.")
        sys.exit(1)

    # Explicitly activate physics and deactivate autopilot
    vehicle.set_simulate_physics(True)
    vehicle.set_autopilot(False)

    # Initialize transmission in forward drive with handbrake disengaged
    init_control = carla.VehicleControl()
    init_control.hand_brake = False
    init_control.brake = 0.0
    init_control.throttle = 0.0
    init_control.reverse = False
    init_control.manual_gear_shift = False
    vehicle.apply_control(init_control)

    return vehicle, True


class CameraManager:
    """
    Manages camera sensors with thread-safe surface delivery and Rigid attachment.
    Supports switching between Chase Cam and Dashboard Cam.
    """
    def __init__(self, vehicle, world, width, height, fov):
        self.sensor = None
        self.surface = None
        self._lock = threading.Lock()
        self._vehicle = vehicle
        self._world = world
        self.width = width
        self.height = height
        self.fov = fov
        self.transform_index = 0

        # Rigid attachments prevent PhysX SpringArm calculation conflicts
        self.transforms = [
            (
                "1st-Person Dashboard View",
                carla.Transform(carla.Location(x=1.2, y=0.0, z=1.3), carla.Rotation(pitch=-4.0)),
                carla.AttachmentType.Rigid
            ),
            (
                "Driver POV (Behind Wheel)",
                carla.Transform(carla.Location(x=0.4, y=-0.4, z=1.3), carla.Rotation(pitch=-4.0)),
                carla.AttachmentType.Rigid
            ),
            (
                "3rd-Person Chase View",
                carla.Transform(carla.Location(x=-5.5, y=0.0, z=2.8), carla.Rotation(pitch=-15.0)),
                carla.AttachmentType.Rigid
            ),
        ]
        self._setup_sensor()

    @property
    def current_view_name(self):
        return self.transforms[self.transform_index][0]

    def _setup_sensor(self):
        if self.sensor is not None:
            try:
                self.sensor.stop()
                self.sensor.destroy()
            except Exception:
                pass
            self.sensor = None

        cam_bp = self._world.get_blueprint_library().find('sensor.camera.rgb')
        cam_bp.set_attribute('image_size_x', str(self.width))
        cam_bp.set_attribute('image_size_y', str(self.height))
        cam_bp.set_attribute('fov', str(self.fov))
        # Cap sensor frame rate to prevent GPU memory saturation
        cam_bp.set_attribute('sensor_tick', str(1.0 / SENSOR_FPS))

        name, transform, attach_type = self.transforms[self.transform_index]
        self.sensor = self._world.spawn_actor(
            cam_bp,
            transform,
            attach_to=self._vehicle,
            attachment_type=attach_type
        )
        print(f"[OK] Camera attached: {name} (Sensor ID: {self.sensor.id})")

        weak_self = weakref.ref(self)
        self.sensor.listen(lambda image: CameraManager._parse_image(weak_self, image))

    def toggle_view(self):
        self.transform_index = (self.transform_index + 1) % len(self.transforms)
        self._setup_sensor()
        print(f"[INFO] Camera view switched to: {self.current_view_name}")

    @staticmethod
    def _parse_image(weak_self, image):
        self = weak_self()
        if not self:
            return
        image.convert(carla.ColorConverter.Raw)
        array = np.frombuffer(image.raw_data, dtype=np.dtype("uint8"))
        array = np.reshape(array, (image.height, image.width, 4))
        array = array[:, :, :3]
        array = array[:, :, ::-1]
        surf = pygame.surfarray.make_surface(array.swapaxes(0, 1))
        with self._lock:
            self.surface = surf

    def render(self, display):
        with self._lock:
            if self.surface is not None:
                display.blit(self.surface, (0, 0))

    def destroy(self):
        if self.sensor is not None:
            try:
                self.sensor.stop()
                self.sensor.destroy()
            except Exception:
                pass
            self.sensor = None
            print("[OK] Camera destroyed.")


def ensure_adb_forward(port=8088):
    """
    Ensures ADB forward tcp:<port> tcp:<port> is active for USB video streaming.
    PC Host connects to 127.0.0.1:<port>, which ADB forwards to Android Phone:<port>.
    """
    import shutil
    import subprocess
    adb_path = shutil.which("adb")
    if not adb_path:
        for candidate in [
            r"C:\Users\chris\AppData\Local\Android\Sdk\platform-tools\adb.exe",
            os.path.expanduser(r"~\AppData\Local\Android\Sdk\platform-tools\adb.exe"),
        ]:
            if os.path.isfile(candidate):
                adb_path = candidate
                break
    if adb_path:
        try:
            res = subprocess.run(
                [adb_path, "forward", f"tcp:{port}", f"tcp:{port}"],
                capture_output=True, text=True, timeout=3.0
            )
            if res.returncode == 0:
                print(f"[ADB] Forward confirmed: host:{port} -> device:{port}")
                return True
            else:
                err = res.stderr.strip() if res.stderr else res.stdout.strip()
                print(f"[ADB NOTICE] 'adb forward tcp:{port} tcp:{port}' returned: {err}")
        except Exception as e:
            print(f"[ADB NOTICE] Could not execute adb: {e}")
    return False


class VirtualCameraStreamer:
    """
    Captures forward-facing road video from a dedicated CARLA RGB sensor
    and streams compressed JPEG frames over USB-C (via ADB port forwarding)
    to the ContextDrive phone app using a non-accumulating 1-slot latest-frame
    mailbox. JPEG encoding runs on the sender worker thread so CARLA's sensor
    callback never blocks on OpenCV compression.
    """

    PROFILES = {
        'carla-perf': {'width': 480, 'height': 360, 'fps': 12, 'quality': 60},
        'high-quality': {'width': 640, 'height': 480, 'fps': 15, 'quality': 75},
    }

    def __init__(self, ego_vehicle, world, run_id, host='127.0.0.1', port=8088, fps=12, quality=60, width=480, height=360, attach_sensor=True):
        self.ego_vehicle = ego_vehicle
        self.world = world
        self.run_id = run_id
        self.host = host
        self.port = port
        self.fps = fps
        self.quality = quality
        self.width = width
        self.height = height
        self.active = True
        self.sensor = None
        self.seq_counter = 0
        self._frame_lock = threading.Condition()
        self._latest_item = None
        self.frames_dropped = 0
        self.frames_superseded = 0
        self.frames_sent = 0
        self.thread = None

        if self.host in ('127.0.0.1', 'localhost'):
            ensure_adb_forward(self.port)

        if attach_sensor:
            self._setup_sensor()
            self.thread = threading.Thread(target=self._worker, daemon=True)
            self.thread.start()

    def _setup_sensor(self):
        try:
            import cv2
        except ImportError:
            print("[ERROR] OpenCV (cv2) is required for virtual camera streaming: pip install opencv-python")
            self.active = False
            return

        cam_bp = self.world.get_blueprint_library().find('sensor.camera.rgb')
        cam_bp.set_attribute('image_size_x', str(self.width))
        cam_bp.set_attribute('image_size_y', str(self.height))
        cam_bp.set_attribute('fov', '90')
        cam_bp.set_attribute('sensor_tick', str(1.0 / self.fps))

        # Mount at hood/windshield forward view (ideal for on-device YOLO perception)
        transform = carla.Transform(
            carla.Location(x=1.6, y=0.0, z=1.3),
            carla.Rotation(pitch=-2.0)
        )
        self.sensor = self.world.spawn_actor(
            cam_bp,
            transform,
            attach_to=self.ego_vehicle,
            attachment_type=carla.AttachmentType.Rigid
        )
        print(f"[OK] Virtual Camera Sensor attached (ID: {self.sensor.id}, {self.width}x{self.height} @ {self.fps} FPS, JPEG quality: {self.quality})")

        weak_self = weakref.ref(self)
        self.sensor.listen(lambda img: VirtualCameraStreamer._on_frame(weak_self, img))

    @staticmethod
    def _on_frame(weak_self, image):
        self = weak_self()
        if not self or not self.active:
            return
        try:
            # Copy only raw BGRA bytes in CARLA callback; JPEG encode in _worker.
            self.enqueue_raw_frame(
                sim_time=image.timestamp,
                sim_frame=int(image.frame),
                width=image.width,
                height=image.height,
                raw_bgra=bytes(image.raw_data),
            )
        except Exception:
            pass

    def enqueue_raw_frame(self, *, sim_time, sim_frame, width, height, raw_bgra):
        """Stores the newest raw BGRA frame in a 1-slot mailbox without blocking CARLA."""
        with self._frame_lock:
            self.seq_counter += 1
            if self._latest_item is not None:
                self.frames_dropped += 1
                self.frames_superseded += 1
            self._latest_item = (
                'raw',
                self.seq_counter,
                sim_time,
                int(sim_frame),
                width,
                height,
                raw_bgra,
            )
            self._frame_lock.notify()

    def enqueue_latest_frame(self, *, sim_time, sim_frame, width, height, jpeg_bytes):
        """Stores only the newest encoded frame, overwriting any unconsumed slot."""
        with self._frame_lock:
            self.seq_counter += 1
            if self._latest_item is not None:
                self.frames_dropped += 1
                self.frames_superseded += 1
            self._latest_item = (
                'jpeg',
                self.seq_counter,
                sim_time,
                int(sim_frame),
                width,
                height,
                jpeg_bytes,
            )
            self._frame_lock.notify()

    def take_latest_frame(self, timeout=0.2):
        """Waits briefly for the newest available frame, encoding raw BGRA if needed."""
        with self._frame_lock:
            if self._latest_item is None and self.active:
                self._frame_lock.wait(timeout=timeout)
            item = self._latest_item
            self._latest_item = None
        if item is None:
            return None
        kind, seq, sim_time, sim_frame, width, height, payload = item
        if kind == 'jpeg':
            return (seq, sim_time, sim_frame, width, height, payload)
        try:
            import cv2
            raw = np.frombuffer(payload, dtype=np.uint8)
            bgr = np.reshape(raw, (height, width, 4))[:, :, :3]
            ok, encoded = cv2.imencode('.jpg', bgr, [cv2.IMWRITE_JPEG_QUALITY, self.quality])
            if not ok:
                self.frames_dropped += 1
                return None
            return (seq, sim_time, sim_frame, width, height, encoded.tobytes())
        except Exception:
            self.frames_dropped += 1
            return None

    def build_packet(self, item):
        seq, sim_time, sim_frame, width, height, jpeg_bytes = item
        meta = {
            "protocolVersion": 1,
            "scenarioRunId": self.run_id,
            "sequenceNumber": seq,
            "simulationTime": round(sim_time, 3),
            "simulationFrame": int(sim_frame),
            "width": width,
            "height": height,
            "format": "jpeg"
        }
        meta_bytes = json.dumps(meta).encode('utf-8')
        # Header: CDVF (4B) + Version(2B) + meta_len(4B) + img_len(4B) = 14B
        header = struct.pack('>4sHII', b'CDVF', 1, len(meta_bytes), len(jpeg_bytes))
        return header + meta_bytes + jpeg_bytes

    def _worker(self):
        last_forward_check = 0.0
        while self.active:
            sock = None
            try:
                if self.host in ('127.0.0.1', 'localhost'):
                    now = time.time()
                    if now - last_forward_check > 5.0:
                        ensure_adb_forward(self.port)
                        last_forward_check = now

                sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
                sock.settimeout(2.0)
                sock.connect((self.host, self.port))
                sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
                sock.settimeout(1.0)
                print(f"[OK] Virtual Camera USB stream connected -> {self.host}:{self.port}")
                while self.active:
                    item = self.take_latest_frame(timeout=0.2)
                    if item is None:
                        continue
                    sock.sendall(self.build_packet(item))
                    self.frames_sent += 1
            except (socket.error, ConnectionRefusedError, BrokenPipeError, TimeoutError, OSError):
                if self.active:
                    time.sleep(0.5)
            finally:
                if sock:
                    try:
                        sock.close()
                    except Exception:
                        pass

    def destroy(self):
        with self._frame_lock:
            self.active = False
            self._latest_item = None
            self._frame_lock.notify_all()
        if self.sensor is not None:
            try:
                self.sensor.stop()
                self.sensor.destroy()
            except Exception:
                pass
            self.sensor = None
            print("[OK] Virtual Camera Sensor destroyed.")


def update_spectator_to_vehicle(spectator, vehicle, distance=10.0, height=5.0):
    """Safely positions the CARLA server's Spectator camera behind the vehicle."""
    try:
        t = vehicle.get_transform()
        yaw_rad = math.radians(t.rotation.yaw)
        spec_x = t.location.x - distance * math.cos(yaw_rad)
        spec_y = t.location.y - distance * math.sin(yaw_rad)
        spec_z = t.location.z + height
        spectator.set_transform(carla.Transform(
            carla.Location(x=spec_x, y=spec_y, z=spec_z),
            carla.Rotation(pitch=-15.0, yaw=t.rotation.yaw, roll=0.0)
        ))
    except Exception:
        pass


def draw_hud(display, font, speed_kmh, control, view_name, follow_spectator, is_focused):
    """Draws telemetry and status overlay onto the Pygame display."""
    overlay = pygame.Surface((display.get_width(), 85), pygame.SRCALPHA)
    overlay.fill((0, 0, 0, 160))
    display.blit(overlay, (0, 0))

    # Telemetry text
    gear_str = "R" if control.reverse else "D"
    speed_text = f"Speed: {speed_kmh:5.1f} km/h   |   Gear: [{gear_str}]   |   View: {view_name}"
    s_surf = font.render(speed_text, True, (0, 255, 200))
    display.blit(s_surf, (10, 8))

    ebrake_str = "ON" if control.hand_brake else "OFF"
    inputs_text = f"Throttle: {control.throttle * 100:3.0f}%   |   Brake: {control.brake * 100:3.0f}%   |   Steer: {control.steer:+4.2f}   |   E-Brake: {ebrake_str}"
    i_surf = font.render(inputs_text, True, (240, 240, 240))
    display.blit(i_surf, (10, 32))

    spec_str = "ON" if follow_spectator else "OFF"
    keys_text = f"W/S: Drive/Brake | A/D: Steer | Space: E-Brake | R: Rev | Bksp: Reset | Tab: View | Esc: Quit"
    k_surf = font.render(keys_text, True, (180, 180, 180))
    display.blit(k_surf, (10, 56))


def main():
    parser = argparse.ArgumentParser(description='ContextDrive Manual Driving Rig')
    parser.add_argument('--host', default='127.0.0.1', help='CARLA server IP (default: 127.0.0.1)')
    parser.add_argument('--port', type=int, default=2000, help='CARLA server Port (default: 2000)')
    parser.add_argument('--res', default='1280x720', help='Window resolution, e.g. 1280x720 or 1600x900 (default: 1280x720)')
    parser.add_argument('--stream', action='store_true', help='Stream driving telemetry live to ContextDrive app')
    parser.add_argument('--phone', default='192.168.43.1', help='Phone IP running ContextDrive app (default: 192.168.43.1)')
    parser.add_argument('--stream-port', type=int, default=8080, help='ContextDrive app port (default: 8080)')
    parser.add_argument('--scenario', default='MANUAL_CRUISE', help='Scenario identifier, e.g. HEAVY_RAIN, NIGHT_CRUISE (default: MANUAL_CRUISE)')
    parser.add_argument('--speed-limit', type=int, default=None, help='Scenario speed limit in km/h (default: None)')
    parser.add_argument('--rain', action='store_true', help='Apply heavy rain in simulator and telemetry')
    parser.add_argument('--night', action='store_true', help='Apply night lighting in simulator and telemetry')
    parser.add_argument('--visibility', default=None, help='Explicit visibility category, e.g. poor, adequate, clear (default: None)')
    parser.add_argument('--stream-video', action='store_true', help='Stream CARLA virtual camera frames to ContextDrive phone over USB')
    parser.add_argument('--video-profile', choices=['carla-perf', 'high-quality'], default='carla-perf', help='Virtual camera preset (carla-perf=480x360@12fps Q60, high-quality=640x480@15fps Q75)')
    parser.add_argument('--video-host', default=None, help='Target host IP for video stream (default: 127.0.0.1 via ADB forward)')
    parser.add_argument('--video-port', type=int, default=8088, help='ContextDrive phone camera stream port (default: 8088)')
    parser.add_argument('--video-fps', type=int, default=None, help='Override target frame rate for virtual camera stream')
    parser.add_argument('--video-quality', type=int, default=None, help='Override JPEG compression quality 1-100')
    parser.add_argument('--video-res', default=None, help='Override virtual camera resolution (e.g. 480x360 or 640x480)')
    args = parser.parse_args()

    try:
        width, height = [int(x) for x in args.res.lower().split('x')]
    except Exception:
        width, height = VIEW_WIDTH, VIEW_HEIGHT

    # ── Pygame Init ──
    print(f"[STEP] Initializing Pygame display ({width}x{height})...")
    pygame.init()
    pygame.font.init()
    display = pygame.display.set_mode(
        (width, height),
        pygame.HWSURFACE | pygame.DOUBLEBUF
    )
    pygame.display.set_caption(f"ContextDrive — Manual Driving Rig ({width}x{height})")
    font = pygame.font.Font(None, 24)
    display.fill((10, 10, 15))
    pygame.display.flip()

    # ── CARLA Connection ──
    print(f"[STEP] Connecting to CARLA at {args.host}:{args.port}...")
    client = carla.Client(args.host, args.port)
    client.set_timeout(10.0)
    world = client.get_world()

    # ── Apply Environmental Scenario Conditions if specified ──
    if args.rain or args.night:
        try:
            weather = world.get_weather()
            if args.rain:
                weather.precipitation = 80.0
                weather.precipitation_deposits = 70.0
                weather.wetness = 80.0
                weather.cloudiness = 90.0
            if args.night:
                weather.sun_altitude_angle = -30.0
            world.set_weather(weather)
            print(f"[OK] Applied simulation weather parameters (Rain={args.rain}, Night={args.night})")
        except Exception as e:
            print(f"[WARN] Failed to apply weather settings: {e}")

    # ── Ensure Asynchronous Mode ──
    settings = world.get_settings()
    if settings.synchronous_mode:
        print("[WARNING] CARLA server was in Synchronous Mode. Forcing Asynchronous Mode...")
        settings.synchronous_mode = False
        settings.fixed_delta_seconds = None
        world.apply_settings(settings)
        print("[OK] Asynchronous mode activated.")

    # ── Ego Vehicle ──
    ego_vehicle, spawned_by_us = get_or_spawn_ego_vehicle(world)
    camera_manager = None
    sensor_suite = None

    try:
        # ── Wait for first simulation tick so ego vehicle is fully initialized ──
        print("[STEP] Waiting for simulation tick...")
        world.wait_for_tick(seconds=5.0)

        # ── Position CARLA server Spectator to vehicle ──
        spectator = world.get_spectator()
        update_spectator_to_vehicle(spectator, ego_vehicle, distance=10.0, height=5.0)
        print("[OK] CARLA server spectator placed at vehicle.")

        # ── Camera ──
        print("[STEP] Attaching camera...")
        camera_manager = CameraManager(ego_vehicle, world, width, height, VIEW_FOV)

        # ── Shared Session Identity for Video & Telemetry ──
        scenario_run_id = f"run_{int(time.time())}_{uuid.uuid4().hex[:6]}"
        if args.stream or args.stream_video:
            print(f"[OK] Session Run ID: {scenario_run_id}")

        # ── Optional CARLA IMU / GNSS / Collision Sensor Suite ──
        sensor_suite = CarlaSensorSuite(ego_vehicle, world) if args.stream else None

        # ── Virtual Camera USB Streamer ──
        virtual_camera_streamer = None
        if args.stream_video:
            preset = VirtualCameraStreamer.PROFILES.get(
                args.video_profile,
                VirtualCameraStreamer.PROFILES['carla-perf'],
            )
            v_w, v_h = preset['width'], preset['height']
            if args.video_res:
                try:
                    v_w, v_h = [int(x) for x in args.video_res.lower().split('x')]
                except Exception:
                    pass
            v_fps = args.video_fps if args.video_fps is not None else preset['fps']
            v_qual = args.video_quality if args.video_quality is not None else preset['quality']
            v_host = args.video_host if args.video_host else '127.0.0.1'
            print(f"[STEP] Starting Virtual Camera streamer ({args.video_profile}) -> {v_host}:{args.video_port}...")
            virtual_camera_streamer = VirtualCameraStreamer(
                ego_vehicle, world, scenario_run_id,
                host=v_host,
                port=args.video_port, fps=v_fps, quality=v_qual,
                width=v_w, height=v_h
            )

        # ── Live Telemetry Streamer Thread (Optional) ──
        stream_active = [args.stream]
        if args.stream:
            import requests
            telemetry_url = f"http://{args.phone}:{args.stream_port}/telemetry"
            sequence_counter = [0]
            print(f"[OK] Live telemetry streamer active -> {telemetry_url}")

            def _stream_worker():
                carla_map = world.get_map()
                while stream_active[0]:
                    try:
                        if ego_vehicle and ego_vehicle.is_alive:
                            vel = ego_vehicle.get_velocity()
                            cur_speed = 3.6 * math.sqrt(vel.x**2 + vel.y**2 + vel.z**2)
                            accel = ego_vehicle.get_acceleration()
                            transform = ego_vehicle.get_transform()
                            loc = transform.location
                            # Project world acceleration onto actual direction of
                            # travel. This is signed: positive accelerates in the
                            # travel direction; negative decelerates. At very low
                            # speed the direction is unstable, so report null.
                            forward = transform.get_forward_vector()
                            longitudinal_accel = signed_longitudinal_acceleration(
                                (vel.x, vel.y, vel.z),
                                (forward.x, forward.y, forward.z),
                                (accel.x, accel.y, accel.z),
                            )
                            geo = carla_map.transform_to_geolocation(loc)

                            try:
                                snapshot = world.get_snapshot()
                                sim_time = snapshot.timestamp.elapsed_seconds
                                sim_frame = snapshot.timestamp.frame
                            except Exception:
                                sim_time = time.time()
                                sim_frame = sequence_counter[0]

                            sequence_counter[0] += 1
                            sensor_snap = sensor_suite.read_snapshot() if sensor_suite else {}
                            gnss_pos = sensor_snap.get("gnss")
                            lat = gnss_pos[0] if gnss_pos else geo.latitude
                            lon = gnss_pos[1] if gnss_pos else geo.longitude
                            heading_deg = float(transform.rotation.yaw) % 360.0
                            payload = build_telemetry_payload(
                                scenario_run_id=scenario_run_id,
                                sequence_number=sequence_counter[0],
                                sim_time=sim_time,
                                sim_frame=int(sim_frame),
                                speed_kmh=cur_speed,
                                latitude=lat,
                                longitude=lon,
                                accel=(accel.x, accel.y, accel.z),
                                longitudinal_accel=longitudinal_accel,
                                scenario_id=args.scenario,
                                is_raining=bool(args.rain),
                                speed_limit=args.speed_limit,
                                is_night=bool(args.night),
                                visibility_category=args.visibility,
                                gyro=sensor_snap.get("gyro"),
                                heading_deg=heading_deg,
                                gps_accuracy_m=2.5 if gnss_pos else 4.0,
                                collision_impulse=sensor_snap.get("collision_impulse"),
                                session_source="carla",
                            )
                            requests.post(telemetry_url, json=payload, timeout=0.1)
                    except Exception:
                        pass
                    time.sleep(0.1)

            t = threading.Thread(target=_stream_worker, daemon=True)
            t.start()

        print("\n=======================================================")
        print(" ContextDrive -- Manual Driving Rig Active")
        print("=======================================================")
        print(f" [SERVER]    {args.host}:{args.port}")
        print(f" [VEHICLE]   {ego_vehicle.type_id} (Actor ID: {ego_vehicle.id})")
        print(f" [VIEW]      {camera_manager.current_view_name}")
        print("=======================================================")
        print(" Controls:")
        print("   W / S       : Throttle / Brake")
        print("   A / D       : Steering (smooth self-centering)")
        print("   Space       : Handbrake")
        print("   R           : Toggle Reverse Gear")
        print("   Tab / V     : Toggle Camera (Dashboard -> Driver POV -> Chase Cam)")
        print("   F           : Toggle Spectator Window Tracking")
        print("   Esc         : Quit")
        print("=======================================================\n")

        clock = pygame.time.Clock()
        steer_cache = 0.0
        follow_spectator = True
        frame_count = 0

        # Persistent control object
        control = carla.VehicleControl()
        control.manual_gear_shift = False
        control.reverse = False
        control.hand_brake = False

        while True:
            clock.tick(60)
            frame_count += 1

            # ── Pygame Events ──
            should_quit = False
            for event in pygame.event.get():
                if event.type == pygame.QUIT:
                    should_quit = True
                elif event.type == pygame.KEYDOWN:
                    if event.key == K_ESCAPE:
                        should_quit = True
                    elif event.key == K_r:
                        control.reverse = not control.reverse
                        print(f"[INFO] Gear set to: {'REVERSE' if control.reverse else 'DRIVE'}")
                    elif event.key in [K_v, K_TAB]:
                        camera_manager.toggle_view()
                    elif event.key == K_f:
                        follow_spectator = not follow_spectator
                        print(f"[INFO] Spectator follow: {'ON' if follow_spectator else 'OFF'}")
                    elif event.key == K_BACKSPACE:
                        # Reset vehicle if stuck or collided
                        spawn_points = world.get_map().get_spawn_points()
                        if spawn_points:
                            sp = spawn_points[0]
                            elevated_sp = carla.Transform(
                                carla.Location(x=sp.location.x, y=sp.location.y, z=sp.location.z + 0.5),
                                sp.rotation
                            )
                            ego_vehicle.set_transform(elevated_sp)
                            ego_vehicle.set_target_velocity(carla.Vector3D(0, 0, 0))
                            ego_vehicle.set_target_angular_velocity(carla.Vector3D(0, 0, 0))
                            control.throttle = 0.0
                            control.brake = 0.0
                            control.hand_brake = False
                            steer_cache = 0.0
                            ego_vehicle.apply_control(control)
                            print("[OK] Reset vehicle to road spawn point!")
            if should_quit:
                break

            keys = pygame.key.get_pressed()

            # ── Process Driving Controls (direct, responsive, no lockouts) ──
            # Throttle
            if keys[K_w] or keys[K_UP]:
                control.throttle = min(control.throttle + 0.25, 1.0)
                control.brake = 0.0
                control.hand_brake = False
            else:
                control.throttle = 0.0

            # Brake
            if keys[K_s] or keys[K_DOWN]:
                control.brake = min(control.brake + 0.30, 1.0)
                control.throttle = 0.0
            else:
                control.brake = 0.0

            # Steering (smooth self-centering)
            steer_increment = 0.07
            if keys[K_a] or keys[K_LEFT]:
                if steer_cache > 0:
                    steer_cache = 0.0
                else:
                    steer_cache = max(-1.0, steer_cache - steer_increment)
            elif keys[K_d] or keys[K_RIGHT]:
                if steer_cache < 0:
                    steer_cache = 0.0
                else:
                    steer_cache = min(1.0, steer_cache + steer_increment)
            else:
                if steer_cache > 0:
                    steer_cache = max(0.0, steer_cache - 0.12)
                elif steer_cache < 0:
                    steer_cache = min(0.0, steer_cache + 0.12)

            control.steer = round(steer_cache, 2)
            control.hand_brake = bool(keys[K_SPACE])

            ego_vehicle.apply_control(control)

            # ── Smooth Spectator Tracking (15 Hz throttled to avoid GPU draw congestion) ──
            if follow_spectator and (frame_count % 4 == 0):
                update_spectator_to_vehicle(spectator, ego_vehicle, distance=10.0, height=4.5)

            # ── Speed calculation ──
            v = ego_vehicle.get_velocity()
            speed_kmh = 3.6 * math.sqrt(v.x**2 + v.y**2 + v.z**2)

            # ── Render Frame & HUD ──
            camera_manager.render(display)
            draw_hud(
                display, font, speed_kmh, control,
                camera_manager.current_view_name, follow_spectator, True
            )
            pygame.display.flip()

    except KeyboardInterrupt:
        print("\n[INFO] Stopped by user.")
    finally:
        print("\n[STEP] Cleaning up resources...")
        if args.stream:
            stream_active[0] = False
        if virtual_camera_streamer:
            virtual_camera_streamer.destroy()
        if sensor_suite:
            sensor_suite.destroy()
        if camera_manager:
            camera_manager.destroy()
        if spawned_by_us:
            try:
                if ego_vehicle.is_alive:
                    ego_vehicle.destroy()
                    print("[OK] Ego vehicle destroyed.")
            except Exception:
                pass
        else:
            print("[INFO] Ego vehicle left intact (reused).")

        try:
            s = world.get_settings()
            if s.synchronous_mode:
                s.synchronous_mode = False
                s.fixed_delta_seconds = None
                world.apply_settings(s)
        except Exception:
            pass

        pygame.quit()
        print("[OK] Cleanup complete. Rig closed cleanly.")


if __name__ == '__main__':
    main()
