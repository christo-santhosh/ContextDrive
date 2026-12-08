"""Pure, testable CARLA vehicle-motion and telemetry-contract helpers."""

import json
import math
import struct
from typing import Any, Optional


def signed_longitudinal_acceleration(
    velocity: tuple[float, float, float],
    forward: tuple[float, float, float],
    acceleration: tuple[float, float, float],
    minimum_speed_mps: float = 1.4,
) -> Optional[float]:
    """Return acceleration projected onto direction of travel in m/s².

    CARLA's forward vector is the vehicle-facing axis. Reverse travel flips
    that axis, so positive still means increasing speed in the actual travel
    direction. Near standstill the direction cannot be inferred reliably.
    """
    speed_mps = math.sqrt(sum(component * component for component in velocity))
    if speed_mps < minimum_speed_mps:
        return None
    forward_speed = sum(v * f for v, f in zip(velocity, forward))
    travel_sign = 1.0 if forward_speed >= 0 else -1.0
    return travel_sign * sum(a * f for a, f in zip(acceleration, forward))


def build_telemetry_payload(
    *,
    scenario_run_id: str,
    sequence_number: int,
    sim_time: float,
    sim_frame: int,
    speed_kmh: float,
    latitude: float,
    longitude: float,
    accel: tuple[float, float, float],
    longitudinal_accel: Optional[float],
    scenario_id: str,
    is_raining: bool = False,
    speed_limit: Optional[int] = None,
    is_night: bool = False,
    visibility_category: Optional[str] = None,
    gyro: Optional[tuple[float, float, float]] = None,
    heading_deg: Optional[float] = None,
    gps_accuracy_m: Optional[float] = None,
    collision_impulse: Optional[float] = None,
    session_source: str = "carla",
    is_erratic: Optional[bool] = None,
) -> dict[str, Any]:
    """Build v2/v3 telemetry JSON payload matching ContextDrive CarlaDemoService."""
    payload: dict[str, Any] = {
        "protocolVersion": 2,
        "scenarioRunId": scenario_run_id,
        "sequenceNumber": int(sequence_number),
        "simulationTime": round(float(sim_time), 3),
        "simulationFrame": int(sim_frame),
        "speed": round(float(speed_kmh), 2),
        "speedKmh": round(float(speed_kmh), 2),
        "latitude": round(float(latitude), 6),
        "longitude": round(float(longitude), 6),
        "accelX": round(float(accel[0]), 3),
        "accelY": round(float(accel[1]), 3),
        "accelZ": round(float(accel[2]), 3),
        "longitudinalAccelMps2": (
            round(float(longitudinal_accel), 3)
            if longitudinal_accel is not None
            else None
        ),
        "sessionSource": session_source,
        "scenarioContext": {
            "scenarioId": scenario_id,
            "isRaining": bool(is_raining),
            "speedLimit": speed_limit,
            "isNight": bool(is_night),
            "visibilityCategory": visibility_category,
        },
    }
    if gyro is not None:
        payload["gyroX"] = round(float(gyro[0]), 4)
        payload["gyroY"] = round(float(gyro[1]), 4)
        payload["gyroZ"] = round(float(gyro[2]), 4)
    if heading_deg is not None:
        payload["headingDeg"] = round(float(heading_deg) % 360.0, 2)
    if gps_accuracy_m is not None:
        payload["gpsAccuracyM"] = round(float(gps_accuracy_m), 2)
    if collision_impulse is not None:
        payload["collisionImpulse"] = round(float(collision_impulse), 3)
    if is_erratic is not None:
        payload["scenarioContext"]["isErratic"] = bool(is_erratic)
    return payload


def pack_cdvf_packet(meta: dict[str, Any], jpeg_bytes: bytes) -> bytes:
    """Pack a ContextDrive Video Frame ('CDVF' v1, 14-byte header) TCP packet."""
    meta_bytes = json.dumps(meta).encode("utf-8")
    header = struct.pack(">4sHII", b"CDVF", 1, len(meta_bytes), len(jpeg_bytes))
    return header + meta_bytes + jpeg_bytes

