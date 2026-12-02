# MercyDrones Backend Plan (AWS)

How the drones and the iOS app find each other and exchange position, video,
fire/person detections, map pins, the incident log, and commands.

Status: **Phase 1, the drone controller (step 8), and incidents and roles
built** (incident clock, missions, shared map and log sync, Incident/Field
Commander roles, team codes, Emergency takeover; see
[backend/README.md](../backend/README.md) "Roles, incidents and missions" and
`drone/sim.py`). Region: **us-west-2** by default (override with `-c region=`).
Everything lives in one region and one CDK app.

---

## 1. Design in one picture

```mermaid
flowchart LR
  subgraph Drone["Drone"]
    FC["Flight controller<br/>(Arduino / ArduPilot)"]
    CC["Companion computer<br/>Pi 5 or Jetson Orin Nano<br/>RGB + thermal cameras<br/>on-board detection"]
    FC <-- serial / MAVLink --> CC
  end

  subgraph AWS["AWS (us-west-2)"]
    IOT["IoT Core<br/>MQTT broker + Device Shadow"]
    KVS["Kinesis Video Streams<br/>WebRTC signaling + TURN"]
    RULE["IoT Rules"]
    L["Lambda (arm64)"]
    DDB[("DynamoDB")]
    S3[("S3<br/>detection snapshots")]
    API["API Gateway<br/>HTTP API"]
    COG["Cognito<br/>User Pool + Identity Pool"]
    SNS["SNS mobile push<br/>(APNs)"]
  end

  subgraph App["iOS app"]
    APP["MercyDrones"]
  end

  CC -- "MQTT/TLS, X.509 cert<br/>telemetry, detections, acks" --> IOT
  IOT -- "commands" --> CC
  CC -- "WebRTC video (peer-to-peer or TURN)" --> APP
  CC <-- signaling --> KVS
  APP <-- signaling --> KVS
  CC -- "snapshot JPEGs" --> S3
  IOT --> RULE --> L --> DDB
  L --> SNS --> APP
  APP -- "MQTT over WSS, SigV4" --> IOT
  APP -- "HTTPS, JWT" --> API --> L
  APP --> COG
```

**Main choices and why they're the cheapest correct ones:**

| Need | Service | Why this and not something else |
|---|---|---|
| Live position, status, detections, commands | **AWS IoT Core (MQTT)** | Built for drones talking to phones: per-device certificates, a push broker (no polling), and you pay per message. No servers to run. |
| Last known state of each drone | **IoT Device Shadow** | An app that opens late still sees each drone's last position and battery right away. |
| Live video | **Kinesis Video Streams with WebRTC** | Less than 1 s of delay, peer-to-peer when the network allows, and AWS runs the TURN relay when it doesn't. You pay for signaling and relay minutes, not for storing video. Plain KVS ingestion or HLS adds 3–10 s of delay and costs more. |
| Fire / person detection | **On the drone** (YOLO-class model + thermal threshold) | Only small events go up instead of full video. The uplink stays free for video, it works while the cell signal is poor, and it avoids per-frame cloud inference (Rekognition), which is slow and expensive. Rekognition also has no purpose-built fire model. |
| Map pins and incident log | **API Gateway HTTP API → Lambda → DynamoDB** | Fits the app's existing `push`/`pull` sync hooks exactly. HTTP API is the cheaper API Gateway type. DynamoDB on-demand costs about $0 when idle. |
| Sign-in | **Cognito** | A User Pool for responder logins. An Identity Pool turns a login into short-lived AWS credentials so the app can connect to IoT Core and KVS without any keys built into the app. |
| Alerts while the app is in the background | **SNS mobile push → APNs** | Sends "Person detected" even when the app is closed. |
| Infrastructure | **AWS CDK (TypeScript)** in `backend/` | One `cdk deploy` creates everything, and one `cdk destroy` tears it down, so there's no surprise bill after the semester. |

**What was left out on purpose:** EC2/ECS (servers sitting idle cost money),
AppSync (it duplicates what MQTT already gives us), Timestream (too much for v1;
see the optional replay feature in §9), IoT Greengrass (more setup than one
Python service on the companion computer needs), and Rekognition Video.

---

## 2. Drone hardware: one hard requirement

An Arduino **cannot** stream video, run a detection model, or hold a TLS
connection to AWS on its own. Each drone needs a **companion computer** next to
the flight controller:

- **Flight controller:** the Arduino (or a Pixhawk running ArduPilot/PX4). It
  keeps doing the flying: stabilization, geofence, return-to-home. It talks to
  the companion computer over serial (MAVLink if it's ArduPilot/PX4, or a small
  custom serial protocol if it's custom Arduino firmware).
- **Companion computer:** a **Jetson Orin Nano** (best for detection) or a
  **Raspberry Pi 5 + Hailo-8L AI HAT** (cheaper). It runs:
  - `mercy-agent` (Python): MQTT client, shadow updates, command handling,
    serial bridge to the flight controller
  - the detection pipeline (RGB person model plus a thermal fire check)
  - the KVS WebRTC C SDK in the "master" role, sending H.264 video
- **Cameras:** RGB (Pi Camera 3 or a USB camera) plus a **radiometric thermal
  camera** (FLIR Lepton 3.5 or similar). Fire detection needs the thermal camera
  to work reliably through smoke and at night.
- **Link:** an LTE/5G modem (USB or HAT) with a data SIM. See §8 for when
  there's no cell coverage.

**Safety rule:** flight safety never depends on the cloud. The flight
controller enforces the geofence, battery return-to-home, and what to do when
the link drops (hover, then return home after N seconds).

Manual flight from the app's controller (`move`) is built so that losing the
cloud can only ever stop the drone, never keep it moving. Each stick input
lasts at most 2 s (the app sends 1 s, re-sent every 250 ms while held) and
expires 3 s after it is issued. The drone then hovers on its own (a dead-man
timer in `drone/dronecore.py`, and again in the Arduino sketch). ArduPilot
also stops after 3 s without a velocity target. Stale or out-of-order stick
input is refused, and a low-battery return can't be overridden. Expect
200–500 ms of delay over LTE: fine for positioning a camera, too slow for
flying near obstacles. Keep a line-of-sight pilot with a radio transmitter as
the override.

---

## 3. Identity and security

### Drones
- One **IoT Thing** per drone. The thing name is the drone ID (`MD-01`), and
  every topic and video channel is keyed by it.
- One **X.509 certificate** per drone, created at registration and stored on the
  companion computer (file permissions `0600`; a TPM or secure element if the
  board has one). With fewer than about 10 drones, register them by hand with a
  CDK custom resource or a script. Fleet provisioning isn't worth it yet.
- **IoT policy for drones** uses policy variables so a drone can only use its
  own topics:
  - `iot:Connect` only when client ID = `${iot:Connection.Thing.ThingName}`
  - `iot:Publish` on `mercy/+/drones/${iot:Connection.Thing.ThingName}/*` and on its own shadow topics
  - `iot:Subscribe` / `iot:Receive` on its own `cmd` topic and its own shadow topics
- **IoT credentials provider** with a role alias: the drone exchanges its
  certificate for temporary AWS credentials. It uses them for **KVS WebRTC
  signaling** and for **uploading snapshots to S3**. The KVS C SDK supports this
  out of the box, so there are no long-lived AWS keys on the drone.

### Responders (app)
- **Cognito User Pool** for login. Groups: `responder` (view only) and
  `pilot` (can send commands).
- **Cognito Identity Pool** (authenticated only) maps groups to IAM roles
  through the `cognito:preferred_role` claim:
  - `ResponderRole`: connect to IoT, subscribe/receive on `mercy/{incident}/...`,
    get shadows, connect to KVS as a viewer, call the HTTP API
  - `PilotRole`: the same as `ResponderRole` over IoT. Pilots send commands
    through the drone-control HTTP API (it checks the `pilot` group in the
    sign-in token, validates the command and logs it); no app user may publish
    on `.../cmd` directly, so every command is in the audit trail.
- **Two gotchas that will block you if missed:**
  1. For **authenticated** Cognito identities, IoT Core checks **both** the IAM
     role **and** an IoT policy attached to that Cognito identity. After login
     the app calls a small `POST /me/iot-attach` endpoint. A Lambda runs
     `iot:AttachPolicy` on the caller's `identityId` (once; it's idempotent).
     Without this, `connect` fails with no useful error.
  2. The MQTT client ID must be unique per connection. Use
     `app-<identityId>-<random suffix>`. If two phones share a client ID, each
     one keeps kicking the other off.
- **HTTP API** uses a **JWT authorizer** pointed at the User Pool. There are no
  API keys.

---

## 4. MQTT topics and messages

Prefix: `mercy/{incidentId}/`. For v1 there's one incident (`incidentId = "default"`),
but keep it in every topic so multiple incidents don't need a migration later.

| Topic | Direction | QoS | Rate | Payload |
|---|---|---|---|---|
| `drones/{droneId}/telemetry` | drone → app | 0 | 1 Hz in flight, 0.1 Hz on the ground | position, altitude, heading, speed, battery, status |
| `drones/{droneId}/detections` | drone → cloud + app | 1 | when something happens | fire / smoke / person event |
| `drones/{droneId}/status` | drone → app | 1, **retained** | on change, plus the Last Will | `{online, status}` |
| `drones/{droneId}/cmd` | drone-control API → drone | 1 | on demand | command (the app sends it over HTTPS; only the API's Lambda may publish here) |
| `drones/{droneId}/cmd/ack` | drone → app | 1 | per command | accepted / rejected / done |
| `sync/changed` | Lambda → app | 0 | per change | `{kind: "annotations" \| "log"}` so the app pulls right away |
| `$aws/things/{droneId}/shadow/name/state/...` | drone → shadow | 1 | on change or every 30 s | last known state (see below) |

**Telemetry** (keep it under 5 KB, because IoT bills in 5 KB chunks; this is about 200 bytes):
```json
{
  "v": 1,
  "droneId": "MD-01",
  "ts": 1763290000123,
  "seq": 48211,
  "lat": 34.05021, "lon": -118.24031,
  "altM": 42.5, "headingDeg": 271, "speedMps": 6.2,
  "battery": 78,
  "status": "in_flight"
}
```
- `status` uses wire values `in_flight | hovering | docked | charging`. The app
  maps these to `DroneStatus`. **Don't send the display strings ("In flight")**:
  they're UI text and could change.
- `seq` lets the app drop packets that arrive out of order (QoS 0 can reorder
  around a reconnect).
- `ts` is epoch **milliseconds** (only for telemetry, which the app doesn't save).

**Detection:**
```json
{
  "v": 1,
  "id": "6f1c2a8e-7c0b-4c55-9f0e-2b1d1b6c9a10",
  "droneId": "MD-01",
  "type": "person",
  "confidence": 0.94,
  "lat": 34.05010, "lon": -118.24020,
  "geoErrorM": 8,
  "trackId": 17,
  "snapshotKey": "default/MD-01/6f1c2a8e....jpg",
  "createdAt": "2026-11-16T18:20:31Z"
}
```
- `type`: `person | fire | smoke`.
- `id` is a UUID **generated on the drone**. QoS 1 can deliver a message more
  than once, so the backend writes with `attribute_not_exists(id)` and repeats
  do nothing.
- **Deduplicate on the drone with a tracker** (ByteTrack/SORT): one event when
  a new track appears, and another only when confidence rises by ≥ 0.1 or
  the position moves more than 10 m. Without this, one person standing in view
  produces 30 events per second.
- `lat/lon` is the **ground position of the target**, not the drone's. Compute
  it on the drone from GPS, altitude, gimbal angle, the center of the bounding
  box, and the camera's field of view (flat-ground assumption). Send
  `geoErrorM` so the app can draw an uncertainty circle.
- Snapshot: the drone uploads the JPEG to S3 **first** (with its
  credentials-provider credentials, to key `{incident}/{droneId}/{id}.jpg`),
  **then** publishes the event. The app fetches it with a presigned GET URL
  from the API.

**Command:**
```json
{ "v": 1, "commandId": "uuid", "type": "goto", "lat": 34.05, "lon": -118.24, "altM": 40,
  "issuedBy": "<cognito sub>", "expiresAt": "2026-11-16T18:21:00Z" }
```
- Types: `goto`, `hover`, `return_home`, `drop_payload`, `video_start`, `video_stop`,
  and for the manual controller `takeoff {altM}`, `land`, and
  `move {forward, right, up, yaw (each -1…1), speedMps, durationMs}`.
- Every command from the controller API also carries `issuedAtMs`. A `move`
  issued before the newest command the drone already obeyed is refused as stale.
- The drone **rejects** a command if `expiresAt` has passed (a stale command
  replayed after a reconnect must never run), if `commandId` has already been
  seen, or if the flight controller refuses it. It always sends an `ack`.

**Device Shadow** (named shadow `state`, `reported` only, never `desired` in v1):
`{status, battery, lat, lon, altM, lastSeen}`. The drone updates it when
`status` changes, when battery drops ≥ 5 %, or every 30 s in flight. It does
**not** update at 1 Hz: the telemetry topic already carries that, and shadow
updates cost more.

**Online/offline:** the drone connects with a **Last Will** on
`drones/{id}/status` = `{"online":false}`, retained, and publishes
`{"online":true,...}` retained right after it connects. The app subscribes to
`mercy/{incident}/drones/+/status` and immediately gets the latest retained
status for every drone. Set MQTT keep-alive to **30 s**: IoT Core fires the
Last Will after about 1.5 × keep-alive with no traffic.

---

## 5. Server side (rules, Lambda, DynamoDB)

### IoT Rules
1. `SELECT * FROM 'mercy/+/drones/+/detections'` → Lambda `onDetection`:
   - conditional put into `Detections`
   - append a `LogEntry` (urgent if `person`) into `IncidentLog`
   - if `person`, or `fire` with confidence ≥ 0.8 → SNS push to the incident's
     devices
   - publish `sync/changed {kind:"log"}`
   - configure the rule's **error action** → SQS dead-letter queue, so dropped events can be inspected
2. No rule on telemetry. The app receives it straight from the broker, which is
   the cheapest path. (Optional replay: §9.)

### DynamoDB (on-demand, single region, point-in-time recovery on)

| Table | PK | SK | Notes |
|---|---|---|---|
| `Annotations` | `incidentId` | `recordId` (`pin#uuid`, `boundary#uuid`, `del#uuid`) | One item per pin / boundary / deletion marker |
| `IncidentLog` | `incidentId` | `createdAt#id` | Append-only; query newest first or `since` |
| `Detections` | `incidentId` | `createdAt#id` | Also referenced from the log |
| `Devices` | `identityId` | – | APNs endpoint ARN for push |

### HTTP API (all routes need a Cognito JWT)

| Route | Maps to app hook | Behavior |
|---|---|---|
| `GET /incidents/{id}/annotations` | `MapAnnotationSync.pull()` | Rebuilds a `MapAnnotationSnapshot` from the items |
| `PUT /incidents/{id}/annotations` | `MapAnnotationSync.push(_:)` | **Merges per record on the server** with the same rules as `MapAnnotationSnapshot.merged`: a deletion always wins and is stored as a tombstone; for boundaries, the later `editedAt ?? createdAt` wins, with ties going to the higher `colorHex` (a conditional write). Then publishes `sync/changed`. |
| `POST /incidents/{id}/log` | `IncidentLogSync.push(_:)` | `attribute_not_exists` put, so retries do nothing |
| `GET /incidents/{id}/log?since=` | `IncidentLogSync.pull()` | Entries newer than `since` |
| `GET /detections/{id}/snapshot` | new | 5-minute presigned S3 GET URL |
| `POST /me/iot-attach` | login | Attaches the IoT policy to the caller's identity (§3) |
| `POST /me/push-token` | launch | Registers the APNs token with SNS |

Lambda: **Node.js 22 or Python 3.13 on arm64**, 256 MB, one function per route
group. Shared code in a layer.

### Must-match wire details (each of these would break the app)
- **Dates are ISO 8601 with whole seconds and no fraction** (`2026-11-16T18:20:31Z`).
  The app decodes with `JSONDecoder.dateDecodingStrategy = .iso8601`, which
  **fails on fractional seconds**. Lambdas must format dates as
  `toISOString().replace(/\.\d{3}Z$/, "Z")` (Node) or the equivalent in Python.
- **Enum raw values** (`PinCategory`, `LogEntry.Kind`) are the wire format. If the
  backend sends a value the app doesn't know (for example a new
  `detection_person` log kind), **the whole array fails to decode**. So
  (a) ship the app update that adds the new cases, with a fallback for unknown
  values, **before** the backend sends them, and (b) never rename existing raw values.
- `colorHex` is a plain JSON number (UInt32), not a string.
- `GeoPoint` is `{ "latitude": ..., "longitude": ... }`. The drone's telemetry
  uses `lat/lon` to stay small. The app's feed type converts between them.

---

## 6. Live video (KVS WebRTC)

- One **signaling channel per drone**, named `mercy-{droneId}`, created by CDK.
- The drone is the **master** (KVS WebRTC C SDK, H.264 from the hardware
  encoder, **720p30 at about 1.5 Mbps**, adapting down on weak LTE). The
  thermal camera goes out as a **second video track** (160×120 upscaled, about
  150 kbps), so the Fire tab gets real IR.
- The app is the **viewer** (KVS WebRTC iOS sample: AWS iOS SDK `AWSKinesisVideo`
  + `AWSKinesisVideoSignaling` for signaling, Google WebRTC framework for media).
  ICE: STUN first, then the **TURN servers that KVS returns**, which matters on
  carrier networks where peer-to-peer usually fails.
- **Limit: each signaling channel allows up to 10 viewers at once.** That's enough
  for a field team. If an operations center needs more, add WebRTC ingestion to
  a KVS stream and serve HLS from there (more delay, more cost). Phase 2 at the
  earliest.
- The video starts **only when someone opens the view** (a `video_start`
  command, or the drone starts the master on the first connection offer), so an
  idle drone uses no uplink data.
- Recording: v1 keeps a rolling local recording on the companion computer
  (SD/NVMe) and uploads only detection snapshots. Full cloud recording is a
  later option.

---

## 7. App changes (they slot into the existing hooks)

| New file | Conforms to | Does |
|---|---|---|
| `Cloud/AuthSession.swift` | – | Cognito login, tokens, AWS credentials, calls `/me/iot-attach` once |
| `Cloud/MQTTConnection.swift` | – | One shared MQTT5-over-WSS connection (SigV4), reconnects with backoff, re-subscribes |
| `Cloud/IoTFleetFeed.swift` | `FleetFeed` | Gets every shadow on start, then merges telemetry and status into `[Drone]` and yields it at most **2×/s** (so SwiftUI doesn't redraw at the raw message rate) |
| `Cloud/CloudAnnotationSync.swift` | `MapAnnotationSync` | `GET`/`PUT` above. On `sync/changed` it calls `MapAnnotationStore.refresh()` |
| `Cloud/CloudLogSync.swift` | `IncidentLogSync` | `POST`/`GET` above. On `sync/changed` it calls `IncidentLog.refresh()` |
| `Cloud/DetectionFeed.swift` | new protocol | Replaces `Detection.zoneA` mocks with live detections |
| `Cloud/DroneVideoView.swift` | – | KVS viewer in a `UIViewRepresentable` |
| `DroneControl.swift` *(built)* | – | Sends commands to the drone-control HTTP API and shows each `ack` from the CommandLog, pilots only |

Wiring in `MercyDronesApp.init()`: pass `PrototypeStore(feed: IoTFleetFeed(...))`,
`IncidentLog(sync: CloudLogSync(...))`, `MapAnnotationStore(log:, sync: CloudAnnotationSync(...))`.

Extend `Drone` with `altitude`, `heading`, `lastSeen`. Add `LogEntry.Kind`
cases `detection_person`, `detection_fire` (see the enum warning in §5).

**MQTT library on iOS:** use the **AWS IoT Device SDK for Swift** (built on
`aws-crt-swift`, supports MQTT5 + WebSocket + SigV4). Check its release status
when you start; if it isn't ready to use, **CocoaMQTT** connecting to a
SigV4-presigned `wss://<endpoint>/mqtt` URL works too. Amplify Swift v2 does
**not** include IoT pub/sub, so don't pick it for that.

---

## 8. No cell signal (it happens in disasters)

- The app is already local-first (pins and log go to disk and retry), so it
  keeps working and catches up when the link comes back.
- The drone keeps a **local queue** of detections and acks (SQLite) and resends
  them on reconnect. Its idempotent IDs make that safe. Telemetry isn't queued,
  because old positions don't matter.
- Recommended field kit: a portable LTE router or a **Starlink** terminal at the
  command post, so drones and phones use that site's network. The cloud design
  doesn't change.
- Later (not v1): a local MQTT broker on a ground station laptop bridged to IoT
  Core, so teams on site keep working with zero internet.

---

## 9. Cost (rough, verify in the AWS Pricing Calculator)

Example: 5 drones flying 4 hours a day, 10 responders watching.

- **IoT messaging:** 5 drones × 1 msg/s × 14,400 s = 72k publishes/day, and each
  delivery to a subscriber also counts as a message: × 10 viewers ≈ 0.8M
  messages/day ≈ **$0.80/day** at about $1 per million. This is the biggest cost
  that grows with use. To cut it, drop telemetry to 0.5 Hz while hovering.
- **IoT connection minutes, shadows, rules:** cents.
- **KVS WebRTC:** a small monthly fee per active channel, plus per-minute TURN
  relay charges only while video is relayed. Video is only on while someone is
  watching.
- **Lambda / API Gateway HTTP / DynamoDB on-demand / S3:** at this scale, mostly within the free tier.
- **Cellular data on the drone** will likely cost more than all of AWS: 1.5 Mbps
  of video ≈ 0.7 GB per hour of viewing.
- Set an **AWS Budgets** alert ($10 and $25/month) on day 1.

Optional replay: an IoT Rule `telemetry → Kinesis Data Firehose → S3`
(batched, compressed) gives after-action flight tracks for very little.
Add it only if you need replay.

---

## 10. Build order

Each phase ends with something you can demo. **Build a simulated drone first**
(`drone/sim.py`) that publishes realistic telemetry and detections from a
laptop with a real cert, so app and backend work never waits on hardware.

1. **Foundation** *(built)*: CDK app in `backend/`: Cognito, IoT policies,
   DynamoDB tables, Budgets alert; `npm run register-drone -- SIM-01` creates
   the Thing + cert. *Demo:* `sim.py` publishes and you see the messages in the
   IoT console's MQTT test client.
2. **Live fleet:** `AuthSession`, `MQTTConnection`, `IoTFleetFeed`. *Demo:* the
   simulated drone moves on the app's map and its battery drains.
3. **Shared pins and log:** the HTTP API plus `CloudAnnotationSync` /
   `CloudLogSync`. *Demo:* a pin dropped on phone A shows up on phone B
   within 1 s; delete it offline on B and it stays deleted after B reconnects.
4. **Detections:** the `onDetection` rule and Lambda, push alerts,
   `DetectionFeed`, snapshots. *Demo:* the simulator sends a person
   detection; a push arrives, the log shows Urgent, and the pin and snapshot
   appear.
5. **Real drone, telemetry only:** `mercy-agent` on the companion computer,
   serial bridge to the flight controller, real GPS. *Demo:* a real drone on the map.
6. **Video:** KVS master on the drone, viewer in the app. *Demo:* live RGB +
   thermal in the Victims / Fire tabs, measured end-to-end delay under 1 s on
   LTE.
7. **On-board detection:** a person model (YOLO, exported to TensorRT on Jetson
   or HEF on Hailo) plus a thermal fire threshold, tracker, and geo-projection.
   *Demo:* walk in front of the drone and a pin appears within about 10 m of
   where you stand.
8. **Commands** *(built early, over HTTPS instead of MQTT)*: the drone
   controller (`DroneControllerView.swift`, `backend/lib/drone-control.ts`,
   `drone/agent.py` + adapters). *Demo:* fly SIM-01 with the sticks and watch
   each command in the IoT MQTT test client, CloudWatch and DynamoDB. Test
   real hardware on the ground with props off first.
9. **Hardening:** pull the SIM mid-flight (the Last Will fires, the app shows
   "link lost", and the queue drains on reconnect); load-test with 20
   simulated drones; review IAM; add CloudWatch alarms on the rule's
   dead-letter queue and Lambda errors.

---

## 11. Decisions the team still needs to make

- **Flight controller:** a custom Arduino sketch or ArduPilot/PX4 on a
  Pixhawk-class board? ArduPilot gives MAVLink, geofence, and return-to-home
  for free and is strongly recommended. It decides how `mercy-agent` talks to
  the flight controller.
- **Companion computer:** Jetson Orin Nano (better detection, about 7–15 W) or Pi 5 + Hailo (cheaper, lighter).
- **Account/login model:** does every responder get a Cognito account, or does
  each team share one device login? This affects the Team tab's "Invite
  responder" button.
