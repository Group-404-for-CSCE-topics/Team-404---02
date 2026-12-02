# MercyDrones

**Drones that give first responders eyes on a disaster before they walk into it.**

When a wildfire spreads or a building collapses, the first minutes are spent
answering the same questions with very little information: *Where is the
fire heading? Is anyone trapped? Which way in is safe?* Incident commanders
piece it together from radio calls and whatever they can see from the
street.

MercyDrones puts drones over the scene and a shared, live picture of it in
every responder's pocket. A drone flies the area and reports what it finds;
responders mark hazards and people on a common map; and a pilot can take
direct control of a drone from an iPhone, from anywhere with a phone signal,
to look at exactly what the team needs to see.

Team 404 · CSCE topics · [Trello board](https://trello.com/b/cCZTjCH4/team-404-2)

| Team | Role |
|---|---|
| **Chad** | Team leader |
| **Justin** | Arduino / flight hardware |

---

## What a responder sees

- **A shared incident map, where you are.** The map opens at the active
  incident, or at the responder's own location; with location access off it
  is grayed out and asks for it. Responders drop pins (person trapped, person
  not trapped, accelerant, gas leak, drone) and draw boundaries, and every
  phone on the incident sees them. Everything added or removed goes into an
  **Alerts & log** timeline, with urgent items flagged.
- **An incident clock for the report.** The Incident Commander taps **Start
  incident**, and every responder sees the same running T+ clock. Each pin
  records the moment it was marked (time of day to the second and its T+),
  and the log reads as a timeline: pins, missions, role changes, takeovers.
- **Missions.** A commander picks the incident type, a search area near them
  (a radius around them or a drawn boundary) and the drones, or explicitly
  chooses to launch with no drones. Every responder sees the mission and its
  area.
- **A remote drone controller.** Pick a drone and fly it with two
  thumbsticks: one to climb and turn, one to move. Buttons handle take off,
  land, return home, and a big red **STOP** that makes the drone hover.
  Altitude, speed, heading and battery update live, and every command shows
  whether the drone accepted it.
- **Roles.** The **Incident Commander** declares and closes the incident and
  appoints **Field Commanders**. Commanders launch missions, create team
  codes, switch people between **Pilot** and **Responder**, and can take over
  any drone in an emergency. Pilots fly. Responders see the incident and mark
  the map. Accounts join the team with a code a commander creates in the app.

The drone doesn't need to be nearby: commands go from the phone, through
AWS, to the drone over the cellular network. That is also the core
engineering problem, which the rest of this page is about.

### Status

| Part | Status |
|---|---|
| Incident map, pins, boundaries, Alerts & log | Working on device; shared through AWS per incident |
| Incident clock, missions, roles, team codes, drone takeover | Built and tested; needs `cdk deploy` of the latest backend |
| Remote drone controller, accounts, AWS backend | Working, deployed on AWS (us-east-2) |
| Simulated drone (flies, drains battery, answers commands) | Working |
| Software for a real drone (ArduPilot and Arduino adapters) | Built and unit-tested, not yet flown |
| Live fleet list, fire/victim detection views, live video, aid delivery | Screens designed, not connected to live data |

---

## Technical overview

The rest of this page is for readers who want to know how it works.

### Architecture

```mermaid
flowchart LR
  subgraph Phone["iPhone (SwiftUI)"]
    APP["Controller<br/>map · log"]
  end
  subgraph AWS["AWS, fully serverless"]
    COG["Cognito<br/>user pool + groups"]
    API["API Gateway<br/>HTTP API, JWT auth"]
    L["Lambda<br/>Node 22, arm64"]
    IOT["IoT Core<br/>MQTT broker + Device Shadow"]
    RULE["IoT rule"]
    DB[("DynamoDB<br/>CommandLog")]
    CW["CloudWatch<br/>logs · metrics · dashboard"]
  end
  subgraph Drone["Drone"]
    AG["Companion computer<br/>agent.py"]
    FC["Flight controller<br/>ArduPilot / Arduino"]
  end

  APP -- "sign in over HTTPS" --> COG
  APP -- "HTTPS + ID token" --> API --> L
  L -- "QoS 1 publish<br/>…/cmd" --> IOT -- "MQTT over TLS<br/>X.509 cert" --> AG
  AG -- "MAVLink / serial" --> FC
  AG -- "telemetry · status · ack" --> IOT
  IOT --> RULE -- "acks" --> L
  L --> DB
  L --> CW
  L -.->|"reads shadow + status"| IOT
```

**The path of one stick movement:**

1. The app samples the sticks and, while either is held, sends a `move`
   command every 250 ms over HTTPS with the pilot's Cognito ID token.
   Requests go one at a time, so they arrive in order.
2. API Gateway verifies the token. The Lambda checks that the user is in the
   `pilot` group, validates every field against hard limits, stamps the
   command with an ID, issue time and a short expiry, and publishes it to
   `mercy/{incident}/drones/{droneId}/cmd` at MQTT QoS 1.
3. The same Lambda writes the command to DynamoDB and emits one structured
   log line that doubles as a CloudWatch metric (embedded metric format), so
   a dashboard shows commands per minute by type.
4. On the drone, a Python agent subscribed to its own command topic checks
   the command again, translates it into a body-frame velocity, and hands it
   to the flight controller.
5. The drone publishes an ack. An IoT rule invokes the Lambda, which attaches
   the result to the command's DynamoDB row, and the app's command list turns
   green or red.

The app reads drone state by polling the API, which returns each drone's
Device Shadow and its retained online/offline message. While a pilot is
flying, the drone updates its shadow every 2 s instead of every 30 s.

### Design decisions

**Serverless, end to end.** No EC2, no containers. API Gateway, Lambda, IoT
Core and DynamoDB (on-demand) bill per request and cost close to nothing when
nobody is flying, which fits a system that sits idle between incidents and
then spikes. IoT Core's MQTT broker fans out to subscribers without servers
to scale. The whole stack is one AWS CDK app (`cdk deploy` / `cdk destroy`).

**Commands over HTTPS, not straight from the phone over MQTT.** The phone
could publish to IoT Core directly and save a hop. We route every command
through one Lambda instead, so there is exactly one place that authorizes,
validates and records commands. The IAM and IoT policies enforce it: no app
user can publish to a command topic; only the Lambda's role can. The cost is
the extra HTTPS round trip and occasional Lambda cold starts.

**Unreliable link, so safety is time-based.** A cellular link to a drone will
drop. The design guarantees that losing the link can only stop the drone,
never leave it flying:

- **Dead-man timer.** Each `move` is valid for 1 s on the drone (`durationMs`).
  The app re-sends a held stick every 250 ms, so a healthy link keeps it
  moving. Silence for 1 s means hover. ArduPilot adds its own 3 s velocity
  timeout underneath.
- **Expiry.** Each `move` expires 3 s after it was issued. A command delayed
  in transit or replayed after a reconnect is refused.
- **Ordering.** QoS 1 is at-least-once, so redelivery can arrive out of
  order. The drone refuses a `move` issued before the newest command it has
  already obeyed. Safety commands (hover, land, return home) are never
  refused this way.
- **Idempotency.** Every command has a unique ID. A redelivered command gets
  its original ack back and isn't applied twice.
- **Defense in depth.** Limits (10 m/s, 120 m altitude) are enforced in the
  Lambda and again on the drone. The drone also enforces a 2 km geofence,
  and the flight controller's own failsafes stay on underneath.

**Detection on the drone, not in the cloud** *(designed, not built)*.
Streaming every frame to the cloud for inference would saturate a cellular
uplink and add seconds of delay. The design runs a person model and a
thermal fire check on the drone's companion computer (Jetson Orin Nano or
Raspberry Pi 5 + Hailo) and sends only small, deduplicated detection events.

**Hardware-agnostic drone side.** The cloud never talks to a flight
controller. A `FlightAdapter` interface (take off, land, hold, return home,
go to, set body-frame velocity) sits between the shared command logic and
the hardware. The repo ships adapters for ArduPilot over MAVLink (GUIDED-mode
velocity targets in `MAV_FRAME_BODY_OFFSET_NED`) and for custom Arduino
firmware over a plain-text serial protocol, plus an Arduino sketch for it.
The simulator implements the same interface, so it is a drop-in stand-in for
real hardware.

### Load and latency

| Flow | Rate | Notes |
|---|---|---|
| Stick input while held | 4 commands/s per pilot | One HTTPS request each; released sticks send a single `hover` |
| Drone telemetry | 1 msg/s flying, 0.1 msg/s on the ground | About 200 bytes, under IoT Core's 5 KB billing unit |
| Device Shadow | Every 2 s while piloted, 30 s otherwise | Plus on status change or a 5 % battery drop |
| Incident poll | 1 request/10 s per phone, plus the map and log | Incident, missions and AWS's clock in one call |
| API throttle | 50 requests/s steady, 100 burst | Caps a runaway client and the cost of abuse |

The end-to-end delay from stick to drone is one HTTPS request through API
Gateway and a warm Lambda, then an MQTT publish. Over LTE we expect roughly
200–500 ms. That is good enough for positioning a camera, not for flying near
obstacles. It hasn't been measured on a real drone. The message-rate and fan-out math for a 5-drone, 10-viewer
incident is in [docs/backend-plan.md](docs/backend-plan.md#9-cost-rough-verify-in-the-aws-pricing-calculator).

### Security model

- **Drones** authenticate to IoT Core with a per-drone X.509 certificate.
  Their IoT policy uses policy variables, so a drone can connect only as
  itself and use only its own topics. Drones can't publish commands.
- **People** sign in with Cognito. Self sign-up confirms the email with a
  code. Team codes are created by commanders in the app, stored only as a
  SHA-256 hash, expire (12 h, 24 h or 7 days), can be limited to a number of
  uses, and can be revoked. A code grants Pilot or Responder, never a
  commander role. Accounts without a role can't see incident data, because
  it includes where trapped people are.
- **Roles are checked on the server, live.** Every request is checked
  against the caller's current Cognito groups (cached 30 s), not the groups
  in their sign-in token, so a pilot whose role is taken away is refused
  within 30 s instead of when their token expires. The permission table is
  `backend/lambda/shared/roles.mjs`. The Incident Commander is assigned only
  with the AWS CLI.
- **No signal never signs anyone out.** The app signs out only when AWS
  rejects the sign-in (revoked, or past the 30-day refresh limit). Out of
  coverage it keeps the sign-in, shows "Offline · last synced …", keeps the
  incident clock running, saves pins and log entries on the phone, and syncs
  them when the signal returns. Commander actions that need AWS say so instead
  of failing.
- **Emergency takeover.** A commander can take a drone: it hovers at once,
  only that commander can fly it, and other pilots' commands are refused
  until it's released. Takeovers are logged as urgent.
- **Audit trail.** Every command is stored with the sender's identity and
  role, the exact payload, the declared incident, and the drone's ack. Every
  incident, mission, role and team-code change is written to the incident
  log and to CloudWatch (`/mercydrones/incidents`) with who did it.
- **No secrets in the repo.** Keys, certificates and account-specific IDs
  live in git-ignored files or in AWS.

### Repository layout

```
.
├── *.swift                      iOS app (SwiftUI, iOS 18+)
│   ├── DroneControllerView.swift  controller screen: sticks, actions, takeover, command log
│   ├── DroneControl.swift         Cognito sign-in and the controller API client
│   ├── CloudAccount.swift         one sign-in for the app, live role, API client
│   ├── IncidentSession.swift      shared incident, AWS-corrected clock, missions, sync
│   ├── IncidentViews.swift        Start/End incident, T+ clock, missions list
│   ├── MissionSetup.swift         new mission: type, area near you, drones
│   ├── TeamManagement.swift       Team tab: roles and team codes
│   ├── LocationService.swift      device location; grayed map without it
│   ├── IncidentMap.swift          Google map and drone markers
│   ├── MapAnnotations.swift       pins and boundaries
│   └── IncidentLog.swift          Alerts & log
├── Tests/                       iOS unit tests (⌘U)
├── backend/                     AWS CDK app (TypeScript) and Lambda functions
│   ├── lib/                       stack, drone-control API, incidents API, IoT policies
│   └── lambda/                    command handler, incidents, sign-up triggers, shared roles
├── drone/                       runs on the drone's companion computer
│   ├── dronecore.py               shared command rules, dead-man timer, messages
│   ├── sim.py / simdrone.py       simulated drone
│   ├── agent.py / hwdrone.py      real drone
│   ├── adapters/                  ArduPilot (MAVLink) and Arduino (serial)
│   └── arduino/mercy_link/        firmware sketch for the serial protocol
└── docs/backend-plan.md         full architecture plan
```
