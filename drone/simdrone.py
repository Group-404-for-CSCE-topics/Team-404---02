"""A pretend drone: flight, battery, detections and command handling.

No networking here (that's sim.py), so all of it can be unit-tested. Message
shapes follow docs/backend-plan.md section 4. Runs on Python 3.9+.
"""

from __future__ import annotations

import json
import math
import random
import uuid
from collections import OrderedDict
from dataclasses import dataclass, field
from datetime import datetime, timezone
from typing import Any, Dict, Optional, Tuple

# Same point the app's map opens on (IncidentSite.center in IncidentMap.swift).
SITE = (34.0502, -118.2403)
# Docking pad about 300 m south of the site.
HOME = (34.0475, -118.2403)

M_PER_DEG = 111_320.0
CRUISE_ALT_M = 40.0
CRUISE_SPEED_MPS = 6.0
CLIMB_MPS = 3.0
ORBIT_RADIUS_M = 200.0
GEOFENCE_M = 2_000.0  # goto targets must be this close to HOME
MIN_ALT_M, MAX_ALT_M = 5.0, 120.0  # 120 m is about the US 400 ft limit
RETURN_AT_BATTERY = 35.0  # leaves ~15 % on landing from the far side of the orbit
ARRIVED_M = 3.0

IN_FLIGHT, HOVERING, DOCKED, CHARGING = "in_flight", "hovering", "docked", "charging"
AIRBORNE = {IN_FLIGHT, HOVERING}


def iso(t: float) -> str:
    """ISO 8601 UTC with whole seconds. The app's JSONDecoder (.iso8601)
    rejects fractional seconds, so never send them."""
    return datetime.fromtimestamp(int(t), timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def parse_iso(text: Any) -> Optional[float]:
    if not isinstance(text, str):
        return None
    try:
        return datetime.strptime(text, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc).timestamp()
    except ValueError:
        return None


def offset(lat: float, lon: float, north_m: float, east_m: float) -> Tuple[float, float]:
    return (lat + north_m / M_PER_DEG,
            lon + east_m / (M_PER_DEG * math.cos(math.radians(lat))))


def distance_m(a: Tuple[float, float], b: Tuple[float, float]) -> float:
    """Flat-earth distance; accurate to well under 1 % at incident scale."""
    north = (b[0] - a[0]) * M_PER_DEG
    east = (b[1] - a[1]) * M_PER_DEG * math.cos(math.radians(a[0]))
    return math.hypot(north, east)


def bearing_deg(a: Tuple[float, float], b: Tuple[float, float]) -> float:
    north = (b[0] - a[0]) * M_PER_DEG
    east = (b[1] - a[1]) * M_PER_DEG * math.cos(math.radians(a[0]))
    return math.degrees(math.atan2(east, north)) % 360


def _number(value: Any) -> Optional[float]:
    # bool is an int in Python; a command with "lat": true is malformed.
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        return None
    return float(value) if math.isfinite(value) else None


def _reject_constant(name: str) -> Any:
    raise ValueError(f"{name} is not valid JSON")


@dataclass
class SimDrone:
    drone_id: str
    incident_id: str = "default"
    drain_per_s: float = 0.2  # % battery per second airborne (~6 min flights)
    charge_per_s: float = 2.0  # % per second on the pad
    detection_every_s: float = 0.0  # mean seconds between detections; 0 = off
    # Take off again once charged. Turned off by a return_home command, so a
    # drone a pilot sent home stays home until it gets a goto.
    auto_launch: bool = True
    rng: random.Random = field(default_factory=random.Random)

    lat: float = HOME[0]
    lon: float = HOME[1]
    alt_m: float = 0.0
    heading_deg: float = 0.0
    speed_mps: float = 0.0
    battery: float = 100.0
    status: str = DOCKED
    mode: str = "ground"  # ground | patrol | goto | hover | return
    seq: int = 0

    target: Optional[Tuple[float, float, float]] = None
    hover_until: Optional[float] = None
    orbit_angle: float = math.pi  # start on the south side, nearest HOME
    next_track_id: int = 1

    _acks: "OrderedDict[str, Dict[str, Any]]" = field(default_factory=OrderedDict)
    _last_telemetry: float = float("-inf")
    _last_shadow: float = float("-inf")
    _shadow_status: Optional[str] = None
    _shadow_battery: Optional[float] = None

    # ------------------------------------------------------------- flight

    @property
    def position(self) -> Tuple[float, float]:
        return (self.lat, self.lon)

    @property
    def airborne(self) -> bool:
        return self.status in AIRBORNE

    def step(self, dt: float, now: float) -> None:
        if not self.airborne:
            self._ground(dt)
            return

        self.battery = max(0.0, self.battery - self.drain_per_s * dt)
        if self.battery <= RETURN_AT_BATTERY and self.mode != "return":
            self.mode = "return"
            self.target = None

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
        elif self.mode == "return":
            if self._fly_toward(HOME, dt):
                # Over the pad: land.
                self._climb_toward(0.0, dt)
                self.speed_mps = 0.0
                if self.alt_m <= 0.0:
                    self.status, self.mode = DOCKED, "ground"
                    return

        self.status = HOVERING if self.mode == "hover" or self.speed_mps == 0.0 else IN_FLIGHT

    def take_off(self) -> None:
        self.status, self.mode = IN_FLIGHT, "patrol"

    def _ground(self, dt: float) -> None:
        self.speed_mps = 0.0
        if self.battery < 100.0:
            self.status = CHARGING
            self.battery = min(100.0, self.battery + self.charge_per_s * dt)
        else:
            self.status = DOCKED
            if self.auto_launch:
                self.take_off()  # Endless patrol loop, so there's always something to watch.

    def _patrol(self, dt: float, now: float) -> None:
        self._climb_toward(CRUISE_ALT_M, dt)
        point = offset(*SITE, ORBIT_RADIUS_M * math.cos(self.orbit_angle), ORBIT_RADIUS_M * math.sin(self.orbit_angle))
        if self._fly_toward(point, dt) or distance_m(self.position, point) < 20:
            # On the circle: keep sliding the target round it.
            self.orbit_angle = (self.orbit_angle + CRUISE_SPEED_MPS * dt / ORBIT_RADIUS_M) % (2 * math.pi)
        # Now and then, stop to look at something.
        if self.rng.random() < dt / 90.0:
            self.mode, self.hover_until = "hover", now + 15.0

    def _hold(self) -> None:
        self.speed_mps = 0.0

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

    def telemetry_due(self, now: float) -> bool:
        """1 Hz in the air, every 10 s on the ground."""
        return now - self._last_telemetry >= (1.0 if self.airborne else 10.0)

    def telemetry(self, now: float) -> Dict[str, Any]:
        self._last_telemetry = now
        self.seq += 1
        return {
            "v": 1,
            "droneId": self.drone_id,
            "ts": int(now * 1000),
            "seq": self.seq,
            "lat": round(self.lat, 6),
            "lon": round(self.lon, 6),
            "altM": round(self.alt_m, 1),
            "headingDeg": round(self.heading_deg) % 360,
            "speedMps": round(self.speed_mps, 1),
            "battery": int(self.battery),
            "status": self.status,
        }

    def status_message(self, online: bool) -> Dict[str, Any]:
        message: Dict[str, Any] = {"v": 1, "droneId": self.drone_id, "online": online}
        if online:
            message["status"] = self.status
        return message

    def shadow_due(self, now: float) -> bool:
        """On status change, a 5-point battery change, or every 30 s in the air."""
        return (self._shadow_status != self.status
                or self._shadow_battery is None
                or abs(self.battery - self._shadow_battery) >= 5.0
                or (self.airborne and now - self._last_shadow >= 30.0))

    def shadow_update(self, now: float) -> Dict[str, Any]:
        self._last_shadow, self._shadow_status, self._shadow_battery = now, self.status, self.battery
        return {"state": {"reported": {
            "status": self.status,
            "battery": int(self.battery),
            "lat": round(self.lat, 6),
            "lon": round(self.lon, 6),
            "altM": round(self.alt_m, 1),
            "lastSeen": iso(now),
        }}}

    def force_shadow(self) -> None:
        self._shadow_status = None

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
        try:
            command = json.loads(payload, parse_constant=_reject_constant)
        except (ValueError, UnicodeDecodeError):
            return self._ack(None, "rejected", now, "not valid JSON")
        if not isinstance(command, dict):
            return self._ack(None, "rejected", now, "not a JSON object")

        command_id = command.get("commandId")
        if not isinstance(command_id, str) or not command_id:
            return self._ack(None, "rejected", now, "missing commandId")
        if command_id in self._acks:
            return self._acks[command_id]

        ack = self._apply(command, now)
        self._acks[command_id] = ack
        while len(self._acks) > 500:
            self._acks.popitem(last=False)
        return ack

    def _apply(self, command: Dict[str, Any], now: float) -> Dict[str, Any]:
        cid = command["commandId"]
        reject = lambda reason: self._ack(cid, "rejected", now, reason)  # noqa: E731

        if command.get("v") != 1:
            return reject("unsupported version")
        expires = parse_iso(command.get("expiresAt"))
        if expires is None:
            return reject("missing or malformed expiresAt")
        if now >= expires:
            return reject("expired")

        kind = command.get("type")
        if kind == "goto":
            lat, lon = _number(command.get("lat")), _number(command.get("lon"))
            alt = _number(command.get("altM", CRUISE_ALT_M))
            if lat is None or lon is None or not (-90 <= lat <= 90 and -180 <= lon <= 180):
                return reject("lat/lon missing or out of range")
            if alt is None or not (MIN_ALT_M <= alt <= MAX_ALT_M):
                return reject(f"altM must be {MIN_ALT_M:g}-{MAX_ALT_M:g}")
            if distance_m(HOME, (lat, lon)) > GEOFENCE_M:
                return reject("outside geofence")
            if not self.airborne:
                self.take_off()
            self.auto_launch = True
            self.mode, self.target, self.hover_until = "goto", (lat, lon, alt), None
            return self._ack(cid, "accepted", now)
        if kind == "hover":
            if not self.airborne:
                return reject("on the ground")
            self.mode, self.target, self.hover_until = "hover", None, None
            return self._ack(cid, "accepted", now)
        if kind == "return_home":
            if not self.airborne:
                return reject("already on the ground")
            self.mode, self.target, self.hover_until = "return", None, None
            self.auto_launch = False
            return self._ack(cid, "accepted", now)
        if kind == "drop_payload":
            if not self.airborne:
                return reject("on the ground")
            return self._ack(cid, "done", now)
        if kind in ("video_start", "video_stop"):
            return reject("no camera in the simulator")
        return reject("unknown command type")

    def _ack(self, command_id: Optional[str], result: str, now: float, reason: Optional[str] = None) -> Dict[str, Any]:
        ack: Dict[str, Any] = {"v": 1, "commandId": command_id, "droneId": self.drone_id,
                               "result": result, "createdAt": iso(now)}
        if reason:
            ack["reason"] = reason
        return ack
