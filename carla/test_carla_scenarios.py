"""Unit tests for ContextDrive 2.0 CARLA scenario definitions, telemetry v2 payload, and CDVF packet framing."""

import json
import struct
import unittest

from carla_scenarios import SCENARIOS, list_scenarios_text
from motion_math import build_telemetry_payload, pack_cdvf_packet


class CarlaScenariosContractTests(unittest.TestCase):
    def test_all_12_temporisk_scenarios_present(self):
        expected_tempo = {
            "car_approach",
            "truck_approach",
            "motorcycle_approach",
            "pedestrian_crossing",
            "bicycle_crossing",
            "cut_in",
            "sudden_braking",
            "stationary_vehicle",
            "adjacent_safe_pass",
            "congested_traffic",
            "occlusion_reappearance",
            "benign_close_pass",
        }
        tempo_ids = {k for k, v in SCENARIOS.items() if v.category == "TempoRisk"}
        self.assertTrue(expected_tempo.issubset(tempo_ids))

    def test_weather_and_road_surface_scenarios_present(self):
        expected_env = {
            "weather_clear",
            "weather_rain",
            "weather_heavy_rain",
            "weather_fog",
            "weather_night",
        }
        expected_road = {"speed_breaker_bump", "road_pothole_prop"}
        self.assertTrue(expected_env.issubset(SCENARIOS.keys()))
        self.assertTrue(expected_road.issubset(SCENARIOS.keys()))
        self.assertIn("TempoRisk", list_scenarios_text())

    def test_telemetry_payload_v2_fields(self):
        payload = build_telemetry_payload(
            scenario_run_id="run_abc",
            sequence_number=42,
            sim_time=12.3456,
            sim_frame=370,
            speed_kmh=48.234,
            latitude=12.971601,
            longitude=77.594602,
            accel=(0.12, -3.45, 9.81),
            longitudinal_accel=-3.45,
            scenario_id="sudden_braking",
            is_raining=True,
            speed_limit=50,
            is_night=False,
            visibility_category="poor",
            gyro=(0.01, -0.02, 0.45),
            heading_deg=455.5,
            gps_accuracy_m=2.5,
            collision_impulse=14.2,
            session_source="carla",
        )
        self.assertEqual(payload["protocolVersion"], 2)
        self.assertEqual(payload["scenarioRunId"], "run_abc")
        self.assertEqual(payload["sequenceNumber"], 42)
        self.assertEqual(payload["gyroZ"], 0.45)
        self.assertEqual(payload["headingDeg"], 95.5)
        self.assertEqual(payload["gpsAccuracyM"], 2.5)
        self.assertEqual(payload["collisionImpulse"], 14.2)
        self.assertEqual(payload["sessionSource"], "carla")
        self.assertTrue(payload["scenarioContext"]["isRaining"])

    def test_pack_cdvf_packet_header(self):
        meta = {"protocolVersion": 1, "sequenceNumber": 7, "width": 640, "height": 480}
        img = b"\xff\xd8\xff\xd9"
        pkt = pack_cdvf_packet(meta, img)
        magic, ver, meta_len, img_len = struct.unpack(">4sHII", pkt[:14])
        self.assertEqual(magic, b"CDVF")
        self.assertEqual(ver, 1)
        self.assertEqual(img_len, len(img))
        parsed_meta = json.loads(pkt[14 : 14 + meta_len].decode("utf-8"))
        self.assertEqual(parsed_meta["sequenceNumber"], 7)
        self.assertEqual(pkt[14 + meta_len :], img)


if __name__ == "__main__":
    unittest.main()
