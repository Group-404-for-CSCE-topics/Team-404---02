# MercyDrones backend (AWS CDK)

Phase 1 of [docs/backend-plan.md](../docs/backend-plan.md). One stack, `MercyDrones`, in **us-west-2**:

| What | Resources |
|---|---|
| Sign-in | Cognito User Pool (self sign-up with an emailed code, Lite plan; team codes made in the app, or the legacy one in `/mercydrones/team-code`, give a new account its role), `incident_commander`, `field_commander`, `pilot` and `responder` groups, an Identity Pool that maps each group to an IAM role |
| Drone permissions | IoT policy `MercyDrones-drone`: a drone can only connect as itself and use its own topics and shadow |
| App permissions | IoT policy `MercyDrones-app` (attached to each signed-in identity in Phase 2): watch only. No app user can publish commands over MQTT; commands go only through the drone-control API, which checks, logs and publishes them |
| Data | DynamoDB on-demand tables `Annotations`, `IncidentLog`, `Detections`, `Devices`, `Incidents`, `Missions`, `TeamCodes` (point-in-time recovery on) |
| Incidents | Incidents API on the same HTTP API, own Lambda (`lambda/incidents`): incident clock, missions, shared map and log, roles and team codes; log group `/mercydrones/incidents` |
| Cost alarm | $25/month AWS Budget emailing at $10 actual, $25 actual and $25 forecast |
| Drone controller | HTTP API (Cognito sign-in) → Lambda that checks, publishes and logs every pilot command; `CommandLog` and `DroneLocks` (Emergency takeover) tables; log group `/mercydrones/drone-control`; IoT rule that records drone acks; dashboard `MercyDrones-DroneControl` |

Drones (IoT things + certificates) are **not** in the stack. The scripts below
create them, so private keys never pass through CloudFormation.

## One-time setup

1. Install the AWS CLI and sign in with an account that can create IAM, IoT,
   Cognito, DynamoDB and Budgets resources:
   ```bash
   brew install awscli
   ```
   ```bash
   aws configure
   ```
   Check that it works:
   ```bash
   aws sts get-caller-identity
   ```
2. Install dependencies and bootstrap CDK in the account (once per account/region):
   ```bash
   npm install
   ```
   ```bash
   npx cdk bootstrap
   ```

## Deploy

```bash
npx cdk deploy -c budgetEmail=YOUR_TEAM_EMAIL
```

Leave out `-c budgetEmail=…` and no budget is created (you'll see a warning).
AWS sends that address a confirmation email for the budget alerts.

## Register the simulated drone and fly it

```bash
npm run register-drone -- SIM-01 --region us-east-2
```

Use the region you deployed to: the scripts default to us-west-2, and the
team's stack is in us-east-2. That writes `drone/certs/SIM-01/` (certificate, private key, config). The
folder is git-ignored; never commit it. Then:

```bash
cd ../drone && python3 -m venv .venv && .venv/bin/pip install -r requirements.txt
```
```bash
.venv/bin/python sim.py SIM-01 --home 39.7392,-104.9903 --detections
```

`--home` is the drone's landing pad as latitude,longitude. Use where you are
(in Google Maps, right-click a spot and click the coordinates to copy them):
the app's map opens at your location, so a drone anywhere else is off-screen.
It patrols a 200 m circle centred 300 m north of the pad. For a latitude below
zero write `--home=-33.8688,151.2093`.

**Phase 1 demo:** in the AWS console open **IoT Core → MQTT test client**,
subscribe to `mercy/#`, and watch the telemetry (1 Hz), status changes and
detections arrive. Publish a command to `mercy/default/drones/SIM-01/cmd`, e.g.

```json
{ "v": 1, "commandId": "test-1", "type": "return_home", "expiresAt": "2026-12-31T00:00:00Z" }
```

and the ack appears on `mercy/default/drones/SIM-01/cmd/ack`. `expiresAt` must be
in the future, in UTC, with whole seconds. Each command needs a new `commandId`.
Shadows are under **IoT Core → All devices → Things → SIM-01 → Device Shadows → state**.

## Drone controller (fly a drone from the app)

The app's **Fleet → Drone controller** screen flies one drone by hand through AWS:

```
iPhone ──HTTPS + Cognito ID token──▶ API Gateway ──▶ Lambda ──MQTT (IoT Core)──▶ drone
                                                       ├─▶ DynamoDB CommandLog
                                                       └─▶ CloudWatch Logs + metrics
drone ──cmd/ack──▶ IoT rule ──▶ Lambda ──▶ CommandLog (ack columns) ──▶ shown in the app
```

Commands: `move` (stick input: `forward`, `right`, `up`, `yaw` from -1 to 1,
`speedMps`, `durationMs`), `takeoff` (`altM`), `land`, `hover`,
`return_home`, `goto`, `drop_payload`. Rules are in
`lambda/drone-control/commands.mjs` and checked again on the drone
(`drone/dronecore.py`).

**Safety design:** the app re-sends a held stick every 250 ms. Each `move`
only lasts `durationMs` (1 s) on the drone and expires 3 s after it is issued.
If the phone, its signal or AWS drops out, the drone stops and hovers by
itself, and letting go of the sticks sends `hover` straight away. A late
redelivered `move` older than the last command obeyed is refused. A drone
returning home on low battery refuses manual input. Only the `pilot` group
may send commands (the API returns 403 for anyone else).

### Set up

1. Deploy (above). Note the outputs `DroneApiId`, `UserPoolClientId` and
   `DroneControlDashboard`.
2. Choose a **team code** (anything; give it only to people who may fly) and
   store it encrypted in Parameter Store:
   ```bash
   aws ssm put-parameter --name /mercydrones/team-code --type SecureString --value 'YOUR-TEAM-CODE'
   ```
   Change it any time with the same command plus `--overwrite`; no redeploy
   needed (takes up to a minute to apply).

   Then anyone can create an account in the app (Controller → **Create
   account**, confirmed with a code Cognito emails them). With this code
   they become a pilot. Commanders can also create expiring, single-role codes
   in the app (Team tab), which is the better way; see "Roles, incidents and
   missions". A wrong code is refused at sign-up. To make an existing account
   a pilot by hand:
   ```bash
   aws cognito-idp admin-add-user-to-group --user-pool-id <UserPoolId> --username someone@example.com --group-name pilot
   ```
   Cognito's built-in email sender allows about 50 sign-up emails a day, which
   is plenty for a team.
3. Put the IDs in `Secrets.xcconfig` (next to `Maps.xcconfig`, git-ignored):
   ```
   MERCY_DRONE_API_ID = <DroneApiId>
   MERCY_COGNITO_CLIENT_ID = <UserPoolClientId>
   ```
   or type them into the app's AWS sheet (cloud button on the controller).
4. Start a drone that waits for the controller instead of patrolling:
   ```bash
   cd ../drone && .venv/bin/python sim.py SIM-01 --home <your lat,lon> --manual
   ```
5. In the app: Fleet → Drone controller → sign in → pick SIM-01 → Take off,
   then fly with the sticks.

### Where to see the commands in AWS

| Where | What you see |
|---|---|
| **IoT Core → MQTT test client**, subscribe to `mercy/#` | Each command arriving on `mercy/default/drones/SIM-01/cmd`, the drone's ack on `.../cmd/ack`, and its telemetry |
| **CloudWatch → Dashboards → MercyDrones-DroneControl** | Commands per minute by type, acks by result, and the latest commands and acks |
| **CloudWatch → Log groups → /mercydrones/drone-control** | One JSON line per command (`event: "drone_command"`: who sent it, which drone, the exact payload) and per ack (`event: "drone_ack"`) |
| **DynamoDB → Tables → MercyDrones-DroneControlCommandLog…** | One row per command with `ackResult`/`ackReason` filled in when the drone answers; rows expire after 30 days |
| **API Gateway → MercyDrones drone controller** | The three routes and their request counts |

Logs Insights query for the log group:

```
fields @timestamp, droneId, CommandType, summary, issuedByEmail
| filter event = "drone_command"
| sort @timestamp desc
```

## Roles, incidents and missions

Who may do what (checked on the server for every request, against the
caller's live Cognito groups, cached 30 s; `lambda/shared/roles.mjs`):

| Action | Incident Commander | Field Commander | Pilot | Responder |
|---|:-:|:-:|:-:|:-:|
| See the incident, missions, map and log; add pins and boundaries | ✓ | ✓ | ✓ | ✓ |
| Declare and close the incident | ✓ | | | |
| Launch and end missions (needs an active incident) | ✓ (declares one if none) | ✓ | | |
| Create and revoke team codes; switch people between Pilot and Responder | ✓ | ✓ | | |
| Appoint and remove Field Commanders | ✓ | | | |
| Fly drones | Emergency takeover | Emergency takeover | ✓ | |

Accounts that signed up without a team code have no role and see no incident
data (it includes where trapped people are). They can join later with a code
on the app's Team tab (`POST /me/join`).

### First Incident Commander

The Incident Commander role is never handed out by the app. After deploying,
make the first one with the CLI (the account must already exist):

```bash
aws cognito-idp admin-add-user-to-group --user-pool-id <UserPoolId> --username commander@example.com --group-name incident_commander
```

They can then appoint Field Commanders and create team codes in the app.
To hand over command, add the new commander the same way and remove the old one:

```bash
aws cognito-idp admin-remove-user-from-group --user-pool-id <UserPoolId> --username old-commander@example.com --group-name incident_commander
```

### Incident clock

`POST /incidents` (Incident Commander) declares an incident. Only one is
active at a time: the `ACTIVE` item in `Incidents` is written in the same
DynamoDB transaction, only if absent, so two commanders pressing at once get
one incident and a 409. AWS stamps the start time. Every
`GET /incidents/active` also returns `serverTimeMs`, and each phone corrects
its clock with it, so every responder sees the same T+. Pins store their time
of day and T+; log entries written by AWS carry T+ too.

### Emergency takeover

`POST /drones/{droneId}/takeover` (commanders) writes a lock in `DroneLocks`,
sends `hover` at once, and from then on the drone accepts commands only from
that commander; other pilots get a 409 naming who has control. The holder or
any commander releases it with `DELETE /drones/{droneId}/takeover`. Both are
logged in the incident log (takeover as urgent) and in CloudWatch.

MQTT topics don't change with the declared incident: drones subscribe to
`mercy/{incidentId}/…` when they start (`drone/link.py`, `-c incidentId=` at
deploy). Each command row records the declared incident instead
(`declaredIncidentId`).

### Audit

Logs Insights on `/mercydrones/incidents`:

```
fields @timestamp, event, byEmail, byRole, incidentId, target, from, to
| filter ispresent(event)
| sort @timestamp desc
```

### Fly a real drone

`drone/agent.py` runs on the companion computer and uses the same AWS link
as the simulator. Only the flight-controller adapter differs:

```bash
python agent.py MD-01 --mavlink /dev/ttyAMA0 --baud 921600
```
```bash
python agent.py MD-01 --serial /dev/ttyACM0 --baud 115200
```

The first line is for ArduPilot over MAVLink. The second is for custom
Arduino firmware using the line protocol in `drone/adapters/serial_line.py`;
the sketch is `drone/arduino/mercy_link/mercy_link.ino`. Try ArduPilot SITL
first (`--mavlink udpin:0.0.0.0:14550`), then the real drone with the
propellers off. For other hardware, subclass `FlightAdapter` in
`drone/adapters/base.py`.

## Tests

```bash
npm test
```
```bash
cd ../drone && .venv/bin/python -m unittest
```

## Tear down

CloudFormation can't delete the drone policy while certificates are attached,
so remove every drone first:

```bash
npm run deregister-drone -- SIM-01
```
```bash
npx cdk destroy
```

`cdk destroy` deletes the tables and user pool **with their data**. That's
intended for this prototype; switch `removalPolicy` in
`lib/mercydrones-stack.ts` to `RETAIN` before real incidents.

## Notes

- Drone IDs (`SIM-01`, `MD-01`) are the thing name, the MQTT client ID and a
  topic level. Use letters, digits, `-` and `_` only.
- People create their own accounts in the app (see "Drone controller"), or an
  admin creates them in the Cognito console. Users in no group have no team
  role: they can sign in and see the drone list, but no incident data.
- The app can't connect yet. Phase 2 adds `POST /me/iot-attach`, which attaches
  `MercyDrones-app` to each signed-in identity (IoT Core requires it, see plan §3).
