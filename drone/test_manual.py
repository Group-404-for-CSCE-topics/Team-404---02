"""Manual flight from the controller, the dead-man rule, and the hardware
adapters.  python -m unittest  (from drone/)"""

import json
import math
import random
import unittest
from types import SimpleNamespace

from adapters.base import AdapterError, FlightAdapter, FlightState
from adapters.mavlink import (MAV_CMD_COMPONENT_ARM_DISARM, MAV_CMD_DO_SET_MODE, MAV_CMD_NAV_TAKEOFF,
                              MAV_FRAME_BODY_OFFSET_NED, VELOCITY_AND_YAW_RATE, MavlinkAdapter)
from adapters.serial_line import SerialLineAdapter
from dronecore import MANUAL_FLOOR_M, MAX_YAW_DEG_S
from hwdrone import HardwareDrone
from simdrone import AIRBORNE, DOCKED, GEOFENCE_M, HOVERING, IN_FLIGHT, SimDrone, distance_m, iso, offset

T0 = 1_763_290_000.0
HOME = (39.7392, -104.9903)  # any landing pad; sim.py takes it from --home
_ids = iter(range(1, 1_000_000))


def command(type, now=T0, ttl=3, **fields):
    """A command as the cloud sends it (backend/lambda/drone-control/commands.mjs)."""
    body = {"v": 1, "commandId": f"c{next(_ids)}", "type": type,
            "issuedAtMs": int(now * 1000), "expiresAt": iso(now + ttl)}
    body.update(fields)
    return json.dumps(body, separators=(",", ":")).encode()


def move(now=T0, **sticks):
    return command("move", now, speedMps=sticks.pop("speedMps", 5), durationMs=sticks.pop("durationMs", 1000), **sticks)


def run(drone, seconds, start, dt=0.25):
    t = start
    while t < start + seconds - 1e-9:
        t += dt
        drone.step(dt, t)
    return t


def flying_sim(alt=20.0):
    drone = SimDrone("SIM-01", HOME, rng=random.Random(1), auto_launch=False)
    ack = drone.handle_command(command("takeoff", altM=alt), T0)
    assert ack["result"] == "accepted", ack
    run(drone, 15, T0)
    return drone, T0 + 15


class SimManualFlight(unittest.TestCase):
    def test_manual_mode_waits_on_the_pad(self):
        drone = SimDrone("SIM-01", HOME, auto_launch=False)
        run(drone, 30, T0)
        self.assertEqual(drone.status, DOCKED)

    def test_takeoff_climbs_and_hovers_in_place(self):
        drone, _ = flying_sim(alt=20)
        self.assertEqual(drone.status, HOVERING)
        self.assertAlmostEqual(drone.alt_m, 20.0)
        self.assertLess(distance_m(drone.position, HOME), 0.5)

    def test_forward_flies_where_the_nose_points(self):
        drone, t = flying_sim()
        drone.heading_deg = 90  # east
        self.assertEqual(drone.handle_command(move(t, forward=1, speedMps=4), t)["result"], "accepted")
        start = drone.position
        run(drone, 0.75, t)
        north = (drone.lat - start[0]) * 111_320
        self.assertAlmostEqual(distance_m(start, drone.position), 3.0, delta=0.05)
        self.assertAlmostEqual(north, 0.0, delta=0.05)
        self.assertGreater(drone.lon, start[1])
        self.assertEqual(drone.status, IN_FLIGHT)

    def test_right_strafes_and_yaw_turns(self):
        drone, t = flying_sim()
        drone.heading_deg = 0  # nose north, so right = east
        drone.handle_command(move(t, right=1, yaw=1), t)
        start = drone.position
        run(drone, 0.5, t)
        self.assertGreater(drone.lon, start[1])
        self.assertAlmostEqual(drone.heading_deg, MAX_YAW_DEG_S * 0.5, delta=1e-6)

    def test_up_and_down_with_a_floor(self):
        drone, t = flying_sim(alt=10)
        drone.handle_command(move(t, up=1, durationMs=2000), t)
        t = run(drone, 1, t)
        self.assertAlmostEqual(drone.alt_m, 13.0, delta=0.01)
        for _ in range(10):  # hold "down" far longer than it takes to reach the floor
            drone.handle_command(move(t, up=-1, durationMs=2000), t)
            t = run(drone, 1, t)
        self.assertEqual(drone.alt_m, MANUAL_FLOOR_M)
        self.assertIn(drone.status, AIRBORNE)

    def test_dead_man_stops_the_drone_when_input_stops(self):
        drone, t = flying_sim()
        drone.handle_command(move(t, forward=1, durationMs=500), t)
        t = run(drone, 0.5, t)
        stopped_at = drone.position
        run(drone, 5, t)
        self.assertEqual(drone.position, stopped_at)
        self.assertEqual(drone.status, HOVERING)

    def test_a_held_stick_keeps_flying(self):
        drone, t = flying_sim()
        for _ in range(12):  # app sends every 250 ms
            drone.handle_command(move(t, forward=1, speedMps=5), t)
            t = run(drone, 0.25, t)
        self.assertEqual(drone.mode, "manual")
        self.assertAlmostEqual(distance_m(HOME, drone.position), 15.0, delta=0.1)

    def test_late_redelivery_of_old_stick_input_is_refused(self):
        drone, t = flying_sim()
        old = move(t, forward=1)
        drone.handle_command(command("hover", t + 1), t + 1)
        ack = drone.handle_command(old, t + 1.2)
        self.assertEqual((ack["result"], ack["reason"]), ("rejected", "stale: a newer command was already obeyed"))
        self.assertEqual(drone.mode, "hover")

    def test_stale_rule_never_blocks_safety_commands(self):
        drone, t = flying_sim()
        home = command("return_home", t)  # issued first…
        drone.handle_command(move(t + 0.5, forward=1), t + 0.5)  # …but a newer move arrives first
        self.assertEqual(drone.handle_command(home, t + 0.6)["result"], "accepted")

    def test_expired_stick_input_is_refused(self):
        drone, t = flying_sim()
        ack = drone.handle_command(move(t - 10, forward=1), t)
        self.assertEqual(ack["reason"], "expired")

    def test_geofence_stops_outbound_but_lets_the_pilot_fly_back(self):
        drone, t = flying_sim()
        drone.lat, drone.lon = offset(*HOME, GEOFENCE_M - 1, 0)
        drone.heading_deg = 0
        drone.handle_command(move(t, forward=1), t)
        run(drone, 0.75, t)
        self.assertLessEqual(distance_m(HOME, drone.position), GEOFENCE_M)
        drone.heading_deg = 180
        before = distance_m(HOME, drone.position)
        drone.handle_command(move(t + 1, forward=1), t + 1)
        run(drone, 0.5, t + 1)
        self.assertLess(distance_m(HOME, drone.position), before)

    def test_land_touches_down_where_it_is_and_stays_down(self):
        drone, t = flying_sim(alt=9)
        drone.handle_command(move(t, right=1, durationMs=2000), t)
        t = run(drone, 2, t)
        self.assertEqual(drone.handle_command(command("land", t), t)["result"], "accepted")
        t = run(drone, 10, t)
        self.assertEqual((drone.status, drone.alt_m), (DOCKED, 0.0))
        self.assertGreater(distance_m(HOME, drone.position), 5)
        run(drone, 60, t)
        self.assertEqual(drone.status, DOCKED)  # not on the pad: no charging, no relaunch

    def test_pilot_cannot_override_a_low_battery_return(self):
        drone, t = flying_sim()
        drone.battery = 30
        drone.step(0.25, t)
        self.assertEqual(drone.mode, "return")
        ack = drone.handle_command(move(t, forward=1), t)
        self.assertEqual(ack["reason"], "battery low: returning home")

    def test_move_and_land_rejected_on_the_ground(self):
        drone = SimDrone("SIM-01", HOME, auto_launch=False)
        self.assertEqual(drone.handle_command(move(forward=1), T0)["reason"], "on the ground: take off first")
        self.assertEqual(drone.handle_command(command("land"), T0)["reason"], "already on the ground")

    def test_bad_stick_values(self):
        drone, t = flying_sim()
        cases = {
            move(t, forward=1.5): "forward must be -1 to 1",
            move(t, yaw="left"): "yaw must be -1 to 1",
            move(t, speedMps=11): "speedMps must be above 0 and at most 10",
            move(t, durationMs=10_000): "durationMs must be 200-2000",
            command("takeoff", t, altM=200): "altM must be 5-120",
        }
        for payload, reason in cases.items():
            with self.subTest(reason=reason):
                self.assertEqual(drone.handle_command(payload, t)["reason"], reason)

    def test_shadow_every_two_seconds_while_a_pilot_flies(self):
        drone, t = flying_sim()
        drone.handle_command(move(t, forward=1), t)
        drone.shadow_update(t)
        self.assertFalse(drone.shadow_due(t + 1))
        self.assertTrue(drone.shadow_due(t + 2))
        drone.shadow_update(t + 20)  # pilot quiet for 20 s: back to every 30 s
        self.assertFalse(drone.shadow_due(t + 25))

    def test_shadow_carries_heading_and_speed_for_the_controller(self):
        drone, t = flying_sim()
        reported = drone.shadow_update(t)["state"]["reported"]
        self.assertIn("headingDeg", reported)
        self.assertIn("speedMps", reported)


# ------------------------------------------------------------ real hardware

class FakeAdapter(FlightAdapter):
    def __init__(self):
        self.calls = []
        self.s = FlightState(lat=HOME[0], lon=HOME[1], battery=90, has_position=True, home=HOME)
        self.refuse = None

    def _call(self, *call):
        if self.refuse:
            raise AdapterError(self.refuse)
        self.calls.append(call)

    def connect(self): pass
    def state(self): return FlightState(**vars(self.s))
    def takeoff(self, alt_m): self._call("takeoff", alt_m); self.s.in_air = True; self.s.alt_m = alt_m
    def land(self): self._call("land")
    def hold(self): self._call("hold")
    def return_home(self): self._call("rtl")
    def goto(self, lat, lon, alt_m): self._call("goto", lat, lon, alt_m)
    def set_velocity(self, f, r, u, y): self._call("vel", f, r, u, y)


class Hardware(unittest.TestCase):
    def setUp(self):
        self.fc = FakeAdapter()
        self.drone = HardwareDrone("MD-01", self.fc, max_speed_mps=4)
        self.drone.step(0.5, T0)

    def send(self, payload, now=T0):
        return self.drone.handle_command(payload, now)

    def airborne(self):
        self.send(command("takeoff", altM=12))
        self.drone.step(0.5, T0)

    def test_takeoff_reaches_the_flight_controller(self):
        self.assertEqual(self.send(command("takeoff", altM=12))["result"], "accepted")
        self.assertEqual(self.fc.calls, [("takeoff", 12.0)])
        self.drone.step(0.5, T0)
        self.assertIn(self.drone.status, AIRBORNE)

    def test_sticks_become_velocity_capped_at_the_airframe_limit(self):
        self.airborne()
        self.send(move(forward=1, right=-0.5, up=0.5, yaw=-1, speedMps=8))
        self.assertEqual(self.fc.calls[-1], ("vel", 4.0, -2.0, 1.5, -MAX_YAW_DEG_S))

    def test_dead_man_holds_when_input_stops(self):
        self.airborne()
        self.send(move(forward=1, durationMs=500))
        self.drone.step(0.25, T0 + 0.25)
        self.assertEqual(self.fc.calls[-1][0], "vel")
        self.drone.step(0.25, T0 + 0.5)
        self.assertEqual(self.fc.calls[-1], ("hold",))
        self.drone.step(0.25, T0 + 0.75)
        self.assertEqual(sum(1 for c in self.fc.calls if c == ("hold",)), 1)  # once, not every tick

    def test_centered_sticks_hold(self):
        self.airborne()
        self.send(move())
        self.assertEqual(self.fc.calls[-1], ("hold",))

    def test_flight_controller_refusals_reach_the_pilot(self):
        self.airborne()
        self.fc.refuse = "GPS glitch"
        ack = self.send(command("goto", lat=HOME[0], lon=HOME[1], altM=20))
        self.assertEqual((ack["result"], ack["reason"]), ("rejected", "GPS glitch"))

    def test_no_takeoff_without_gps_or_battery(self):
        self.fc.s.has_position = False
        self.drone.step(0.5, T0)
        self.assertEqual(self.send(command("takeoff"))["reason"], "no GPS fix yet")
        self.fc.s.has_position, self.fc.s.battery = True, 20
        self.drone.step(0.5, T0)
        self.assertEqual(self.send(command("takeoff"))["reason"], "battery below 30%")

    def test_outside_geofence_only_return_home_or_goto(self):
        self.airborne()
        self.fc.s.lat, self.fc.s.lon = offset(*HOME, GEOFENCE_M + 100, 0)
        self.drone.step(0.5, T0)
        self.assertEqual(self.send(move(forward=1))["reason"], "outside geofence: use return home")
        self.assertEqual(self.send(command("return_home"))["result"], "accepted")

    def test_payload_not_fitted(self):
        self.airborne()
        self.assertEqual(self.send(command("drop_payload"))["reason"], "this drone has no payload release")


class FakeMav:
    """Records what MavlinkAdapter sends instead of talking to a flight controller."""

    def __init__(self):
        self.target_system, self.target_component = 1, 1
        self.sent = []
        self.mav = SimpleNamespace(
            command_long_send=lambda *a: self.sent.append(("command_long",) + a),
            set_position_target_local_ned_send=lambda *a: self.sent.append(("local_ned",) + a),
            set_position_target_global_int_send=lambda *a: self.sent.append(("global_int",) + a))

    def mode_mapping(self):
        return {"GUIDED": 4, "LAND": 9, "RTL": 6}


def msg(kind, src=(1, 1), **fields):
    m = SimpleNamespace(**fields)
    m.get_type = lambda: kind
    m.get_srcSystem, m.get_srcComponent = (lambda: src[0]), (lambda: src[1])
    return m


class Mavlink(unittest.TestCase):
    def setUp(self):
        self.link = FakeMav()
        self.fc = MavlinkAdapter("fake", connection=self.link, arm_timeout_s=0.2)

    def test_velocity_is_body_frame_with_z_down_and_yaw_rate_in_radians(self):
        self.fc.set_velocity(2.0, -1.0, 0.5, 30.0)
        mode, velocity = self.link.sent
        self.assertEqual(mode[3], MAV_CMD_DO_SET_MODE)
        self.assertEqual(mode[6], 4)  # GUIDED
        frame, mask = velocity[4], velocity[5]
        self.assertEqual((frame, mask), (MAV_FRAME_BODY_OFFSET_NED, VELOCITY_AND_YAW_RATE))
        self.assertEqual(velocity[9:12], (2.0, -1.0, -0.5))
        self.assertAlmostEqual(velocity[16], math.radians(30))

    def test_mode_is_set_once_not_at_every_stick_update(self):
        for _ in range(4):
            self.fc.set_velocity(1, 0, 0, 0)
        self.assertEqual(sum(1 for s in self.link.sent if s[0] == "command_long"), 1)

    def test_takeoff_arms_first_and_reports_a_refusal(self):
        with self.assertRaises(AdapterError):
            self.fc.takeoff(10)  # never armed: no heartbeat says so
        self.assertEqual([s[3] for s in self.link.sent if s[0] == "command_long"],
                         [MAV_CMD_DO_SET_MODE, MAV_CMD_COMPONENT_ARM_DISARM])
        self.fc.on_message(msg("HEARTBEAT", base_mode=128, custom_mode=4))
        self.fc.takeoff(10)
        takeoff = self.link.sent[-1]
        self.assertEqual((takeoff[3], takeoff[11]), (MAV_CMD_NAV_TAKEOFF, 10))

    def test_state_from_telemetry(self):
        self.fc.on_message(msg("GLOBAL_POSITION_INT", lat=397392000, lon=-1049903000, relative_alt=12500,
                               vx=300, vy=400, hdg=9000))
        self.fc.on_message(msg("SYS_STATUS", battery_remaining=77))
        self.fc.on_message(msg("EXTENDED_SYS_STATE", landed_state=2))
        self.fc.on_message(msg("HEARTBEAT", src=(255, 190), base_mode=0, custom_mode=0))  # a GCS: ignored
        s = self.fc.state()
        self.assertEqual((s.lat, s.lon, s.alt_m, s.speed_mps, s.heading_deg, s.battery, s.in_air),
                         (39.7392, -104.9903, 12.5, 5.0, 90.0, 77.0, True))

    def test_unknown_mode_is_a_clear_refusal(self):
        self.link.mode_mapping = lambda: {}
        with self.assertRaisesRegex(AdapterError, "no GUIDED mode"):
            self.fc.hold()


class SerialLine(unittest.TestCase):
    def setUp(self):
        self.written = []
        self.fc = SerialLineAdapter("fake", link=SimpleNamespace(write=self.written.append))

    def test_commands_are_plain_lines(self):
        self.fc.takeoff(12)
        self.fc.set_velocity(2, -1.5, 0.5, -30)
        self.fc.goto(39.7392, -104.9903, 40)
        self.fc.hold()
        self.assertEqual(b"".join(self.written).decode().splitlines(), [
            "TAKEOFF 12.0",
            "VEL 2.00 -1.50 0.50 -30.00",
            "GOTO 39.7392000 -104.9903000 40.0",
            "HOLD",
        ])

    def test_state_lines_are_parsed_and_junk_ignored(self):
        self.fc.on_line("STATE 39.7392 -104.9903 12.5 370 3.2 64 1 1")
        self.fc.on_line(f"HOMEPOS {HOME[0]} {HOME[1]}")
        self.fc.on_line("STATE garbage")
        self.fc.on_line("ERR on the ground")
        s = self.fc.state()
        self.assertEqual((s.alt_m, s.heading_deg, s.battery, s.armed, s.in_air, s.home),
                         (12.5, 10.0, 64.0, True, True, (39.7392, -104.9903)))
        self.assertEqual(self.fc.last_error, "on the ground")


if __name__ == "__main__":
    unittest.main()
