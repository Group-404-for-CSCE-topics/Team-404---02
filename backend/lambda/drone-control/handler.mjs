// @ts-check
// Drone control API (API Gateway HTTP API, payload v2) and the IoT rule that
// records each drone's ack. Every command the controller sends:
//   1. is checked (signed in, in the `pilot` group, valid fields)
//   2. is published to mercy/{incident}/drones/{droneId}/cmd (QoS 1)
//   3. is written to the CommandLog table
//   4. is logged as one JSON line in /mercydrones/drone-control, which also
//      feeds the MercyDrones/CommandsSent metric (CloudWatch embedded metrics)
// so it can be seen in the IoT MQTT test client, DynamoDB, CloudWatch Logs
// and the MercyDrones-DroneControl dashboard.
//
// Routes:
//   GET  /drones                       registered drones + last known state
//   POST /drones/{droneId}/commands    send a command (pilots only)
//   GET  /drones/{droneId}/commands    recent commands with their acks
//
// The SDK v3 clients ship with the Lambda Node.js runtime; nothing is bundled.

import { randomBytes } from 'node:crypto';
import { DescribeEndpointCommand, IoTClient, ListThingsCommand } from '@aws-sdk/client-iot';
import {
  GetRetainedMessageCommand,
  GetThingShadowCommand,
  IoTDataPlaneClient,
  PublishCommand,
} from '@aws-sdk/client-iot-data-plane';
import { DynamoDBClient, PutItemCommand, QueryCommand, UpdateItemCommand } from '@aws-sdk/client-dynamodb';
import { BadRequest, buildCommand, describe, DRONE_ID_PATTERN, groupsFrom, isoSeconds } from './commands.mjs';

const TABLE = process.env.COMMAND_LOG_TABLE ?? '';
const INCIDENT = process.env.INCIDENT_ID ?? 'default';
const PILOT_GROUP = process.env.PILOT_GROUP ?? 'pilot';
const KEEP_DAYS = Number(process.env.KEEP_DAYS ?? 30);

/**
 * @typedef {{ statusCode: number, headers: Record<string, string>, body: string }} Reply
 * @typedef {Record<string, any>} Claims
 * @typedef {{
 *   routeKey?: string,
 *   pathParameters?: Record<string, string>,
 *   queryStringParameters?: Record<string, string>,
 *   body?: string,
 *   isBase64Encoded?: boolean,
 *   requestContext?: { authorizer?: { jwt?: { claims?: Claims } } },
 * }} HttpEvent
 * @typedef {{ ackDroneId: string, commandId?: unknown, result?: unknown, reason?: unknown, createdAt?: unknown }} AckEvent
 */

const iot = new IoTClient({});
const dynamo = new DynamoDBClient({});
/** @type {Promise<IoTDataPlaneClient> | undefined} */
let dataPlane;

/** Publishing needs the account's own ATS endpoint; look it up once per cold start. */
function data() {
  dataPlane ??= iot
    .send(new DescribeEndpointCommand({ endpointType: 'iot:Data-ATS' }))
    .then(({ endpointAddress }) => new IoTDataPlaneClient({ endpoint: `https://${endpointAddress}` }))
    .catch((error) => {
      dataPlane = undefined; // try again on the next request
      throw error;
    });
  return dataPlane;
}

/** @param {string} droneId @param {string} leaf */
const topic = (droneId, leaf) => `mercy/${INCIDENT}/drones/${droneId}/${leaf}`;
/** @param {Uint8Array | undefined} bytes */
const decode = (bytes) => JSON.parse(new TextDecoder().decode(bytes));

/** One line of CloudWatch embedded-metric JSON: a searchable log entry and a metric in one. */
/**
 * @param {string} metric
 * @param {string} dimension
 * @param {unknown} value
 * @param {Record<string, unknown>} fields
 */
function emit(metric, dimension, value, fields) {
  process.stdout.write(
    JSON.stringify({
      _aws: {
        Timestamp: Date.now(),
        CloudWatchMetrics: [
          { Namespace: 'MercyDrones', Dimensions: [[dimension]], Metrics: [{ Name: metric, Unit: 'Count' }] },
        ],
      },
      [dimension]: value,
      [metric]: 1,
      incidentId: INCIDENT,
      ...fields,
    }) + '\n',
  );
}

/** @param {number} statusCode @param {unknown} body @returns {Reply} */
const reply = (statusCode, body) => ({
  statusCode,
  headers: { 'content-type': 'application/json' },
  body: JSON.stringify(body),
});

// ------------------------------------------------------------------ routes

/** GET /drones: every IoT thing with its shadow and retained online status. */
async function listDrones() {
  const client = await data();
  /** @type {string[]} */
  const names = [];
  /** @type {string | undefined} */
  let nextToken;
  do {
    /** @type {import('@aws-sdk/client-iot').ListThingsCommandOutput} */
    const page = await iot.send(new ListThingsCommand({ nextToken, maxResults: 100 }));
    for (const thing of page.things ?? []) {
      if (thing.thingName && DRONE_ID_PATTERN.test(thing.thingName)) names.push(thing.thingName);
    }
    nextToken = page.nextToken;
  } while (nextToken);

  const drones = await Promise.all(
    names.map(async (droneId) => {
      const [shadow, status] = await Promise.all([
        client
          .send(new GetThingShadowCommand({ thingName: droneId, shadowName: 'state' }))
          .then((r) => decode(r.payload)?.state?.reported ?? null)
          .catch(() => null), // never reported yet
        client
          .send(new GetRetainedMessageCommand({ topic: topic(droneId, 'status') }))
          .then((r) => decode(r.payload))
          .catch(() => null),
      ]);
      return {
        droneId,
        online: status?.online === true,
        status: status?.status ?? shadow?.status ?? null,
        battery: shadow?.battery ?? null,
        lat: shadow?.lat ?? null,
        lon: shadow?.lon ?? null,
        altM: shadow?.altM ?? null,
        headingDeg: shadow?.headingDeg ?? null,
        speedMps: shadow?.speedMps ?? null,
        lastSeen: shadow?.lastSeen ?? null,
      };
    }),
  );
  drones.sort((a, b) => a.droneId.localeCompare(b.droneId));
  return reply(200, { incidentId: INCIDENT, drones });
}

/** POST /drones/{droneId}/commands
 * @param {HttpEvent} event @param {string} droneId @param {Claims} claims @returns {Promise<Reply>} */
async function sendCommand(event, droneId, claims) {
  if (!groupsFrom(claims['cognito:groups']).includes(PILOT_GROUP)) {
    return reply(403, { error: `Only members of the "${PILOT_GROUP}" group can fly drones.` });
  }
  let body;
  try {
    body = JSON.parse(event.isBase64Encoded ? Buffer.from(event.body ?? '', 'base64').toString() : event.body ?? '');
  } catch {
    return reply(400, { error: 'body must be JSON' });
  }

  const nowMs = Date.now();
  const command = buildCommand({
    droneId,
    body,
    issuedBy: String(claims.sub ?? 'unknown'),
    nowMs,
    random: randomBytes(4).toString('hex'),
  });
  const commandTopic = topic(droneId, 'cmd');
  const summary = describe(command);

  await (await data()).send(
    new PublishCommand({ topic: commandTopic, qos: 1, payload: new TextEncoder().encode(JSON.stringify(command)) }),
  );
  await dynamo.send(
    new PutItemCommand({
      TableName: TABLE,
      Item: {
        droneId: { S: droneId },
        commandId: { S: String(command.commandId) },
        type: { S: String(command.type) },
        summary: { S: summary },
        command: { S: JSON.stringify(command) },
        topic: { S: commandTopic },
        issuedBy: { S: String(command.issuedBy) },
        issuedByEmail: { S: String(claims.email ?? '') },
        createdAt: { S: isoSeconds(nowMs) },
        expiresAtEpoch: { N: String(Math.floor(nowMs / 1000) + KEEP_DAYS * 86_400) },
      },
    }),
  );
  emit('CommandsSent', 'CommandType', command.type, {
    event: 'drone_command',
    droneId,
    commandId: command.commandId,
    summary,
    topic: commandTopic,
    issuedBy: command.issuedBy,
    issuedByEmail: claims.email ?? null,
    command,
  });
  return reply(202, { commandId: command.commandId, topic: commandTopic, summary, command });
}

/** GET /drones/{droneId}/commands?limit=25
 * Anyone signed in can see what was sent, but only pilots see who sent it:
 * self sign-up is open, so a watch-only account may be a stranger.
 * @param {HttpEvent} event @param {string} droneId @param {Claims} claims @returns {Promise<Reply>} */
async function recentCommands(event, droneId, claims) {
  const isPilot = groupsFrom(claims['cognito:groups']).includes(PILOT_GROUP);
  const limit = Math.min(Math.max(Number(event.queryStringParameters?.limit ?? 25) || 25, 1), 100);
  const result = await dynamo.send(
    new QueryCommand({
      TableName: TABLE,
      KeyConditionExpression: 'droneId = :d',
      ExpressionAttributeValues: { ':d': { S: droneId } },
      ScanIndexForward: false,
      Limit: limit,
    }),
  );
  const commands = (result.Items ?? []).map((item) => ({
    commandId: item.commandId?.S,
    type: item.type?.S,
    summary: item.summary?.S,
    createdAt: item.createdAt?.S,
    issuedByEmail: isPilot ? item.issuedByEmail?.S || null : null,
    ack: item.ackResult ? { result: item.ackResult.S, reason: item.ackReason?.S ?? null, at: item.ackAt?.S ?? null } : null,
  }));
  return reply(200, { droneId, commands });
}

// ------------------------------------------------------------- IoT acks

/** IoT rule: SELECT *, topic(4) AS ackDroneId FROM 'mercy/+/drones/+/cmd/ack'.
 *  topic(4) is the drone that published, which its IoT policy guarantees.
 * @param {AckEvent} ack */
async function recordAck(ack) {
  const droneId = String(ack.ackDroneId);
  const result = String(ack.result ?? 'unknown');
  emit('CommandAcks', 'Result', result, {
    event: 'drone_ack',
    droneId,
    commandId: ack.commandId ?? null,
    reason: ack.reason ?? null,
  });
  if (typeof ack.commandId !== 'string' || !DRONE_ID_PATTERN.test(droneId)) return;
  await dynamo
    .send(
      new UpdateItemCommand({
        TableName: TABLE,
        Key: { droneId: { S: droneId }, commandId: { S: ack.commandId } },
        // Commands sent from the MQTT test client aren't in the table; don't create half rows for them.
        ConditionExpression: 'attribute_exists(commandId)',
        UpdateExpression: 'SET ackResult = :r, ackReason = :why, ackAt = :at',
        ExpressionAttributeValues: {
          ':r': { S: result },
          ':why': ack.reason ? { S: String(ack.reason) } : { NULL: true },
          ':at': { S: typeof ack.createdAt === 'string' ? ack.createdAt : isoSeconds(Date.now()) },
        },
      }),
    )
    .catch((error) => {
      if (error?.name !== 'ConditionalCheckFailedException') throw error;
    });
}

// ----------------------------------------------------------------- entry

/**
 * @param {HttpEvent | AckEvent} input
 * @returns {Promise<Reply | undefined>} undefined for IoT rule invocations
 */
export async function handler(input) {
  if ('ackDroneId' in input) {
    await recordAck(input);
    return undefined;
  }
  /** @type {HttpEvent} */
  const event = input;

  const claims = event?.requestContext?.authorizer?.jwt?.claims ?? {};
  const droneId = event?.pathParameters?.droneId ?? '';
  try {
    switch (event?.routeKey) {
      case 'GET /drones':
        return await listDrones();
      case 'POST /drones/{droneId}/commands':
        if (!DRONE_ID_PATTERN.test(droneId)) return reply(400, { error: 'bad drone ID' });
        return await sendCommand(event, droneId, claims);
      case 'GET /drones/{droneId}/commands':
        if (!DRONE_ID_PATTERN.test(droneId)) return reply(400, { error: 'bad drone ID' });
        return await recentCommands(event, droneId, claims);
      default:
        return reply(404, { error: 'not found' });
    }
  } catch (error) {
    if (error instanceof BadRequest) return reply(400, { error: error.message });
    console.error('drone-control failed', error);
    return reply(500, { error: 'internal error' });
  }
}
