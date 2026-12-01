"""ArduPilot over MAVLink (Pixhawk, Cube, Matek… or ArduPilot SITL on a laptop).

    python agent.py MD-01 --mavlink /dev/ttyAMA0 --baud 921600     # Pi on TELEM2
    python agent.py SIM-02 --mavlink udpin:0.0.0.0:14550           # ArduPilot SITL

Needs `pip install -r requirements-hardware.txt` (pymavlink).

Manual flight uses GUIDED mode velocity targets in the body frame
(SET_POSITION_TARGET_LOCAL_NED, MAV_FRAME_BODY_OFFSET_NED). ArduPilot itself
stops if no new target arrives within 3 s, on top of our own 1 s dead-man.
Keep the flight controller's own geofence (FENCE_*) and failsafes on: they
are the real safety net, not this code.

PX4 uses different mode names (OFFBOARD, AUTO.LAND, AUTO.RTL) and needs a
steady setpoint stream before OFFBOARD; change MODES and test in PX4 SITL
before flying.
"""

from __future__ import annotations

import math
import threading
import time
from typing import Any, Dict, Optional

from adapters.base import AdapterError, FlightAdapter, FlightState

# MAVLink constants, written out so this file (and its tests) load without pymavlink.
MAV_CMD_NAV_TAKEOFF = 22
MAV_CMD_DO_SET_MODE = 176
MAV_CMD_DO_SET_SERVO = 183
MAV_CMD_COMPONENT_ARM_DISARM = 400
MAV_CMD_SET_MESSAGE_INTERVAL = 511
MAV_MODE_FLAG_CUSTOM_MODE_ENABLED = 1
MAV_MODE_FLAG_SAFETY_ARMED = 128
MAV_FRAME_GLOBAL_RELATIVE_ALT_INT = 6
MAV_FRAME_BODY_OFFSET_NED = 9
MAV_LANDED_STATE_ON_GROUND = 1

# Which fields of a SET_POSITION_TARGET_* message to *ignore* (bit set = ignored).
_IGNORE_POS, _IGNORE_VEL, _IGNORE_ACC, _IGNORE_YAW, _IGNORE_YAW_RATE = 0b111, 0b111 << 3, 0b111 << 6, 1 << 10, 1 << 11
VELOCITY_AND_YAW_RATE = _IGNORE_POS | _IGNORE_ACC | _IGNORE_YAW  # = 1479
POSITION_ONLY = _IGNORE_VEL | _IGNORE_ACC | _IGNORE_YAW | _IGNORE_YAW_RATE  # = 3576

# Message IDs to ask the flight controller for, and how often (Hz).
STREAMS = {33: 5.0,   # GLOBAL_POSITION_INT
           1: 1.0,    # SYS_STATUS
           245: 1.0,  # EXTENDED_SYS_STATE
           242: 0.2}  # HOME_POSITION

MODES = {"guided": "GUIDED", "land": "LAND", "rtl": "RTL"}


class MavlinkAdapter(FlightAdapter):
    def __init__(self, url: str, baud: int = 57600, payload_servo: Optional[int] = None,
                 payload_pwm: int = 1900, arm_timeout_s: float = 5.0, connection: Any = None) -> None:
        self.url, self.baud = url, baud
        self.payload_servo, self.payload_pwm = payload_servo, payload_pwm
        self.arm_timeout_s = arm_timeout_s
        self.m = connection  # tests pass a fake; connect() makes a real one
        self._state = FlightState()
        self._landed_state: Optional[int] = None
        self._mode: Optional[int] = None
        self._lock = threading.Lock()
        self._stop = threading.Event()
        self._reader: Optional[threading.Thread] = None

    # ------------------------------------------------------------- link

    def connect(self) -> None:
        if self.m is None:
            try:
                from pymavlink import mavutil  # optional dependency
            except ImportError as error:
                raise SystemExit("pymavlink is missing: pip install -r requirements-hardware.txt") from error
            self.m = mavutil.mavlink_connection(self.url, baud=self.baud, source_system=255)
            print(f"waiting for a MAVLink heartbeat on {self.url}…")
            if self.m.wait_heartbeat(timeout=30) is None:
                raise SystemExit(f"no heartbeat from a flight controller on {self.url}")
            print(f"flight controller: system {self.m.target_system}, component {self.m.target_component}")
        for message_id, hz in STREAMS.items():
            self._command(MAV_CMD_SET_MESSAGE_INTERVAL, message_id, 1_000_000 / hz)
        self._reader = threading.Thread(target=self._read_forever, name="mavlink-reader", daemon=True)
        self._reader.start()

    def close(self) -> None:
        self._stop.set()

    def _read_forever(self) -> None:
        while not self._stop.is_set():
            message = self.m.recv_match(blocking=True, timeout=1)
            if message is not None:
                self.on_message(message)

    def on_message(self, msg: Any) -> None:
        """Folds one MAVLink message into the state. Public so tests can feed it."""
        kind = msg.get_type()
        with self._lock:
            s = self._state
            if kind == "GLOBAL_POSITION_INT":
                s.lat, s.lon = msg.lat / 1e7, msg.lon / 1e7
                s.alt_m = msg.relative_alt / 1000
                s.speed_mps = math.hypot(msg.vx, msg.vy) / 100
                if msg.hdg != 65535:
                    s.heading_deg = msg.hdg / 100
                s.has_position = not (msg.lat == 0 and msg.lon == 0)
            elif kind == "SYS_STATUS":
                s.battery = None if msg.battery_remaining < 0 else float(msg.battery_remaining)
            elif kind == "HEARTBEAT" and msg.get_srcSystem() == self.m.target_system \
                    and msg.get_srcComponent() == self.m.target_component:
                s.armed = bool(msg.base_mode & MAV_MODE_FLAG_SAFETY_ARMED)
                self._mode = msg.custom_mode
            elif kind == "EXTENDED_SYS_STATE":
                self._landed_state = msg.landed_state or None  # 0 = undefined
            elif kind == "HOME_POSITION":
                s.home = (msg.latitude / 1e7, msg.longitude / 1e7)
            if self._landed_state is not None:
                s.in_air = self._landed_state != MAV_LANDED_STATE_ON_GROUND
            else:
                s.in_air = s.armed and s.alt_m > 0.5

    def state(self) -> FlightState:
        with self._lock:
            return FlightState(**vars(self._state))

    # --------------------------------------------------------- commands

    def takeoff(self, alt_m: float) -> None:
        self._set_mode("guided")
        self._command(MAV_CMD_COMPONENT_ARM_DISARM, 1)
        deadline = time.monotonic() + self.arm_timeout_s
        while not self.state().armed:
            if time.monotonic() > deadline:
                raise AdapterError("flight controller did not arm (check pre-arm messages in your GCS)")
            time.sleep(0.1)
        self._command(MAV_CMD_NAV_TAKEOFF, 0, 0, 0, 0, 0, 0, alt_m)

    def land(self) -> None:
        self._set_mode("land")

    def hold(self) -> None:
        # Zero velocity in GUIDED holds position and keeps GUIDED for the next stick input.
        self._set_mode("guided")
        self._velocity(0, 0, 0, 0)

    def return_home(self) -> None:
        self._set_mode("rtl")

    def goto(self, lat: float, lon: float, alt_m: float) -> None:
        self._set_mode("guided")
        self.m.mav.set_position_target_global_int_send(
            0, self.m.target_system, self.m.target_component, MAV_FRAME_GLOBAL_RELATIVE_ALT_INT, POSITION_ONLY,
            int(lat * 1e7), int(lon * 1e7), alt_m, 0, 0, 0, 0, 0, 0, 0, 0)

    def set_velocity(self, forward_mps: float, right_mps: float, up_mps: float, yaw_deg_s: float) -> None:
        self._set_mode("guided")
        self._velocity(forward_mps, right_mps, up_mps, yaw_deg_s)

    def drop_payload(self) -> None:
        if self.payload_servo is None:
            raise AdapterError("no payload servo configured (agent.py --payload-servo N)")
        self._command(MAV_CMD_DO_SET_SERVO, self.payload_servo, self.payload_pwm)

    # ---------------------------------------------------------- helpers

    def _velocity(self, forward: float, right: float, up: float, yaw_deg_s: float) -> None:
        # NED: z points down, so climbing is negative.
        self.m.mav.set_position_target_local_ned_send(
            0, self.m.target_system, self.m.target_component, MAV_FRAME_BODY_OFFSET_NED, VELOCITY_AND_YAW_RATE,
            0, 0, 0, forward, right, -up, 0, 0, 0, 0, math.radians(yaw_deg_s))

    def _set_mode(self, which: str) -> None:
        name = MODES[which]
        mapping: Dict[str, int] = self.m.mode_mapping() or {}
        if name not in mapping:
            raise AdapterError(f"flight controller has no {name} mode")
        if self._mode == mapping[name]:
            return  # Already there; don't flood the link at 4 Hz.
        self._command(MAV_CMD_DO_SET_MODE, MAV_MODE_FLAG_CUSTOM_MODE_ENABLED, mapping[name])
        self._mode = mapping[name]  # Assume it took; the next heartbeat corrects us if not.

    def _command(self, command: int, *params: float) -> None:
        p = list(params) + [0] * (7 - len(params))
        self.m.mav.command_long_send(self.m.target_system, self.m.target_component, command, 0, *p)
