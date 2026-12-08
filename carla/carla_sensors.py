"""Optional CARLA IMU, GNSS, and Collision sensor suite for ContextDrive 2.0 telemetry."""

import math
import threading
import time
from typing import Optional


class CarlaSensorSuite:
    """Attaches CARLA IMU, GNSS, and Collision sensors cleanly to an ego vehicle."""

    def __init__(self, ego_vehicle, world):
        self.ego_vehicle = ego_vehicle
        self.world = world
        self._lock = threading.Lock()
        self._sensors = []

        self._gyro: Optional[tuple[float, float, float]] = None
        self._imu_accel: Optional[tuple[float, float, float]] = None
        self._gnss: Optional[tuple[float, float]] = None
        self._last_collision_impulse: Optional[float] = None
        self._last_collision_time: float = 0.0

        self._attach_all()

    def _attach_all(self):
        try:
            import carla
        except ImportError:
            return

        bp_lib = self.world.get_blueprint_library()
        mount = carla.Transform(carla.Location(x=0.0, y=0.0, z=1.2))

        # 1. IMU sensor (accelerometer + gyroscope)
        try:
            imu_bp = bp_lib.find("sensor.other.imu")
            imu_bp.set_attribute("sensor_tick", "0.02")  # 50 Hz
            imu_sensor = self.world.spawn_actor(imu_bp, mount, attach_to=self.ego_vehicle)
            imu_sensor.listen(self._on_imu)
            self._sensors.append(imu_sensor)
        except Exception as e:
            print(f"[SENSOR WARN] Failed to attach sensor.other.imu: {e}")

        # 2. GNSS sensor
        try:
            gnss_bp = bp_lib.find("sensor.other.gnss")
            gnss_bp.set_attribute("sensor_tick", "0.1")
            gnss_sensor = self.world.spawn_actor(gnss_bp, mount, attach_to=self.ego_vehicle)
            gnss_sensor.listen(self._on_gnss)
            self._sensors.append(gnss_sensor)
        except Exception as e:
            print(f"[SENSOR WARN] Failed to attach sensor.other.gnss: {e}")

        # 3. Collision sensor
        try:
            col_bp = bp_lib.find("sensor.other.collision")
            col_sensor = self.world.spawn_actor(col_bp, carla.Transform(), attach_to=self.ego_vehicle)
            col_sensor.listen(self._on_collision)
            self._sensors.append(col_sensor)
        except Exception as e:
            print(f"[SENSOR WARN] Failed to attach sensor.other.collision: {e}")

    def _on_imu(self, data):
        try:
            with self._lock:
                self._gyro = (
                    float(data.gyroscope.x),
                    float(data.gyroscope.y),
                    float(data.gyroscope.z),
                )
                self._imu_accel = (
                    float(data.accelerometer.x),
                    float(data.accelerometer.y),
                    float(data.accelerometer.z),
                )
        except Exception:
            pass

    def _on_gnss(self, data):
        try:
            with self._lock:
                self._gnss = (float(data.latitude), float(data.longitude))
        except Exception:
            pass

    def _on_collision(self, event):
        try:
            imp = event.normal_impulse
            mag = math.sqrt(imp.x * imp.x + imp.y * imp.y + imp.z * imp.z)
            with self._lock:
                self._last_collision_impulse = mag
                self._last_collision_time = time.time()
        except Exception:
            pass

    def read_snapshot(self) -> dict:
        now = time.time()
        with self._lock:
            col_impulse = None
            if (
                self._last_collision_impulse is not None
                and (now - self._last_collision_time) <= 1.2
            ):
                col_impulse = self._last_collision_impulse
            return {
                "gyro": self._gyro,
                "imu_accel": self._imu_accel,
                "gnss": self._gnss,
                "collision_impulse": col_impulse,
            }

    def destroy(self):
        for sensor in self._sensors:
            try:
                sensor.stop()
                sensor.destroy()
            except Exception:
                pass
        self._sensors.clear()
