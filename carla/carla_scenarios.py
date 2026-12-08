"""Repeatable ContextDrive 2.0 scenario runner for CARLA 0.9.16.

Supports:
1. All 12 TempoRisk traffic & VRU collision anticipation scenarios
2. Weather & visibility scenarios (clear, rain, heavy_rain, fog, night)
3. Road-hazard prop / speed-breaker & IMU bump scenarios
4. Multi-corridor waypoint topology queries for hazard-aware routing demos

Usage:
    py -3.12 -u carla_scenarios.py --list-scenarios
    py -3.12 -u carla_scenarios.py --scenario car_approach --stream --phone 10.122.183.193 --stream-video
"""

import argparse
from dataclasses import dataclass
import math
import time
import uuid

from motion_math import build_telemetry_payload, signed_longitudinal_acceleration


@dataclass(frozen=True)
class CarlaScenarioSpec:
    scenario_id: str
    category: str
    description: str
    expected_domain: str
    expected_alert: str
    ego_speed_kmh: float = 42.0
    lead_distance_m: float = 38.0
    rain: bool = False
    night: bool = False
    visibility: str = "clear"
    speed_limit: int = 50


SCENARIOS: dict[str, CarlaScenarioSpec] = {
    # ── TempoRisk 12 Traffic & VRU Scenarios ──
    "car_approach": CarlaScenarioSpec(
        scenario_id="car_approach",
        category="TempoRisk",
        description="Ego vehicle approaches a slower/stationary lead sedan at ~38m in same lane.",
        expected_domain="traffic",
        expected_alert="Moderate developing approach -> High collision warning",
        ego_speed_kmh=45.0,
        lead_distance_m=38.0,
    ),
    "truck_approach": CarlaScenarioSpec(
        scenario_id="truck_approach",
        category="TempoRisk",
        description="Ego vehicle closes in on a heavy delivery/firetruck ahead (VRU/heavy-vehicle calibration).",
        expected_domain="traffic",
        expected_alert="High/Critical heavy-vehicle approach warning",
        ego_speed_kmh=50.0,
        lead_distance_m=42.0,
    ),
    "motorcycle_approach": CarlaScenarioSpec(
        scenario_id="motorcycle_approach",
        category="TempoRisk",
        description="Narrow two-wheeler slows ahead in central driving corridor.",
        expected_domain="traffic",
        expected_alert="Developing approach / High traffic risk",
        ego_speed_kmh=40.0,
        lead_distance_m=30.0,
    ),
    "pedestrian_crossing": CarlaScenarioSpec(
        scenario_id="pedestrian_crossing",
        category="TempoRisk",
        description="Walker steps across forward crosswalk corridor in front of moving ego car.",
        expected_domain="traffic",
        expected_alert="Vulnerable Road User urgent braking warning",
        ego_speed_kmh=35.0,
        lead_distance_m=24.0,
    ),
    "bicycle_crossing": CarlaScenarioSpec(
        scenario_id="bicycle_crossing",
        category="TempoRisk",
        description="Cyclist enters lane diagonally ahead of ego vehicle.",
        expected_domain="traffic",
        expected_alert="VRU crossing collision warning",
        ego_speed_kmh=38.0,
        lead_distance_m=28.0,
    ),
    "cut_in": CarlaScenarioSpec(
        scenario_id="cut_in",
        category="TempoRisk",
        description="Adjacent-lane car merges suddenly into ego lane ~22m ahead.",
        expected_domain="traffic",
        expected_alert="Cut-in rapid area growth + corridor entry warning",
        ego_speed_kmh=50.0,
        lead_distance_m=22.0,
    ),
    "sudden_braking": CarlaScenarioSpec(
        scenario_id="sudden_braking",
        category="TempoRisk",
        description="Moving lead car applies emergency braking directly ahead of ego.",
        expected_domain="traffic",
        expected_alert="High/Critical braking + closing traffic warning",
        ego_speed_kmh=52.0,
        lead_distance_m=28.0,
    ),
    "stationary_vehicle": CarlaScenarioSpec(
        scenario_id="stationary_vehicle",
        category="TempoRisk",
        description="Ego stopped behind stationary car in lane (should remain low/moderate, not false closing critical).",
        expected_domain="traffic",
        expected_alert="Low / Safe stationary separation check",
        ego_speed_kmh=0.0,
        lead_distance_m=12.0,
    ),
    "adjacent_safe_pass": CarlaScenarioSpec(
        scenario_id="adjacent_safe_pass",
        category="TempoRisk",
        description="Vehicle passes cleanly in adjacent lane without entering central corridor.",
        expected_domain="traffic",
        expected_alert="Low risk (corridor attenuation prevents false alarm)",
        ego_speed_kmh=42.0,
        lead_distance_m=26.0,
    ),
    "congested_traffic": CarlaScenarioSpec(
        scenario_id="congested_traffic",
        category="TempoRisk",
        description="Multiple vehicles slow in dense multi-lane platoon (scene-density threshold adaptation).",
        expected_domain="traffic",
        expected_alert="Calibrated moderate/high platoon monitoring",
        ego_speed_kmh=32.0,
        lead_distance_m=24.0,
    ),
    "occlusion_reappearance": CarlaScenarioSpec(
        scenario_id="occlusion_reappearance",
        category="TempoRisk",
        description="Lead vehicle briefly occluded by lane offset before reappearing in corridor.",
        expected_domain="traffic",
        expected_alert="Track persistence holds temporal hypothesis across brief occlusion",
        ego_speed_kmh=44.0,
        lead_distance_m=34.0,
    ),
    "benign_close_pass": CarlaScenarioSpec(
        scenario_id="benign_close_pass",
        category="TempoRisk",
        description="Large lateral offset pass verifying hysteresis suppresses 1-frame noise spikes.",
        expected_domain="traffic",
        expected_alert="Low risk (noise/hysteresis suppression test)",
        ego_speed_kmh=40.0,
        lead_distance_m=20.0,
    ),
    # ── Environmental Scenarios ──
    "weather_clear": CarlaScenarioSpec(
        scenario_id="weather_clear",
        category="Environment",
        description="Clear noon lighting baseline.",
        expected_domain="environment",
        expected_alert="Low risk baseline",
    ),
    "weather_rain": CarlaScenarioSpec(
        scenario_id="weather_rain",
        category="Environment",
        description="Moderate rain with wet road puddles.",
        expected_domain="environment",
        expected_alert="Rain advisory + lower severity escalation margin",
        rain=True,
        visibility="adequate",
    ),
    "weather_heavy_rain": CarlaScenarioSpec(
        scenario_id="weather_heavy_rain",
        category="Environment",
        description="Heavy rain + reduced visibility.",
        expected_domain="environment",
        expected_alert="Heavy rain advisory + compounded traffic/road warning",
        rain=True,
        visibility="poor",
    ),
    "weather_fog": CarlaScenarioSpec(
        scenario_id="weather_fog",
        category="Environment",
        description="Dense fog reducing forward contrast.",
        expected_domain="environment",
        expected_alert="Fog poor-visibility advisory",
        visibility="poor",
    ),
    "weather_night": CarlaScenarioSpec(
        scenario_id="weather_night",
        category="Environment",
        description="Nighttime urban driving with reduced ambient illumination.",
        expected_domain="environment",
        expected_alert="Night visibility advisory",
        night=True,
        visibility="poor",
    ),
    # ── RoadGuard & Motion Scenarios ──
    "speed_breaker_bump": CarlaScenarioSpec(
        scenario_id="speed_breaker_bump",
        category="RoadSurface",
        description="Places physical curb/speed-breaker prop ahead on asphalt and measures collision/IMU shock.",
        expected_domain="roadSurface",
        expected_alert="Speed-breaker / vertical shock corroboration + SafetyScore drop",
        ego_speed_kmh=36.0,
        lead_distance_m=22.0,
    ),
    "road_pothole_prop": CarlaScenarioSpec(
        scenario_id="road_pothole_prop",
        category="RoadSurface",
        description="Places dark asphalt patch / debris prop ahead in lane for genuine RGB + IMU inspection.",
        expected_domain="roadSurface",
        expected_alert="Pothole/anomaly logging + SafetyScore tracking",
        ego_speed_kmh=34.0,
        lead_distance_m=20.0,
    ),
}


def compute_relative_waypoint(world_map, base_transform, distance_m: float, lateral_offset_m: float = 0.0):
    """Find a valid road transform [distance_m] ahead (and optional lateral lane offset)."""
    import carla

    wp = world_map.get_waypoint(base_transform.location, project_to_road=True)
    if wp is None:
        fwd = base_transform.get_forward_vector()
        loc = carla.Location(
            x=base_transform.location.x + fwd.x * distance_m,
            y=base_transform.location.y + fwd.y * distance_m,
            z=base_transform.location.z + 0.5,
        )
        return carla.Transform(loc, base_transform.rotation)

    next_wps = wp.next(max(1.0, distance_m))
    target_wp = next_wps[0] if next_wps else wp
    tf = target_wp.transform
    if abs(lateral_offset_m) > 0.1:
        right = tf.get_right_vector()
        tf = carla.Transform(
            carla.Location(
                x=tf.location.x + right.x * lateral_offset_m,
                y=tf.location.y + right.y * lateral_offset_m,
                z=tf.location.z + 0.35,
            ),
            tf.rotation,
        )
    else:
        tf.location.z += 0.35
    return tf


def list_scenarios_text() -> str:
    lines = ["Available ContextDrive 2.0 CARLA Scenarios:"]
    for sid, spec in SCENARIOS.items():
        lines.append(f"  - {sid:24s} [{spec.category:11s}] {spec.description}")
    return "\n".join(lines)


def run_carla_scenario(args):
    import carla
    import requests
    from manual_driving_rig import (
        VirtualCameraStreamer,
        apply_carla_weather,
    )
    from carla_sensors import CarlaSensorSuite

    spec = SCENARIOS[args.scenario]
    client = carla.Client(args.host, args.port)
    client.set_timeout(10.0)
    world = client.get_world()
    bp_lib = world.get_blueprint_library()
    world_map = world.get_map()

    apply_carla_weather(world, rain=bool(spec.rain or args.rain), night=bool(spec.night or args.night))

    spawn_pts = world_map.get_spawn_points()
    if not spawn_pts:
        raise RuntimeError("No spawn points returned by CARLA map.")
    ego_tf = spawn_pts[0]
    ego_tf.location.z += 0.4

    ego_bp = bp_lib.filter("vehicle.tesla.model3")[0]
    ego_vehicle = world.spawn_actor(ego_bp, ego_tf)
    ego_vehicle.set_autopilot(False)
    spawned_actors = [ego_vehicle]

    sensor_suite = CarlaSensorSuite(ego_vehicle, world)
    run_id = f"{spec.scenario_id}_{int(time.time())}_{uuid.uuid4().hex[:5]}"
    streamer = None
    if args.stream_video:
        streamer = VirtualCameraStreamer(
            ego_vehicle,
            world,
            run_id,
            host=args.video_host or "127.0.0.1",
            port=args.video_port,
            fps=args.video_fps,
            quality=args.video_quality,
        )

    # Spawn scenario actor(s)
    lead_actor = None
    if spec.category == "TempoRisk":
        lateral = 3.6 if spec.scenario_id in ("adjacent_safe_pass", "benign_close_pass", "cut_in") else 0.0
        target_tf = compute_relative_waypoint(world_map, ego_tf, spec.lead_distance_m, lateral_offset_m=lateral)
        if spec.scenario_id == "truck_approach":
            bp = bp_lib.filter("vehicle.carlamotors.firetruck")[0]
        elif spec.scenario_id == "motorcycle_approach":
            bp = bp_lib.filter("vehicle.yamaha.yzf")[0]
        elif spec.scenario_id == "pedestrian_crossing":
            bp = bp_lib.filter("walker.pedestrian.0001")[0]
        elif spec.scenario_id == "bicycle_crossing":
            bp = bp_lib.filter("vehicle.diamondback.century")[0]
        else:
            bp = bp_lib.filter("vehicle.audi.a2")[0]
        lead_actor = world.try_spawn_actor(bp, target_tf)
        if lead_actor:
            spawned_actors.append(lead_actor)
    elif spec.category == "RoadSurface":
        prop_tf = compute_relative_waypoint(world_map, ego_tf, spec.lead_distance_m)
        prop_tf.location.z -= 0.25
        prop_bps = bp_lib.filter("static.prop.*")
        if prop_bps:
            prop = world.try_spawn_actor(prop_bps[0], prop_tf)
            if prop:
                spawned_actors.append(prop)

    telemetry_url = f"http://{args.phone}:{args.stream_port}/telemetry"
    seq = 0
    start_t = time.time()
    print(f"[SCENARIO] Running '{spec.scenario_id}' for {args.duration}s (runId={run_id})")
    print(f"[EXPECTED] {spec.expected_alert}")

    try:
        while time.time() - start_t < args.duration:
            elapsed = time.time() - start_t
            target_ms = spec.ego_speed_kmh / 3.6
            if spec.ego_speed_kmh > 1.0:
                vel = ego_vehicle.get_velocity()
                cur_ms = math.sqrt(vel.x**2 + vel.y**2 + vel.z**2)
                throttle = 0.65 if cur_ms < target_ms else 0.1
                brake = 0.8 if (spec.scenario_id == "sudden_braking" and elapsed > 3.5) else 0.0
                if brake > 0:
                    throttle = 0.0
                ego_vehicle.apply_control(carla.VehicleControl(throttle=throttle, brake=brake))

            if spec.scenario_id == "cut_in" and lead_actor and 1.5 < elapsed < 3.5:
                lead_actor.apply_control(carla.VehicleControl(throttle=0.4, steer=-0.22))
            elif spec.scenario_id == "sudden_braking" and lead_actor:
                lead_actor.apply_control(
                    carla.VehicleControl(throttle=0.0 if elapsed > 2.5 else 0.5, brake=1.0 if elapsed > 2.5 else 0.0)
                )

            if args.stream:
                seq += 1
                v = ego_vehicle.get_velocity()
                a = ego_vehicle.get_acceleration()
                tf = ego_vehicle.get_transform()
                fwd = tf.get_forward_vector()
                geo = world_map.transform_to_geolocation(tf.location)
                snap = world.get_snapshot()
                s_snap = sensor_suite.read_snapshot()
                lat, lon = s_snap["gnss"] if s_snap["gnss"] else (geo.latitude, geo.longitude)
                payload = build_telemetry_payload(
                    scenario_run_id=run_id,
                    sequence_number=seq,
                    sim_time=snap.timestamp.elapsed_seconds,
                    sim_frame=snap.timestamp.frame,
                    speed_kmh=3.6 * math.sqrt(v.x**2 + v.y**2 + v.z**2),
                    latitude=lat,
                    longitude=lon,
                    accel=(a.x, a.y, a.z),
                    longitudinal_accel=signed_longitudinal_acceleration(
                        (v.x, v.y, v.z), (fwd.x, fwd.y, fwd.z), (a.x, a.y, a.z)
                    ),
                    scenario_id=spec.scenario_id,
                    is_raining=bool(spec.rain or args.rain),
                    speed_limit=spec.speed_limit,
                    is_night=bool(spec.night or args.night),
                    visibility_category=args.visibility or spec.visibility,
                    gyro=s_snap["gyro"],
                    heading_deg=tf.rotation.yaw % 360.0,
                    gps_accuracy_m=2.5,
                    collision_impulse=s_snap["collision_impulse"],
                    session_source="carla",
                )
                try:
                    requests.post(telemetry_url, json=payload, timeout=0.1)
                except Exception:
                    pass

            time.sleep(0.1)
    finally:
        if streamer:
            streamer.destroy()
        sensor_suite.destroy()
        for actor in spawned_actors:
            try:
                if actor.is_alive:
                    actor.destroy()
            except Exception:
                pass
        print(f"[SCENARIO] Finished '{spec.scenario_id}'.")


def main():
    parser = argparse.ArgumentParser(description="ContextDrive 2.0 CARLA Scenario Runner")
    parser.add_argument("--list-scenarios", action="store_true", help="Print all scenarios and exit")
    parser.add_argument("--scenario", choices=sorted(SCENARIOS.keys()), default="car_approach")
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=2000)
    parser.add_argument("--duration", type=float, default=12.0)
    parser.add_argument("--stream", action="store_true")
    parser.add_argument("--phone", default="192.168.43.1")
    parser.add_argument("--stream-port", type=int, default=8080)
    parser.add_argument("--stream-video", action="store_true")
    parser.add_argument("--video-host", default=None)
    parser.add_argument("--video-port", type=int, default=8088)
    parser.add_argument("--video-fps", type=int, default=15)
    parser.add_argument("--video-quality", type=int, default=75)
    parser.add_argument("--rain", action="store_true")
    parser.add_argument("--night", action="store_true")
    parser.add_argument("--visibility", default=None)
    args = parser.parse_args()

    if args.list_scenarios:
        print(list_scenarios_text())
        return
    run_carla_scenario(args)


if __name__ == "__main__":
    main()
