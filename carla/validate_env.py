"""Validates the Python 3.12 CARLA / video-replay runtime environment."""

import importlib
import sys


def main():
    print(f"Python version: {sys.version.split()[0]}")
    if sys.version_info[:2] != (3, 12):
        print("[WARN] CARLA 0.9.16 wheel in this setup is verified with Python 3.12.")

    required = ["numpy", "cv2", "requests", "pygame", "carla"]
    local_modules = [
        "motion_math",
        "carla_telemetry_streamer",
        "carla_scenarios",
        "manual_driving_rig",
    ]

    ok = True
    for mod in required + local_modules:
        try:
            loaded = importlib.import_module(mod)
            ver = getattr(loaded, "__version__", "loaded")
            print(f"[OK] {mod}: {ver}")
        except Exception as exc:
            print(f"[FAIL] {mod}: {exc}")
            ok = False

    if not ok:
        sys.exit(1)
    print("[PASS] Environment validation complete.")


if __name__ == "__main__":
    main()
