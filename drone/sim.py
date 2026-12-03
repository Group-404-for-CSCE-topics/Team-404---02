#!/usr/bin/env python3
"""Simulated MercyDrones drone that talks to AWS IoT Core like a real one.

    python sim.py SIM-01 --home 39.7392,-104.9903 [--detections] [--manual] [--certs ./certs]

Needs drone/certs/<droneId>/ from `npm run register-drone -- <droneId>` in
backend/. Publishes telemetry (1 Hz in the air), a retained online/offline
status with a Last Will, shadow updates, optional detections, and answers
commands, including manual flight from the app's controller. Watch it in the
AWS console: IoT Core > MQTT test client > subscribe to  mercy/#

--home    where the drone's landing pad is, as LAT,LON. Use where you are
          (Google Maps: right-click > copy the coordinates) so it shows up
          on the app's map, which opens at your location. It patrols a
          200 m circle centred 300 m north of the pad. A latitude below
          zero needs an equals sign: --home=-33.8688,151.2093
--manual  waits on the pad for a `takeoff` from the controller instead of
          patrolling on its own.
"""

from __future__ import annotations

import argparse
import sys
from pathlib import Path

from link import DEFAULT_CERTS, load_config, run
from simdrone import SimDrone, parse_point


def point(text: str):
    try:
        return parse_point(text)
    except ValueError as error:
        raise argparse.ArgumentTypeError(str(error)) from None


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("drone_id", help="e.g. SIM-01 (must already be registered)")
    parser.add_argument("--home", type=point, required=True, metavar="LAT,LON",
                        help="the landing pad, e.g. 39.7392,-104.9903 (use where you are)")
    parser.add_argument("--certs", type=Path, default=DEFAULT_CERTS)
    parser.add_argument("--incident", help="incident ID (default: from config.json)")
    parser.add_argument("--detections", action="store_true", help="send fake fire/person detections")
    parser.add_argument("--detection-every", type=float, default=45.0, metavar="S",
                        help="mean seconds between detections (default 45)")
    parser.add_argument("--drain", type=float, default=0.2, metavar="PCT_PER_S",
                        help="battery drain in the air (default 0.2 %%/s, ~6 min flights)")
    parser.add_argument("--manual", action="store_true",
                        help="stay on the pad until the controller sends takeoff (no auto patrol)")
    args = parser.parse_args()

    config = load_config(args.certs, args.drone_id)
    incident = args.incident or config.get("incidentId", "default")
    drone = SimDrone(drone_id=args.drone_id, home=args.home, incident_id=incident, drain_per_s=args.drain,
                     detection_every_s=args.detection_every if args.detections else 0.0,
                     auto_launch=not args.manual)
    return run(drone, config, incident)


if __name__ == "__main__":
    sys.exit(main())
