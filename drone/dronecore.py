"""What every MercyDrones drone shares, simulated or real.

- the command rules (docs/backend-plan.md section 4), checked again here even
  though the cloud already checked them: a drone never trusts the network
- the ack book: one ack per commandId, so a QoS 1 redelivery isn't flown twice
- the dead-man rule for manual flight: a `move` only lasts `durationMs`;
  if no newer one arrives the drone stops and hovers
- the telemetry, status and shadow messages

simdrone.SimDrone and hwdrone.HardwareDrone build on this. No networking and
no hardware here, so it is all unit-tested. Runs on Python 3.9+.
"""

from __future__ import annotations

import json
import math
from collections import OrderedDict
from dataclasses import dataclass
from datetime import datetime, timezone
from typing import Any, Callable, Dict, Optional, Tuple, Union

M_PER_DEG = 111_320.0
MIN_ALT_M, MAX_ALT_M = 5.0, 120.0  # 120 m is about the US 400 ft limit
GEOFENCE_M = 2_000.0  # goto targets must be this close to home

# Manual flight (`move`). The cloud allows up to these; a drone may be stricter.
MAX_SPEED_MPS = 10.0  # horizontal, at full stick
MAX_CLIMB_MPS = 3.0  # vertical, at full stick
MAX_YAW_DEG_S = 60.0  # rotation, at full stick
MIN_MOVE_MS, MAX_MOVE_MS = 200, 2000  # how long one move lasts without a newer one
MANUAL_FLOOR_M = 2.0  # sticks can't push lower than this; `land` can

# While a pilot is flying by hand, report the shadow every 2 s instead of every
# 30 s, so the controller's readout keeps up (it polls the shadow over HTTPS).
MANUAL_SHADOW_EVERY_S = 2.0
MANUAL_ACTIVE_S = 10.0  # "flying by hand" = a pilot command within this long

IN_FLIGHT, HOVERING, DOCKED, CHARGING = "in_flight", "hovering", "docked", "charging"
AIRBORNE = {IN_FLIGHT, HOVERING}

COMMAND_TYPES = {"move", "takeoff", "land", "hover", "return_home", "goto",
                 "drop_payload", "video_start", "video_stop"}

Point = Tuple[float, float]


# ------------------------------------------------------------------ helpers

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


def offset(lat: float, lon: float, north_m: float, east_m: float) -> Point:
    return (lat + north_m / M_PER_DEG,
            lon + east_m / (M_PER_DEG * math.cos(math.radians(lat))))


def distance_m(a: Point, b: Point) -> float:
    """Flat-earth distance; accurate to well under 1 % at incident scale."""
    north = (b[0] - a[0]) * M_PER_DEG
    east = (b[1] - a[1]) * M_PER_DEG * math.cos(math.radians(a[0]))
    return math.hypot(north, east)


def bearing_deg(a: Point, b: Point) -> float:
    north = (b[0] - a[0]) * M_PER_DEG
    east = (b[1] - a[1]) * M_PER_DEG * math.cos(math.radians(a[0]))
    return math.degrees(math.atan2(east, north)) % 360


def number(value: Any) -> Optional[float]:
    # bool is an int in Python; a command with "lat": true is malformed.
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        return None
    return float(value) if math.isfinite(value) else None


def _reject_constant(name: str) -> Any:
    raise ValueError(f"{name} is not valid JSON")


# ----------------------------------------------------------------- commands

@dataclass(frozen=True)
class Move:
    """One manual-flight input. Stick values are -1..1 in the drone's own
    frame (forward = where the nose points, right, up, yaw = turn right)."""
    forward: float = 0.0
    right: float = 0.0
    up: float = 0.0
    yaw: float = 0.0
    speed_mps: float = 5.0
    duration_s: float = 1.0

    @property
    def forward_mps(self) -> float:
        return self.forward * self.speed_mps

    @property
    def right_mps(self) -> float:
        return self.right * self.speed_mps

    @property
    def up_mps(self) -> float:
        return self.up * MAX_CLIMB_MPS

    @property
    def yaw_deg_s(self) -> float:
        return self.yaw * MAX_YAW_DEG_S

    @property
    def is_still(self) -> bool:
        return not (self.forward or self.right or self.up or self.yaw)


@dataclass(frozen=True)
class Command:
    id: str
    type: str
    issued_at_ms: Optional[int] = None
    move: Optional[Move] = None
    lat: Optional[float] = None
    lon: Optional[float] = None
    alt_m: Optional[float] = None


def validate(raw: Dict[str, Any], now: float, home: Point, geofence_m: float = GEOFENCE_M) -> Union[Command, str]:
    """Checks one decoded command. Returns the Command, or why it's refused."""
    cid = raw["commandId"]
    if raw.get("v") != 1:
        return "unsupported version"
    expires = parse_iso(raw.get("expiresAt"))
    if expires is None:
        return "missing or malformed expiresAt"
    if now >= expires:
        return "expired"

    kind = raw.get("type")
    if kind not in COMMAND_TYPES:
        return "unknown command type"
    issued = raw.get("issuedAtMs")
    issued_at_ms = int(issued) if number(issued) is not None else None

    if kind == "move":
        sticks = {}
        for axis in ("forward", "right", "up", "yaw"):
            value = number(raw.get(axis, 0))
            if value is None or not -1 <= value <= 1:
                return f"{axis} must be -1 to 1"
            sticks[axis] = value
        speed = number(raw.get("speedMps", 5))
        if speed is None or not 0 < speed <= MAX_SPEED_MPS:
            return f"speedMps must be above 0 and at most {MAX_SPEED_MPS:g}"
        duration = number(raw.get("durationMs", 1000))
        if duration is None or not MIN_MOVE_MS <= duration <= MAX_MOVE_MS:
            return f"durationMs must be {MIN_MOVE_MS}-{MAX_MOVE_MS}"
        return Command(cid, kind, issued_at_ms, move=Move(**sticks, speed_mps=speed, duration_s=duration / 1000))

    if kind == "takeoff":
        alt = number(raw.get("altM", 10))
        if alt is None or not MIN_ALT_M <= alt <= MAX_ALT_M:
            return f"altM must be {MIN_ALT_M:g}-{MAX_ALT_M:g}"
        return Command(cid, kind, issued_at_ms, alt_m=alt)

    if kind == "goto":
        lat, lon = number(raw.get("lat")), number(raw.get("lon"))
        alt = number(raw.get("altM", 40.0))
        if lat is None or lon is None or not (-90 <= lat <= 90 and -180 <= lon <= 180):
            return "lat/lon missing or out of range"
        if alt is None or not MIN_ALT_M <= alt <= MAX_ALT_M:
            return f"altM must be {MIN_ALT_M:g}-{MAX_ALT_M:g}"
        if distance_m(home, (lat, lon)) > geofence_m:
            return "outside geofence"
        return Command(cid, kind, issued_at_ms, lat=lat, lon=lon, alt_m=alt)

    return Command(cid, kind, issued_at_ms)


Ack = Dict[str, Any]
# Applies a valid command; returns (result, reason). result: accepted | done | rejected.
Apply = Callable[[Command, float], Tuple[str, Optional[str]]]


class CommandBook:
    """Decodes commands, answers repeats with their first ack, and drops a
    `move` that was issued before the newest command already obeyed (a late
    QoS 1 redelivery must never replay an old stick position)."""

    def __init__(self, drone_id: str, keep: int = 500) -> None:
        self.drone_id = drone_id
        self.keep = keep
        self._acks: "OrderedDict[str, Ack]" = OrderedDict()
        self.newest_issued_ms: Optional[int] = None

    def handle(self, payload: bytes, now: float, home: Point, apply: Apply,
               geofence_m: float = GEOFENCE_M) -> Ack:
        try:
            raw = json.loads(payload, parse_constant=_reject_constant)
        except (ValueError, UnicodeDecodeError):
            return self.ack(None, "rejected", now, "not valid JSON")
        if not isinstance(raw, dict):
            return self.ack(None, "rejected", now, "not a JSON object")
        command_id = raw.get("commandId")
        if not isinstance(command_id, str) or not command_id:
            return self.ack(None, "rejected", now, "missing commandId")
        if command_id in self._acks:
            return self._acks[command_id]

        checked = validate(raw, now, home, geofence_m)
        if isinstance(checked, str):
            ack = self.ack(command_id, "rejected", now, checked)
        elif (checked.type == "move" and checked.issued_at_ms is not None
              and self.newest_issued_ms is not None and checked.issued_at_ms < self.newest_issued_ms):
            ack = self.ack(command_id, "rejected", now, "stale: a newer command was already obeyed")
        else:
            result, reason = apply(checked, now)
            if result != "rejected" and checked.issued_at_ms is not None:
                self.newest_issued_ms = max(self.newest_issued_ms or 0, checked.issued_at_ms)
            ack = self.ack(command_id, result, now, reason)

        self._acks[command_id] = ack
        while len(self._acks) > self.keep:
            self._acks.popitem(last=False)
        return ack

    def ack(self, command_id: Optional[str], result: str, now: float, reason: Optional[str] = None) -> Ack:
        ack: Ack = {"v": 1, "commandId": command_id, "droneId": self.drone_id,
                    "result": result, "createdAt": iso(now)}
        if reason:
            ack["reason"] = reason
        return ack


# ----------------------------------------------------------------- messages

class DroneMessages:
    """Telemetry, status and shadow messages. Needs these attributes:
    drone_id, lat, lon, alt_m, heading_deg, speed_mps, battery, status, seq,
    last_pilot_at, _last_telemetry, _last_shadow, _shadow_status, _shadow_battery."""

    drone_id: str
    lat: float
    lon: float
    alt_m: float
    heading_deg: float
    speed_mps: float
    battery: float
    status: str
    seq: int
    last_pilot_at: Optional[float]
    _last_telemetry: float
    _last_shadow: float
    _shadow_status: Optional[str]
    _shadow_battery: Optional[float]

    @property
    def position(self) -> Point:
        return (self.lat, self.lon)

    @property
    def airborne(self) -> bool:
        return self.status in AIRBORNE

    def pilot_active(self, now: float) -> bool:
        return self.last_pilot_at is not None and now - self.last_pilot_at < MANUAL_ACTIVE_S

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
        """On status change, a 5-point battery change, every 30 s in the air,
        or every 2 s while a pilot is flying it by hand."""
        since = now - self._last_shadow
        return (self._shadow_status != self.status
                or self._shadow_battery is None
                or abs(self.battery - self._shadow_battery) >= 5.0
                or (self.airborne and since >= 30.0)
                or (self.pilot_active(now) and since >= MANUAL_SHADOW_EVERY_S))

    def shadow_update(self, now: float) -> Dict[str, Any]:
        self._last_shadow, self._shadow_status, self._shadow_battery = now, self.status, self.battery
        return {"state": {"reported": {
            "status": self.status,
            "battery": int(self.battery),
            "lat": round(self.lat, 6),
            "lon": round(self.lon, 6),
            "altM": round(self.alt_m, 1),
            "headingDeg": round(self.heading_deg) % 360,
            "speedMps": round(self.speed_mps, 1),
            "lastSeen": iso(now),
        }}}

    def force_shadow(self) -> None:
        self._shadow_status = None
