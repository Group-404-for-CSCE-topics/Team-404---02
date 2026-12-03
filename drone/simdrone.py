"""A pretend drone: flight, battery, detections and command handling.

No networking here (that's sim.py), so all of it can be unit-tested. Message
shapes follow docs/backend-plan.md section 4. Runs on Python 3.9+.
"""

from __future__ import annotations

import math
import random
import uuid
from dataclasses import dataclass, field
from typing import Any, Dict, Optional, Tuple

from dronecore import (AIRBORNE, CHARGING, DOCKED, GEOFENCE_M, HOVERING, IN_FLIGHT, MANUAL_FLOOR_M, MAX_ALT_M,
                       MIN_ALT_M, M_PER_DEG, Command, CommandBook, DroneMessages, Move, bearing_deg, distance_m, iso,
                       offset, parse_iso)

__all__ = ["SimDrone", "parse_point", "GEOFENCE_M", "AIRBORNE", "IN_FLIGHT", "HOVERING", "DOCKED", "CHARGING",
           "MIN_ALT_M", "MAX_ALT_M", "M_PER_DEG", "iso", "parse_iso", "offset", "distance_m", "bearing_deg"]

# The drone patrols a circle centred this far north of its pad (sim.py --home).
SITE_NORTH_OF_HOME_M = 300.0

CRUISE_ALT_M = 40.0
CRUISE_SPEED_MPS = 6.0
CLIMB_MPS = 3.0
ORBIT_RADIUS_M = 200.0
RETURN_AT_BATTERY = 35.0  # leaves ~15 % on landing from the far side of the orbit
ARRIVED_M = 3.0
PAD_M = 10.0  # it only charges when landed this close to home


def parse_point(text: str) -> Tuple[float, float]:
    """ "39.7392,-104.9903" -> (39.7392, -104.9903). Raises ValueError."""
    parts = [p.strip() for p in text.split(",")]
    if len(parts) != 2:
        raise ValueError("expected LAT,LON, e.g. 39.7392,-104.9903")
    lat, lon = float(parts[0]), float(parts[1])
    if not (-90 <= lat <= 90 and -180 <= lon <= 180) or (lat, lon) == (0.0, 0.0):
        raise ValueError("latitude must be -90..90 and longitude -180..180")
    return lat, lon


@dataclass
class SimDrone(DroneMessages):
    drone_id: str
    home: Tuple[float, float]  # the landing pad, where it starts, charges and returns to
    incident_id: str = "default"
    drain_per_s: float = 0.2  # % battery per second airborne (~6 min flights)
    charge_per_s: float = 2.0  # % per second on the pad
    detection_every_s: float = 0.0  # mean seconds between detections; 0 = off
    # Take off again once charged. Turned off by a return_home, takeoff or
    # land command, so a drone a pilot is flying never wanders off on patrol.
    auto_launch: bool = True
    rng: random.Random = field(default_factory=random.Random)

    lat: float = field(init=False)
    lon: float = field(init=False)
    alt_m: float = 0.0
    heading_deg: float = 0.0
    speed_mps: float = 0.0
    battery: float = 100.0
    status: str = DOCKED
    mode: str = "ground"  # ground | patrol | goto | hover | return | takeoff | land | manual
    seq: int = 0

    target: Optional[Tuple[float, float, float]] = None
    hover_until: Optional[float] = None
    orbit_angle: float = math.pi  # start on the south side, nearest home
    next_track_id: int = 1
    forced_return: bool = False  # low battery: the pilot can't fly it any more

    # Manual flight: the latest stick input and when it runs out (dead-man).
    manual: Move = field(default_factory=Move)
    manual_until: float = float("-inf")
    last_pilot_at: Optional[float] = None

    book: CommandBook = field(init=False)
    _last_telemetry: float = float("-inf")
    _last_shadow: float = float("-inf")
    _shadow_status: Optional[str] = None
    _shadow_battery: Optional[float] = None

    def __post_init__(self) -> None:
        self.book = CommandBook(self.drone_id)
        self.lat, self.lon = self.home

    @property
    def site(self) -> Tuple[float, float]:
        """Centre of the patrol circle."""
        return offset(*self.home, SITE_NORTH_OF_HOME_M, 0.0)

    # ------------------------------------------------------------- flight

    def step(self, dt: float, now: float) -> None:
        if not self.airborne:
            self._ground(dt)
            return

        self.battery = max(0.0, self.battery - self.drain_per_s * dt)
        if self.battery <= RETURN_AT_BATTERY and self.mode not in ("return", "land"):
            self.mode, self.target, self.forced_return = "return", None, True

        if self.mode == "patrol":
            self._patrol(dt, now)
        elif self.mode == "goto" and self.target:
            lat, lon, alt = self.target
            self._climb_toward(alt, dt)
            if self._fly_toward((lat, lon), dt):
                self.mode, self.target = "hover", None
        elif self.mode == "hover":
            self._hold()
            if self.hover_until is not None and now >= self.hover_until:
                self.mode, self.hover_until = "patrol", None
        elif self.mode == "manual":
            if now >= self.manual_until:
                self.mode = "hover"  # Dead-man: no fresh stick input, so stop and hold.
                self._hold()
            else:
                self._fly_manual(dt)
        elif self.mode == "takeoff":
            self._hold()
            self._climb_toward(self.target[2] if self.target else CRUISE_ALT_M, dt)
            if self.target is None or self.alt_m == self.target[2]:
                self.mode, self.target = "hover", None
        elif self.mode == "land":
            self._hold()
            self._climb_toward(0.0, dt)
            if self.alt_m <= 0.0:
                self._touch_down()
                return
        elif self.mode == "return":
            if self._fly_toward(self.home, dt):
                # Over the pad: land.
                self._climb_toward(0.0, dt)
                self.speed_mps = 0.0
                if self.alt_m <= 0.0:
                    self._touch_down()
                    return

        self.status = HOVERING if self.mode == "hover" or self.speed_mps == 0.0 else IN_FLIGHT

    def take_off(self) -> None:
        self.status, self.mode = IN_FLIGHT, "patrol"

    def _touch_down(self) -> None:
        self.status, self.mode, self.alt_m, self.speed_mps = DOCKED, "ground", 0.0, 0.0
        self.forced_return = False

    def _ground(self, dt: float) -> None:
        self.speed_mps = 0.0
        if self.battery < 100.0 and distance_m(self.position, self.home) <= PAD_M:
            self.status = CHARGING
            self.battery = min(100.0, self.battery + self.charge_per_s * dt)
        else:
            self.status = DOCKED
            if self.auto_launch:
                self.take_off()  # Endless patrol loop, so there's always something to watch.

    def _patrol(self, dt: float, now: float) -> None:
        self._climb_toward(CRUISE_ALT_M, dt)
        point = offset(*self.site, ORBIT_RADIUS_M * math.cos(self.orbit_angle), ORBIT_RADIUS_M * math.sin(self.orbit_angle))
        if self._fly_toward(point, dt) or distance_m(self.position, point) < 20:
            # On the circle: keep sliding the target round it.
            self.orbit_angle = (self.orbit_angle + CRUISE_SPEED_MPS * dt / ORBIT_RADIUS_M) % (2 * math.pi)
        # Now and then, stop to look at something.
        if self.rng.random() < dt / 90.0:
            self.mode, self.hover_until = "hover", now + 15.0

    def _hold(self) -> None:
        self.speed_mps = 0.0

    def _fly_manual(self, dt: float) -> None:
        """Body-frame velocity from the sticks: forward is where the nose points."""
        m = self.manual
        self.heading_deg = (self.heading_deg + m.yaw_deg_s * dt) % 360
        rad = math.radians(self.heading_deg)
        north = (m.forward_mps * math.cos(rad) - m.right_mps * math.sin(rad)) * dt
        east = (m.forward_mps * math.sin(rad) + m.right_mps * math.cos(rad)) * dt
        moved = offset(self.lat, self.lon, north, east)
        home = self.home
        if distance_m(home, moved) <= GEOFENCE_M or distance_m(home, moved) < distance_m(home, self.position):
            self.lat, self.lon = moved
            self.speed_mps = math.hypot(m.forward_mps, m.right_mps)
        else:
            self.speed_mps = 0.0  # At the fence: hold there, but let the pilot fly back in.
        self.alt_m = min(MAX_ALT_M, max(MANUAL_FLOOR_M, self.alt_m + m.up_mps * dt))

    def _climb_toward(self, alt: float, dt: float) -> None:
        step = CLIMB_MPS * dt
        self.alt_m = alt if abs(alt - self.alt_m) <= step else self.alt_m + math.copysign(step, alt - self.alt_m)

    def _fly_toward(self, point: Tuple[float, float], dt: float) -> bool:
        """Moves toward `point`; returns True once there."""
        dist = distance_m(self.position, point)
        if dist <= ARRIVED_M:
            self.lat, self.lon = point
            self.speed_mps = 0.0
            return True
        self.heading_deg = bearing_deg(self.position, point)
        move = min(CRUISE_SPEED_MPS * dt, dist)
        rad = math.radians(self.heading_deg)
        self.lat, self.lon = offset(self.lat, self.lon, move * math.cos(rad), move * math.sin(rad))
        self.speed_mps = CRUISE_SPEED_MPS
        return False

    # ----------------------------------------------------------- messages

    def maybe_detection(self, dt: float, now: float) -> Optional[Dict[str, Any]]:
        if not self.airborne or self.detection_every_s <= 0:
            return None
        if self.rng.random() >= dt / self.detection_every_s:
            return None
        kind = self.rng.choices(["person", "fire", "smoke"], weights=[6, 3, 1])[0]
        ahead = self.rng.uniform(10, 60)
        rad = math.radians(self.heading_deg + self.rng.uniform(-30, 30))
        lat, lon = offset(self.lat, self.lon, ahead * math.cos(rad), ahead * math.sin(rad))
        track = self.next_track_id
        self.next_track_id += 1
        return {
            "v": 1,
            "id": str(uuid.uuid4()),
            "droneId": self.drone_id,
            "type": kind,
            "confidence": round(self.rng.uniform(0.5, 0.98), 2),
            "lat": round(lat, 6),
            "lon": round(lon, 6),
            "geoErrorM": round(5 + self.alt_m * 0.15),
            "trackId": track,
            "snapshotKey": None,  # No camera in the simulator.
            "createdAt": iso(now),
        }

    # ----------------------------------------------------------- commands

    def handle_command(self, payload: bytes, now: float) -> Dict[str, Any]:
        """Validates and applies one command; returns the ack to publish.
        A repeated commandId (QoS 1 redelivery) gets its original ack back
        and is not applied twice."""
        return self.book.handle(payload, now, self.home, self._apply)

    def _apply(self, command: Command, now: float) -> Tuple[str, Optional[str]]:
        kind = command.type
        if kind in ("move", "hover", "land", "takeoff"):
            self.last_pilot_at = now

        if kind == "move":
            if not self.airborne:
                return "rejected", "on the ground: take off first"
            if self.forced_return:
                return "rejected", "battery low: returning home"
            assert command.move is not None
            if self.mode not in ("manual", "hover", "patrol", "goto", "return", "takeoff"):
                return "rejected", f"busy ({self.mode})"
            self.mode, self.target, self.hover_until = "manual", None, None
            self.manual, self.manual_until = command.move, now + command.move.duration_s
            self.auto_launch = False
            return "accepted", None
        if kind == "takeoff":
            if self.airborne:
                return "rejected", "already flying"
            if self.battery <= RETURN_AT_BATTERY + 10:
                return "rejected", "battery too low to take off"
            self.status, self.mode = IN_FLIGHT, "takeoff"
            self.target, self.hover_until, self.auto_launch = (self.lat, self.lon, float(command.alt_m or 10)), None, False
            return "accepted", None
        if kind == "land":
            if not self.airborne:
                return "rejected", "already on the ground"
            self.mode, self.target, self.hover_until, self.auto_launch = "land", None, None, False
            return "accepted", None
        if kind == "goto":
            if self.forced_return:
                return "rejected", "battery low: returning home"
            if not self.airborne:
                self.take_off()
            self.auto_launch = True
            self.mode, self.target, self.hover_until = "goto", (command.lat, command.lon, command.alt_m), None
            return "accepted", None
        if kind == "hover":
            if not self.airborne:
                return "rejected", "on the ground"
            if self.forced_return:
                return "rejected", "battery low: returning home"
            self.mode, self.target, self.hover_until = "hover", None, None
            return "accepted", None
        if kind == "return_home":
            if not self.airborne:
                return "rejected", "already on the ground"
            self.mode, self.target, self.hover_until = "return", None, None
            self.auto_launch = False
            return "accepted", None
        if kind == "drop_payload":
            if not self.airborne:
                return "rejected", "on the ground"
            return "done", None
        if kind in ("video_start", "video_stop"):
            return "rejected", "no camera in the simulator"
        return "rejected", "unknown command type"
