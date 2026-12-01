"""A real drone: the same messages and command rules as SimDrone, with the
flying done by a FlightAdapter (adapters/). agent.py connects it to AWS.

Order of checks for every command from the cloud:
  CommandBook (JSON, repeats, expiry, limits, geofence, stale stick input)
  → this class (is it airborne? battery? already flying?)
  → the adapter (the flight controller can still refuse; the reason goes back to the pilot)
and the dead-man in step(): a stick input lasts durationMs, then hold().
"""

from __future__ import annotations

from typing import Any, Dict, Optional, Tuple

from adapters.base import AdapterError, FlightAdapter
from dronecore import (CHARGING, DOCKED, GEOFENCE_M, HOVERING, IN_FLIGHT, MANUAL_FLOOR_M, Command, CommandBook,
                       DroneMessages, distance_m)

MIN_TAKEOFF_BATTERY = 30.0
HOVER_BELOW_MPS = 0.3  # slower than this counts as hovering


class HardwareDrone(DroneMessages):
    def __init__(self, drone_id: str, adapter: FlightAdapter, incident_id: str = "default",
                 geofence_m: float = GEOFENCE_M, max_speed_mps: float = 5.0) -> None:
        self.drone_id, self.adapter, self.incident_id = drone_id, adapter, incident_id
        self.geofence_m = geofence_m
        # The app may ask for up to 10 m/s; a real airframe can be capped lower here.
        self.max_speed_mps = max_speed_mps
        self.book = CommandBook(drone_id)

        self.lat = self.lon = self.alt_m = self.heading_deg = self.speed_mps = 0.0
        self.battery = 0.0
        self.status = DOCKED
        self.home: Optional[Tuple[float, float]] = None
        self.has_position = False
        self.seq = 0
        self.manual_until: Optional[float] = None
        self.last_pilot_at: Optional[float] = None
        self._last_telemetry = self._last_shadow = float("-inf")
        self._shadow_status: Optional[str] = None
        self._shadow_battery: Optional[float] = None

    # ------------------------------------------------------------- state

    def step(self, dt: float, now: float) -> None:
        s = self.adapter.state()
        self.lat, self.lon, self.alt_m = s.lat, s.lon, s.alt_m
        self.heading_deg, self.speed_mps = s.heading_deg, s.speed_mps
        self.has_position = s.has_position
        if s.battery is not None:
            self.battery = s.battery
        if s.home is not None:
            self.home = s.home
        elif self.home is None and s.has_position and not s.in_air:
            self.home = (s.lat, s.lon)  # first fix on the ground stands in until the FC reports one
        if s.in_air:
            self.status = HOVERING if s.speed_mps < HOVER_BELOW_MPS else IN_FLIGHT
        else:
            self.status = CHARGING if s.charging else DOCKED

        # Dead-man: the last stick input has run out and nothing newer came.
        if self.manual_until is not None and now >= self.manual_until:
            self.manual_until = None
            try:
                self.adapter.hold()
            except AdapterError as error:
                print(f"  dead-man hold failed: {error}")

    def maybe_detection(self, dt: float, now: float) -> Optional[Dict[str, Any]]:
        """Hook for the on-board detection pipeline (plan §10 step 7). Return a
        detection message (see SimDrone.maybe_detection for the shape) or None."""
        return None

    # ---------------------------------------------------------- commands

    def handle_command(self, payload: bytes, now: float) -> Dict[str, Any]:
        home = self.home or self.position
        return self.book.handle(payload, now, home, self._apply, self.geofence_m)

    def _apply(self, command: Command, now: float) -> Tuple[str, Optional[str]]:
        kind = command.type
        if kind in ("move", "hover", "land", "takeoff"):
            self.last_pilot_at = now
        try:
            return self._run(command, now)
        except AdapterError as error:
            return "rejected", str(error)

    def _run(self, command: Command, now: float) -> Tuple[str, Optional[str]]:
        kind, a = command.type, self.adapter
        if kind == "takeoff":
            if self.airborne:
                return "rejected", "already flying"
            if not self.has_position:
                return "rejected", "no GPS fix yet"
            if self.battery < MIN_TAKEOFF_BATTERY:
                return "rejected", f"battery below {MIN_TAKEOFF_BATTERY:g}%"
            a.takeoff(float(command.alt_m or 10))
            return "accepted", None

        if not self.airborne:
            return "rejected", "on the ground: take off first"

        if kind == "move":
            m = command.move
            assert m is not None
            home = self.home or self.position
            if distance_m(home, self.position) > self.geofence_m:
                return "rejected", "outside geofence: use return home"
            scale = min(1.0, self.max_speed_mps / m.speed_mps)
            up = m.up_mps if self.alt_m > MANUAL_FLOOR_M or m.up_mps > 0 else 0.0
            if m.is_still:
                a.hold()
                self.manual_until = None
            else:
                a.set_velocity(m.forward_mps * scale, m.right_mps * scale, up, m.yaw_deg_s)
                self.manual_until = now + m.duration_s
            return "accepted", None

        self.manual_until = None  # any other command ends manual flight
        if kind == "hover":
            a.hold()
        elif kind == "land":
            a.land()
        elif kind == "return_home":
            a.return_home()
        elif kind == "goto":
            a.goto(float(command.lat), float(command.lon), float(command.alt_m))
        elif kind == "drop_payload":
            a.drop_payload()
            return "done", None
        else:
            return "rejected", f"{kind} is not supported on this drone yet"
        return "accepted", None
