#!/usr/bin/env python3
"""MercyDrones agent for a real drone. Runs on the companion computer (Pi /
Jetson) wired to the flight controller, and connects it to AWS exactly like
sim.py does, so the app's controller flies it the same way.

ArduPilot (Pixhawk etc.) over MAVLink:
    python agent.py MD-01 --mavlink /dev/ttyAMA0 --baud 921600
ArduPilot SITL on a laptop (safe first test, no hardware):
    python agent.py SIM-02 --mavlink udpin:0.0.0.0:14550
Custom Arduino firmware (drone/arduino/mercy_link):
    python agent.py MD-01 --serial /dev/ttyACM0 --baud 115200

Register the drone first (backend/: npm run register-drone -- MD-01) and copy
drone/certs/MD-01/ to the companion computer. Needs
`pip install -r requirements.txt -r requirements-hardware.txt`.

Test with the propellers OFF first. Keep the flight controller's own
geofence, battery and link-loss failsafes on.
"""

from __future__ import annotations

import argparse
import sys
from pathlib import Path

from dronecore import GEOFENCE_M, MAX_SPEED_MPS
from hwdrone import HardwareDrone
from link import DEFAULT_CERTS, load_config, run


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("drone_id", help="e.g. MD-01 (must already be registered)")
    link = parser.add_mutually_exclusive_group(required=True)
    link.add_argument("--mavlink", metavar="URL", help="ArduPilot: serial device or udpin:/tcp: URL")
    link.add_argument("--serial", metavar="PORT", help="custom firmware speaking the MercyDrones line protocol")
    parser.add_argument("--baud", type=int, default=None, help="serial speed (MAVLink 57600, line protocol 115200)")
    parser.add_argument("--certs", type=Path, default=DEFAULT_CERTS)
    parser.add_argument("--incident", help="incident ID (default: from config.json)")
    parser.add_argument("--max-speed", type=float, default=5.0, metavar="MPS",
                        help=f"cap on manual horizontal speed (default 5, cloud max {MAX_SPEED_MPS:g})")
    parser.add_argument("--geofence", type=float, default=GEOFENCE_M, metavar="M",
                        help=f"refuse goto / manual flight farther than this from home (default {GEOFENCE_M:g})")
    parser.add_argument("--payload-servo", type=int, metavar="N", help="MAVLink servo channel that drops the payload")
    args = parser.parse_args()

    config = load_config(args.certs, args.drone_id)
    incident = args.incident or config.get("incidentId", "default")

    if args.mavlink:
        from adapters.mavlink import MavlinkAdapter
        adapter = MavlinkAdapter(args.mavlink, baud=args.baud or 57600, payload_servo=args.payload_servo)
    else:
        from adapters.serial_line import SerialLineAdapter
        adapter = SerialLineAdapter(args.serial, baud=args.baud or 115200)
    adapter.connect()

    drone = HardwareDrone(args.drone_id, adapter, incident_id=incident,
                          geofence_m=args.geofence, max_speed_mps=min(args.max_speed, MAX_SPEED_MPS))
    try:
        return run(drone, config, incident)
    finally:
        adapter.close()


if __name__ == "__main__":
    sys.exit(main())
