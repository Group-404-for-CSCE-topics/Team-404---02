"""python -m unittest  (from drone/)"""

import json
import random
import re
import unittest

from simdrone import (AIRBORNE, CHARGING, DOCKED, GEOFENCE_M, HOVERING, IN_FLIGHT, SimDrone,
                      distance_m, iso, offset)

T0 = 1_763_290_000.0
HOME = (39.7392, -104.9903)  # any landing pad; sim.py takes it from --home
ISO_WHOLE_SECONDS = re.compile(r"^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ$")


def command(**fields):
    base = {"v": 1, "commandId": "c1", "expiresAt": iso(T0 + 60)}
    base.update(fields)
    return json.dumps(base).encode()


def run(drone, seconds, start=T0, dt=0.5):
    t = start
    while t < start + seconds:
        t += dt
        drone.step(dt, t)
    return t


class Flight(unittest.TestCase):
    def setUp(self):
        self.drone = SimDrone("SIM-01", HOME, rng=random.Random(7))

    def test_takes_off_from_a_full_battery_and_patrols_the_site(self):
        run(self.drone, 120)
        self.assertIn(self.drone.status, AIRBORNE)
        self.assertAlmostEqual(self.drone.alt_m, 40.0)
        self.assertLess(distance_m(self.drone.position, self.drone.site), 260)

    def test_low_battery_returns_home_lands_and_charges(self):
        # Default drain: 35 % must be enough to get home from the far side of the orbit.
        t = run(self.drone, 10)
        self.assertIn(self.drone.status, AIRBORNE)
        while self.drone.status in AIRBORNE and t < T0 + 2000:
            t = run(self.drone, 0.5, start=t)
        self.assertEqual(self.drone.status, DOCKED)  # landed; charging starts next step
        self.assertGreater(self.drone.battery, 0)
        run(self.drone, 1, start=t)
        self.assertEqual(self.drone.status, CHARGING)
        t += 1
        self.assertLess(distance_m(self.drone.position, HOME), 3.1)
        self.assertEqual(self.drone.alt_m, 0.0)
        run(self.drone, 120, start=t)  # charged, so off it goes again
        self.assertIn(self.drone.status, AIRBORNE)

    def test_never_flies_faster_than_cruise(self):
        previous, t = self.drone.position, T0
        for _ in range(400):
            t += 0.5
            self.drone.step(0.5, t)
            self.assertLessEqual(distance_m(previous, self.drone.position), 6.0 * 0.5 + 1e-6)
            previous = self.drone.position


class Messages(unittest.TestCase):
    def setUp(self):
        self.drone = SimDrone("SIM-01", HOME, rng=random.Random(1), detection_every_s=1.0)
        run(self.drone, 30)

    def test_telemetry_matches_the_wire_format_and_stays_small(self):
        message = self.drone.telemetry(T0)
        self.assertEqual(set(message), {"v", "droneId", "ts", "seq", "lat", "lon", "altM",
                                        "headingDeg", "speedMps", "battery", "status"})
        self.assertIn(message["status"], {"in_flight", "hovering", "docked", "charging"})
        self.assertIsInstance(message["battery"], int)
        self.assertLess(len(json.dumps(message, separators=(",", ":"))), 400)  # IoT bills per 5 KB

    def test_seq_increases(self):
        self.assertLess(self.drone.telemetry(T0)["seq"], self.drone.telemetry(T0 + 1)["seq"])

    def test_dates_are_whole_second_iso(self):
        self.assertRegex(iso(T0 + 0.987), ISO_WHOLE_SECONDS)
        detection = None
        t = T0
        while detection is None:
            t += 0.5
            detection = self.drone.maybe_detection(0.5, t)
        self.assertRegex(detection["createdAt"], ISO_WHOLE_SECONDS)
        self.assertIn(detection["type"], {"person", "fire", "smoke"})
        self.assertRegex(self.drone.shadow_update(T0)["state"]["reported"]["lastSeen"], ISO_WHOLE_SECONDS)

    def test_no_detections_on_the_ground_or_when_disabled(self):
        self.assertIsNone(SimDrone("X", HOME, detection_every_s=0.001).maybe_detection(1, T0))
        quiet = SimDrone("X", HOME, detection_every_s=0)
        quiet.take_off()
        self.assertIsNone(quiet.maybe_detection(1, T0))

    def test_shadow_only_on_change_battery_step_or_30s(self):
        self.drone.shadow_update(T0)
        self.drone.status = IN_FLIGHT
        self.drone.shadow_update(T0)
        self.assertFalse(self.drone.shadow_due(T0 + 10))
        self.assertTrue(self.drone.shadow_due(T0 + 30))
        self.drone.battery -= 5
        self.assertTrue(self.drone.shadow_due(T0 + 1))

    def test_offline_status_has_no_flight_status(self):
        self.assertEqual(self.drone.status_message(False), {"v": 1, "droneId": "SIM-01", "online": False})


class Commands(unittest.TestCase):
    def setUp(self):
        self.drone = SimDrone("SIM-01", HOME, rng=random.Random(3))
        self.drone.take_off()

    def ack(self, payload, now=T0):
        return self.drone.handle_command(payload, now)

    def test_goto_flies_there_and_hovers(self):
        lat, lon = offset(*HOME, 300, 100)
        self.assertEqual(self.ack(command(type="goto", lat=lat, lon=lon, altM=30))["result"], "accepted")
        run(self.drone, 120)
        self.assertLess(distance_m(self.drone.position, (lat, lon)), 3.1)
        self.assertEqual(self.drone.status, HOVERING)
        self.assertAlmostEqual(self.drone.alt_m, 30.0)

    def test_return_home_lands_and_stays_down_until_a_goto(self):
        run(self.drone, 60)
        self.assertEqual(self.ack(command(type="return_home"))["result"], "accepted")
        run(self.drone, 300, start=T0 + 60)
        self.assertEqual(self.drone.status, DOCKED)  # charged, but not relaunched
        self.assertLess(distance_m(self.drone.position, HOME), 3.1)
        ack = self.ack(command(commandId="c2", type="goto", lat=self.drone.site[0], lon=self.drone.site[1],
                               expiresAt=iso(T0 + 400)), T0 + 360)
        self.assertEqual(ack["result"], "accepted")
        self.assertIn(self.drone.status, AIRBORNE)

    def test_rejections(self):
        far = offset(*HOME, GEOFENCE_M + 50, 0)
        cases = {
            b"not json": "not valid JSON",
            b"[1]": "not a JSON object",
            b'{"v":1}': "missing commandId",
            command(v=2, type="hover"): "unsupported version",
            command(type="hover", expiresAt="2026-11-16T18:20:31.500Z"): "missing or malformed expiresAt",
            command(type="hover", expiresAt=iso(T0 - 1)): "expired",
            command(type="goto", lat=far[0], lon=far[1]): "outside geofence",
            command(type="goto", lat=True, lon=0): "lat/lon missing or out of range",
            b'{"v":1,"commandId":"c1","expiresAt":"2030-01-01T00:00:00Z","type":"goto","lat":NaN,"lon":0}':
                "not valid JSON",
            command(type="goto", lat=HOME[0], lon=HOME[1], altM=500): "altM must be 5-120",
            command(type="video_start"): "no camera in the simulator",
            command(type="self_destruct"): "unknown command type",
        }
        for payload, reason in cases.items():
            with self.subTest(reason=reason):
                fresh = SimDrone("SIM-01", HOME)
                fresh.take_off()
                ack = fresh.handle_command(payload, T0)
                self.assertEqual((ack["result"], ack["reason"]), ("rejected", reason))

    def test_ground_only_rejections(self):
        grounded = SimDrone("SIM-01", HOME)
        self.assertEqual(grounded.handle_command(command(type="return_home"), T0)["reason"], "already on the ground")

    def test_redelivered_command_returns_the_same_ack_and_is_not_reapplied(self):
        first = self.ack(command(type="hover"))
        self.drone.mode = "patrol"
        again = self.ack(command(type="hover"), T0 + 5)
        self.assertEqual(first, again)
        self.assertEqual(self.drone.mode, "patrol")


if __name__ == "__main__":
    unittest.main()
