# MercyDrones backend (AWS CDK)

Phase 1 of [docs/backend-plan.md](../docs/backend-plan.md). One stack, `MercyDrones`, in **us-west-2**:

| What | Resources |
|---|---|
| Sign-in | Cognito User Pool (admin-invite only, Lite plan), `pilot` and `responder` groups, an Identity Pool that maps each group to an IAM role |
| Drone permissions | IoT policy `MercyDrones-drone`: a drone can only connect as itself and use its own topics and shadow |
| App permissions | IoT policy `MercyDrones-app` (attached to each signed-in identity in Phase 2). Only `PilotRole` may publish commands |
| Data | DynamoDB on-demand tables `Annotations`, `IncidentLog`, `Detections`, `Devices` (point-in-time recovery on) |
| Cost alarm | $25/month AWS Budget emailing at $10 actual, $25 actual and $25 forecast |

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
npm run register-drone -- SIM-01
```

That writes `drone/certs/SIM-01/` (certificate, private key, config). The
folder is git-ignored; never commit it. Then:

```bash
cd ../drone && python3 -m venv .venv && .venv/bin/pip install -r requirements.txt
```
```bash
.venv/bin/python sim.py SIM-01 --detections
```

**Phase 1 demo:** in the AWS console open **IoT Core → MQTT test client**,
subscribe to `mercy/#`, and watch the telemetry (1 Hz), status changes and
detections arrive. Publish a command to `mercy/default/drones/SIM-01/cmd`, e.g.

```json
{ "v": 1, "commandId": "test-1", "type": "return_home", "expiresAt": "2026-12-31T00:00:00Z" }
```

and the ack appears on `mercy/default/drones/SIM-01/cmd/ack`. `expiresAt` must be
in the future, in UTC, with whole seconds. Each command needs a new `commandId`.
Shadows are under **IoT Core → All devices → Things → SIM-01 → Device Shadows → state**.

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
- Create responder accounts in the Cognito console (or `aws cognito-idp
  admin-create-user`) and add them to the `pilot` or `responder` group. Users in
  no group get responder permissions.
- The app can't connect yet. Phase 2 adds `POST /me/iot-attach`, which attaches
  `MercyDrones-app` to each signed-in identity (IoT Core requires it, see plan §3).
