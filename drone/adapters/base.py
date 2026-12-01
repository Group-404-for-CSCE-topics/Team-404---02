"""The one interface a real drone has to implement to be flown from the app.

    App controller → AWS (API Gateway → Lambda → IoT Core) → agent.py on the
    companion computer → HardwareDrone → FlightAdapter → flight controller

HardwareDrone (hwdrone.py) has already checked every command (expiry,
limits, geofence, dead-man timer) before it calls an adapter, so an adapter
only translates. Two come with the repo:

- adapters.mavlink.MavlinkAdapter      ArduPilot (Pixhawk etc.), also ArduPilot SITL
- adapters.serial_line.SerialLineAdapter  custom Arduino firmware, plain text over USB/UART
                                        (protocol in that file; sketch in drone/arduino/)

For anything else (DJI SDK, Crazyflie, a PX4 offboard bridge…) subclass
FlightAdapter and pass it to HardwareDrone; agent.py and AWS don't change.
"""

from __future__ import annotations

from abc import ABC, abstractmethod
from dataclasses import dataclass
from typing import Optional, Tuple


class AdapterError(Exception):
    """The flight controller refused or can't do it. The message becomes the
    ack's `reason`, so the pilot sees it in the app."""


@dataclass
class FlightState:
    lat: float = 0.0
    lon: float = 0.0
    alt_m: float = 0.0  # above takeoff point
    heading_deg: float = 0.0  # 0 = north, clockwise
    speed_mps: float = 0.0  # ground speed
    battery: Optional[float] = None  # percent; None = unknown
    armed: bool = False
    in_air: bool = False
    charging: bool = False
    home: Optional[Tuple[float, float]] = None  # where return_home goes
    has_position: bool = False  # False until the first GPS fix


class FlightAdapter(ABC):
    """Translate MercyDrones commands to one kind of flight controller.

    Every method must return quickly (the agent loop ticks twice a second);
    start long actions and let the flight controller finish them.
    """

    @abstractmethod
    def connect(self) -> None:
        """Open the link. May block until the flight controller answers."""

    @abstractmethod
    def state(self) -> FlightState:
        """Latest known state. Called every tick; must not block."""

    @abstractmethod
    def takeoff(self, alt_m: float) -> None:
        """Arm and climb to alt_m above the current point, then hold there."""

    @abstractmethod
    def land(self) -> None:
        """Descend and land where it is."""

    @abstractmethod
    def hold(self) -> None:
        """Stop moving and hold position and altitude (hover)."""

    @abstractmethod
    def return_home(self) -> None:
        """Fly back to home and land (the flight controller's RTL)."""

    @abstractmethod
    def goto(self, lat: float, lon: float, alt_m: float) -> None:
        """Fly to a point and hold there."""

    @abstractmethod
    def set_velocity(self, forward_mps: float, right_mps: float, up_mps: float, yaw_deg_s: float) -> None:
        """Manual flight: body-frame velocity (forward = where the nose points)
        and turn rate (positive = clockwise seen from above). Called up to
        4 times a second while the pilot holds a stick; HardwareDrone calls
        hold() when the input stops."""

    def drop_payload(self) -> None:
        raise AdapterError("this drone has no payload release")

    def close(self) -> None:
        """Release the link. Optional."""
