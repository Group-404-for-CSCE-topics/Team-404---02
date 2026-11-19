#!/usr/bin/env python3
"""Simulated MercyDrones drone that talks to AWS IoT Core like a real one.

    python sim.py SIM-01 [--detections] [--certs ./certs]

Needs drone/certs/<droneId>/ from `npm run register-drone -- <droneId>` in
backend/. Publishes telemetry (1 Hz in the air), a retained online/offline
status with a Last Will, shadow updates, optional detections, and answers
commands. Watch it in the AWS console: IoT Core > MQTT test client >
subscribe to  mercy/#
"""

from __future__ import annotations

import argparse
import json
import queue
import signal
import sys
import threading
import time
from pathlib import Path
from typing import Any, Dict

from awscrt import mqtt5
from awsiot import mqtt5_client_builder

from simdrone import SimDrone

TICK_S = 0.5
OK_PUBACKS = {mqtt5.PubackReasonCode.SUCCESS, mqtt5.PubackReasonCode.NO_MATCHING_SUBSCRIBERS}


def dumps(message: Dict[str, Any]) -> str:
    return json.dumps(message, separators=(",", ":"))


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("drone_id", help="e.g. SIM-01 (must already be registered)")
    parser.add_argument("--certs", type=Path, default=Path(__file__).resolve().parent / "certs")
    parser.add_argument("--incident", help="incident ID (default: from config.json)")
    parser.add_argument("--detections", action="store_true", help="send fake fire/person detections")
    parser.add_argument("--detection-every", type=float, default=45.0, metavar="S",
                        help="mean seconds between detections (default 45)")
    parser.add_argument("--drain", type=float, default=0.2, metavar="PCT_PER_S",
                        help="battery drain in the air (default 0.2 %%/s, ~6 min flights)")
    args = parser.parse_args()

    folder = args.certs / args.drone_id
    try:
        config = json.loads((folder / "config.json").read_text())
    except FileNotFoundError:
        print(f"No {folder / 'config.json'}. Register first:\n"
              f"  cd backend && npm run register-drone -- {args.drone_id}", file=sys.stderr)
        return 1
    if config["droneId"] != args.drone_id:
        print(f"{folder} belongs to {config['droneId']}, not {args.drone_id}", file=sys.stderr)
        return 1

    incident = args.incident or config.get("incidentId", "default")
    drone = SimDrone(drone_id=args.drone_id, incident_id=incident, drain_per_s=args.drain,
                     detection_every_s=args.detection_every if args.detections else 0.0)

    base = f"mercy/{incident}/drones/{args.drone_id}"
    topics = {
        "telemetry": f"{base}/telemetry",
        "detections": f"{base}/detections",
        "status": f"{base}/status",
        "cmd": f"{base}/cmd",
        "ack": f"{base}/cmd/ack",
        "shadow": f"$aws/things/{args.drone_id}/shadow/name/state/update",
    }

    inbox: "queue.Queue[bytes]" = queue.Queue()
    connected = threading.Event()
    needs_setup = threading.Event()  # set on every (re)connect
    stopped = threading.Event()

    def on_publish(data: mqtt5.PublishReceivedData) -> None:
        if data.publish_packet.topic == topics["cmd"]:
            inbox.put(bytes(data.publish_packet.payload or b""))

    def on_success(_: mqtt5.LifecycleConnectSuccessData) -> None:
        print(f"connected to {config['endpoint']} as {args.drone_id}")
        connected.set()
        needs_setup.set()

    def on_failure(data: mqtt5.LifecycleConnectFailureData) -> None:
        print(f"connect failed: {data.exception} (check certs, policy, client ID)")

    def on_disconnect(data: mqtt5.LifecycleDisconnectData) -> None:
        connected.clear()
        reason = data.disconnect_packet.reason_string if data.disconnect_packet else data.exception
        print(f"disconnected: {reason}; retrying")

    will = mqtt5.PublishPacket(topic=topics["status"], payload=dumps(drone.status_message(online=False)),
                               qos=mqtt5.QoS.AT_LEAST_ONCE, retain=True)
    client = mqtt5_client_builder.mtls_from_path(
        endpoint=config["endpoint"],
        cert_filepath=str(folder / "certificate.pem.crt"),
        pri_key_filepath=str(folder / "private.pem.key"),
        client_id=args.drone_id,  # Must equal the thing name for the drone policy.
        keep_alive_interval_sec=30,  # Last Will fires ~45 s after the link dies.
        will=will,
        on_publish_received=on_publish,
        on_lifecycle_connection_success=on_success,
        on_lifecycle_connection_failure=on_failure,
        on_lifecycle_disconnection=on_disconnect,
        on_lifecycle_stopped=lambda _: stopped.set(),
    )

    def publish(name: str, message: Dict[str, Any], qos1: bool = False, retain: bool = False):
        packet = mqtt5.PublishPacket(topic=topics[name], payload=dumps(message), retain=retain,
                                     qos=mqtt5.QoS.AT_LEAST_ONCE if qos1 else mqtt5.QoS.AT_MOST_ONCE)
        future = client.publish(packet)
        if qos1:
            def check(f) -> None:
                try:
                    puback = f.result().puback
                    if puback and puback.reason_code not in OK_PUBACKS:
                        print(f"  {name} refused: {puback.reason_code.name} (is the drone policy attached?)")
                except Exception as error:  # noqa: BLE001 - report and keep flying
                    print(f"  {name} not delivered: {error}")
            future.add_done_callback(check)
        return future

    running = True

    def stop(*_: Any) -> None:
        nonlocal running
        running = False

    signal.signal(signal.SIGINT, stop)
    signal.signal(signal.SIGTERM, stop)

    client.start()
    print(f"{args.drone_id}: publishing under {base}/  (Ctrl+C to stop)")

    last_status = None
    last_print = 0.0
    previous = time.time()
    while running:
        time.sleep(TICK_S)
        now = time.time()
        dt, previous = now - previous, now

        if needs_setup.is_set() and connected.is_set():
            needs_setup.clear()
            # Clean sessions forget subscriptions, so subscribe on every connect.
            client.subscribe(mqtt5.SubscribePacket(subscriptions=[
                mqtt5.Subscription(topic_filter=topics["cmd"], qos=mqtt5.QoS.AT_LEAST_ONCE)]))
            publish("status", drone.status_message(online=True), qos1=True, retain=True)
            last_status = drone.status
            drone.force_shadow()

        while not inbox.empty():
            ack = drone.handle_command(inbox.get(), now)
            print(f"  command {ack['commandId']}: {ack['result']} {ack.get('reason', '')}")
            publish("ack", ack, qos1=True)

        drone.step(dt, now)

        if not connected.is_set():
            continue  # Telemetry from while we were offline is useless; don't queue it.

        if drone.status != last_status:
            publish("status", drone.status_message(online=True), qos1=True, retain=True)
            print(f"  status -> {drone.status}")
            last_status = drone.status
        if drone.telemetry_due(now):
            publish("telemetry", drone.telemetry(now))
        if drone.shadow_due(now):
            publish("shadow", drone.shadow_update(now), qos1=True)
        detection = drone.maybe_detection(dt, now)
        if detection:
            publish("detections", detection, qos1=True)
            print(f"  detection: {detection['type']} {detection['confidence']:.2f} "
                  f"at {detection['lat']:.5f}, {detection['lon']:.5f}")
        if now - last_print >= 10:
            last_print = now
            print(f"{drone.status:<9} battery {drone.battery:5.1f}%  alt {drone.alt_m:4.0f} m  "
                  f"{drone.lat:.5f}, {drone.lon:.5f}")

    print("stopping: marking offline")
    if connected.is_set():
        try:
            publish("status", drone.status_message(online=False), qos1=True, retain=True).result(5)
        except Exception as error:  # noqa: BLE001
            print(f"  couldn't publish offline status ({error}); the Last Will covers it")
    client.stop(mqtt5.DisconnectPacket())
    stopped.wait(5)
    return 0


if __name__ == "__main__":
    sys.exit(main())
