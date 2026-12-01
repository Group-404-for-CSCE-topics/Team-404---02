"""Custom flight-controller firmware (e.g. an Arduino) over a serial line.

    python agent.py MD-01 --serial /dev/ttyACM0 --baud 115200

Needs `pip install -r requirements-hardware.txt` (pyserial). The firmware
side is drone/arduino/mercy_link/mercy_link.ino: fill in its hook functions.

Protocol: ASCII, one message per line ending in \\n, fields split by spaces,
decimal points, no units in the text.

Companion computer → flight controller
    TAKEOFF <alt_m>
    LAND
    HOLD                                   stop and hover in place
    HOME                                   return to launch point and land
    GOTO <lat> <lon> <alt_m>
    VEL <forward_mps> <right_mps> <up_mps> <yaw_deg_s>
                                           body frame; sent up to 4x/s while a
                                           stick is held. The firmware must
                                           HOLD by itself if no VEL arrives
                                           for 1.5 s (its own dead-man).
    DROP                                   release the payload

Flight controller → companion computer
    STATE <lat> <lon> <alt_m> <heading_deg> <speed_mps> <battery_pct> <armed 0|1> <in_air 0|1>
                                           at least 2x/s; battery_pct -1 = unknown;
                                           lat/lon 0 0 = no GPS fix yet
    HOMEPOS <lat> <lon>                    once a home point is set
    ERR <text>                             a command was refused; shown in the agent log
    anything else                          printed to the agent log (debug)
"""

from __future__ import annotations

import threading
from typing import Any, Optional

from adapters.base import FlightAdapter, FlightState


class SerialLineAdapter(FlightAdapter):
    def __init__(self, port: str, baud: int = 115200, link: Any = None) -> None:
        self.port, self.baud = port, baud
        self.link = link  # tests pass a fake with write()/readline(); connect() opens a real port
        self._state = FlightState()
        self._lock = threading.Lock()
        self._stop = threading.Event()
        self.last_error: Optional[str] = None

    def connect(self) -> None:
        if self.link is None:
            try:
                import serial  # optional dependency (pyserial)
            except ImportError as error:
                raise SystemExit("pyserial is missing: pip install -r requirements-hardware.txt") from error
            self.link = serial.Serial(self.port, self.baud, timeout=1)
            print(f"opened {self.port} at {self.baud} baud")
        threading.Thread(target=self._read_forever, name="serial-reader", daemon=True).start()

    def close(self) -> None:
        self._stop.set()

    def _read_forever(self) -> None:
        while not self._stop.is_set():
            raw = self.link.readline()
            if raw:
                self.on_line(raw.decode("ascii", "replace").strip())

    def on_line(self, line: str) -> None:
        """Folds one line from the firmware into the state. Public so tests can feed it."""
        parts = line.split()
        if not parts:
            return
        try:
            if parts[0] == "STATE" and len(parts) == 9:
                lat, lon, alt, heading, speed, battery = map(float, parts[1:7])
                armed, in_air = parts[7] == "1", parts[8] == "1"
                with self._lock:
                    s = self._state
                    s.lat, s.lon, s.alt_m, s.heading_deg, s.speed_mps = lat, lon, alt, heading % 360, speed
                    s.battery = None if battery < 0 else battery
                    s.armed, s.in_air = armed, in_air
                    s.has_position = not (lat == 0 and lon == 0)
                return
            if parts[0] == "HOMEPOS" and len(parts) == 3:
                with self._lock:
                    self._state.home = (float(parts[1]), float(parts[2]))
                return
        except ValueError:
            pass
        if parts[0] == "ERR":
            self.last_error = line[4:]
            print(f"  flight controller: {self.last_error}")
        else:
            print(f"  flight controller says: {line}")

    def state(self) -> FlightState:
        with self._lock:
            return FlightState(**vars(self._state))

    def _send(self, *fields: str) -> None:
        self.link.write((" ".join(fields) + "\n").encode("ascii"))

    def takeoff(self, alt_m: float) -> None:
        self._send("TAKEOFF", f"{alt_m:.1f}")

    def land(self) -> None:
        self._send("LAND")

    def hold(self) -> None:
        self._send("HOLD")

    def return_home(self) -> None:
        self._send("HOME")

    def goto(self, lat: float, lon: float, alt_m: float) -> None:
        self._send("GOTO", f"{lat:.7f}", f"{lon:.7f}", f"{alt_m:.1f}")

    def set_velocity(self, forward_mps: float, right_mps: float, up_mps: float, yaw_deg_s: float) -> None:
        self._send("VEL", *(f"{v:.2f}" for v in (forward_mps, right_mps, up_mps, yaw_deg_s)))

    def drop_payload(self) -> None:
        self._send("DROP")
