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
//   GET    /drones                       registered drones + last known state + takeover
//   POST   /drones/{droneId}/commands    send a command (pilots, or the commander who took over)
//   GET    /drones/{droneId}/commands    recent commands with their acks
//   POST   /drones/{droneId}/takeover    Emergency takeover (commanders)
//   DELETE /drones/{droneId}/takeover    hand control back (the holder, or any commander)
//
// Who may fly is checked against the caller's *current* Cognito groups
// (shared/cognito.mjs, cached 30 s), so a pilot whose role is taken away is
// locked out within 30 s instead of when their sign-in token expires.
//
// Emergency takeover is the commanders' last line of defense. It locks the
// drone to that commander (DroneLocks table), sends Stop (hover) at once so
// whatever the pilot was doing ends, and refuses every other pilot's commands
// until the commander releases it. It is logged as urgent in the incident log.
//
// The SDK v3 clients ship with the Lambda Node.js runtime; nothing is bundled.

import { randomBytes, randomUUID } from 'node:crypto';
import { DescribeEndpointCommand, IoTClient, ListThingsCommand } from '@aws-sdk/client-iot';
import {
  GetRetainedMessageCommand,
  GetThingShadowCommand,
  IoTDataPlaneClient,
  PublishCommand,
} from '@aws-sdk/client-iot-data-plane';
import {
  DeleteItemCommand,
  DynamoDBClient,
  GetItemCommand,
  PutItemCommand,
  QueryCommand,
  ScanCommand,
  UpdateItemCommand,
} from '@aws-sdk/client-dynamodb';
import { liveGroups } from '../shared/cognito.mjs';
import { can, isPilot, ROLE_TITLES, roleOf } from '../shared/roles.mjs';
import { BadRequest, buildCommand, describe, DRONE_ID_PATTERN, isoSeconds } from './commands.mjs';

const TABLE = process.env.COMMAND_LOG_TABLE ?? '';
/** MQTT topic level 2. Drones subscribe to this when they start (drone/link.py), so it stays fixed. */
const INCIDENT = process.env.INCIDENT_ID ?? 'default';
const KEEP_DAYS = Number(process.env.KEEP_DAYS ?? 30);
const env = (/** @type {string} */ name) => process.env[name] ?? '';
const ACTIVE_CACHE_MS = 10_000;

/**
 * @typedef {{ statusCode: number, headers: Record<string, string>, body: string }} Reply
 * @typedef {{ username: string, email: string, groups: string[], role: string | null }} Caller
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

/** @param {Claims} claims @returns {Promise<Caller>} */
async function callerOf(claims) {
  const username = String(claims['cognito:username'] ?? claims.sub ?? '');
  const groups = username ? await liveGroups(env('USER_POOL_ID'), username) : [];
  return { username, email: String(claims.email ?? ''), groups, role: roleOf(groups) };
}

// ------------------------------------------------------ incident + takeover

/** @type {{ value: { incidentId: string, startedAtMs: number } | null, at: number } | undefined} */
let activeCache;

/** For tests: forget the cached active incident. */
export function clearIncidentCache() {
  activeCache = undefined;
}

/** The declared incident, if any (Incidents table, written by the incidents API). */
async function activeIncident() {
  if (!env('INCIDENTS_TABLE')) return null;
  if (activeCache && Date.now() - activeCache.at < ACTIVE_CACHE_MS) return activeCache.value;
  const get = (/** @type {string} */ id) =>
    dynamo.send(new GetItemCommand({ TableName: env('INCIDENTS_TABLE'), Key: { incidentId: { S: id } } }));
  const pointer = (await get('ACTIVE')).Item?.current?.S;
  const item = pointer ? (await get(pointer)).Item : undefined;
  const value = item ? { incidentId: String(item.incidentId.S), startedAtMs: Number(item.startedAtMs.N) } : null;
  activeCache = { value, at: Date.now() };
  return value;
}

/** Writes an urgent-or-not entry to the active incident's Alerts & log. */
async function logToIncident(/** @type {{ kind: string, title: string, detail: string, urgent: boolean, author: string }} */ entry) {
  const incident = await activeIncident();
  if (!incident || !env('LOG_TABLE')) return;
  const nowMs = Date.now();
  const createdAt = isoSeconds(nowMs);
  const id = randomUUID().toUpperCase();
  const record = {
    id,
    ...entry,
    deviceID: 'server',
    createdAt,
    incidentId: incident.incidentId,
    elapsedSeconds: Math.floor((nowMs - incident.startedAtMs) / 1000),
  };
  await dynamo.send(
    new PutItemCommand({
      TableName: env('LOG_TABLE'),
      Item: { incidentId: { S: incident.incidentId }, sk: { S: `${createdAt}#${id}` }, data: { S: JSON.stringify(record) } },
    }),
  );
}

/** @param {string} droneId */
async function getLock(droneId) {
  if (!env('LOCKS_TABLE')) return null;
  const { Item } = await dynamo.send(
    new GetItemCommand({ TableName: env('LOCKS_TABLE'), Key: { droneId: { S: droneId } }, ConsistentRead: true }),
  );
  return Item ? lockFromItem(Item) : null;
}

/** @param {Record<string, any>} item */
const lockFromItem = (item) => ({
  holder: String(item.holder.S),
  byEmail: String(item.holderEmail.S),
  byRole: String(item.holderRole.S),
  since: String(item.since.S),
});

async function allLocks() {
  if (!env('LOCKS_TABLE')) return new Map();
  const { Items } = await dynamo.send(new ScanCommand({ TableName: env('LOCKS_TABLE') }));
  return new Map((Items ?? []).map((item) => [String(item.droneId.S), lockFromItem(item)]));
}

/** Why `caller` may not fly `droneId` right now, or null if they may. */
async function flightRefusal(/** @type {Caller} */ caller, /** @type {string} */ droneId) {
  const lock = await getLock(droneId);
  if (lock) {
    if (lock.holder !== caller.username) {
      return {
        status: 409,
        error: `${lock.byEmail} (${ROLE_TITLES[lock.byRole] ?? lock.byRole}) has taken over ${droneId}. Commands from anyone else are refused until it's released.`,
      };
    }
    if (!can(caller.role, 'takeover')) return { status: 403, error: 'You are no longer a commander.' };
    return null;
  }
  if (isPilot(caller.groups)) return null;
  return can(caller.role, 'takeover')
    ? { status: 403, error: 'Commanders fly only after an Emergency takeover.' }
    : { status: 403, error: 'Only pilots can fly drones.' };
}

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
  const locks = await allLocks();
  const withTakeover = drones.map((drone) => ({ ...drone, takeover: locks.get(drone.droneId) ?? null }));
  withTakeover.sort((a, b) => a.droneId.localeCompare(b.droneId));
  return reply(200, { incidentId: INCIDENT, drones: withTakeover });
}

/** POST /drones/{droneId}/commands
 * @param {HttpEvent} event @param {string} droneId @param {Claims} claims @returns {Promise<Reply>} */
async function sendCommand(event, droneId, claims) {
  const caller = await callerOf(claims);
  const refusal = await flightRefusal(caller, droneId);
  if (refusal) return reply(refusal.status, { error: refusal.error });
  let body;
  try {
    body = JSON.parse(event.isBase64Encoded ? Buffer.from(event.body ?? '', 'base64').toString() : event.body ?? '');
  } catch {
    return reply(400, { error: 'body must be JSON' });
  }
  const { command, commandTopic, summary } = await publish(droneId, body, claims, caller);
  return reply(202, { commandId: command.commandId, topic: commandTopic, summary, command });
}

/** Builds, publishes, saves and logs one command. Throws BadRequest for invalid input.
 * @param {string} droneId @param {unknown} body @param {Claims} claims @param {Caller} caller */
async function publish(droneId, body, claims, caller) {
  const nowMs = Date.now();
  const command = buildCommand({
    droneId,
    body,
    issuedBy: String(claims.sub ?? 'unknown'),
    nowMs,
    random: randomBytes(4).toString('hex'),
  });
  const incident = await activeIncident();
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
        issuedByRole: { S: caller.role ?? 'none' },
        ...(incident ? { declaredIncidentId: { S: incident.incidentId } } : {}),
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
    issuedByRole: caller.role,
    declaredIncidentId: incident?.incidentId ?? null,
    command,
  });
  return { command, commandTopic, summary };
}

/** POST /drones/{droneId}/takeover: a commander takes the drone and it stops at once.
 * @param {string} droneId @param {Claims} claims */
async function takeOver(droneId, claims) {
  const caller = await callerOf(claims);
  if (!can(caller.role, 'takeover')) return reply(403, { error: 'Only commanders can take over a drone.' });
  const current = await getLock(droneId);
  if (current && current.holder !== caller.username) {
    return reply(409, { error: `${current.byEmail} (${ROLE_TITLES[current.byRole] ?? current.byRole}) already has control of ${droneId}.` });
  }
  const since = isoSeconds(Date.now());
  await dynamo.send(
    new PutItemCommand({
      TableName: env('LOCKS_TABLE'),
      Item: {
        droneId: { S: droneId },
        holder: { S: caller.username },
        holderEmail: { S: caller.email },
        holderRole: { S: String(caller.role) },
        since: { S: current?.since ?? since },
      },
    }),
  );
  // Whatever the pilot was doing ends now: the drone holds position for the commander.
  const { command } = await publish(droneId, { type: 'hover' }, claims, caller);
  const title = ROLE_TITLES[String(caller.role)];
  process.stdout.write(JSON.stringify({ event: 'drone_takeover', droneId, by: caller.username, byEmail: caller.email, byRole: caller.role }) + '\n');
  await logToIncident({
    kind: 'drone_takeover',
    title: `Emergency takeover · ${droneId}`,
    detail: `${caller.email} (${title}) took control; drone told to hover`,
    urgent: true,
    author: caller.email,
  });
  return reply(200, { droneId, takeover: { holder: caller.username, byEmail: caller.email, byRole: caller.role, since }, commandId: command.commandId });
}

/** DELETE /drones/{droneId}/takeover: back to the pilots. The holder or any commander may release.
 * @param {string} droneId @param {Claims} claims */
async function release(droneId, claims) {
  const caller = await callerOf(claims);
  const lock = await getLock(droneId);
  if (!lock) return reply(200, { droneId, takeover: null });
  if (lock.holder !== caller.username && !can(caller.role, 'takeover')) {
    return reply(403, { error: 'Only the commander who took over, or another commander, can release it.' });
  }
  await dynamo.send(new DeleteItemCommand({ TableName: env('LOCKS_TABLE'), Key: { droneId: { S: droneId } } }));
  process.stdout.write(JSON.stringify({ event: 'drone_released', droneId, by: caller.username, byEmail: caller.email, heldBy: lock.byEmail }) + '\n');
  await logToIncident({
    kind: 'drone_released',
    title: `Control released · ${droneId}`,
    detail: `by ${caller.email}; pilots can fly it again`,
    urgent: false,
    author: caller.email,
  });
  return reply(200, { droneId, takeover: null });
}

/** GET /drones/{droneId}/commands?limit=25
 * Anyone signed in can see what was sent, but only pilots and commanders see who sent it:
 * self sign-up is open, so a watch-only account may be a stranger.
 * @param {HttpEvent} event @param {string} droneId @param {Claims} claims @returns {Promise<Reply>} */
async function recentCommands(event, droneId, claims) {
  const caller = await callerOf(claims);
  const seesWho = isPilot(caller.groups) || can(caller.role, 'takeover');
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
    issuedByEmail: seesWho ? item.issuedByEmail?.S || null : null,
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
      case 'POST /drones/{droneId}/takeover':
        if (!DRONE_ID_PATTERN.test(droneId)) return reply(400, { error: 'bad drone ID' });
        return await takeOver(droneId, claims);
      case 'DELETE /drones/{droneId}/takeover':
        if (!DRONE_ID_PATTERN.test(droneId)) return reply(400, { error: 'bad drone ID' });
        return await release(droneId, claims);
      default:
        return reply(404, { error: 'not found' });
    }
  } catch (error) {
    if (error instanceof BadRequest) return reply(400, { error: error.message });
    console.error('drone-control failed', error);
    return reply(500, { error: 'internal error' });
  }
}
