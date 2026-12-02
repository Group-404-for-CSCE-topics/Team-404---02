// @ts-check
// Incidents API: the shared incident, its clock, missions, the shared map,
// the log, and team management. Same HTTP API (and Cognito sign-in) as the
// drone controller; a separate Lambda, so this one can manage accounts but
// can't reach drones, and the drone one can fly but can't manage accounts.
//
// Every request is checked against the caller's *current* Cognito groups
// (shared/cognito.mjs), not the groups in their token, so a role taken away
// stops working within 30 s. Permissions are in shared/roles.mjs.
//
// Routes:
//   GET    /me                                     my role and what I may do
//   POST   /me/join                                use a team code on an existing account
//   GET    /incidents/active                       the active incident + its missions + server time
//   POST   /incidents                              declare (Incident Commander)
//   GET    /incidents/{incidentId}                 one incident, active or closed
//   POST   /incidents/{incidentId}/close           close (Incident Commander)
//   GET    /incidents/{incidentId}/missions
//   POST   /missions                               launch (commanders)
//   POST   /incidents/{incidentId}/missions/{missionId}/end
//   GET|PUT /incidents/{incidentId}/annotations    the shared map (pins, boundaries)
//   GET|POST /incidents/{incidentId}/log           Alerts & log
//   GET    /team                                   accounts and roles (commanders)
//   PUT    /team/{username}/role
//   GET|POST /team/codes, DELETE /team/codes/{codeId}
//
// Every change a commander makes is written to the incident's log (when an
// incident is active) and as one JSON line to CloudWatch, with who and when.

import { randomBytes, randomUUID } from 'node:crypto';
import {
  AdminAddUserToGroupCommand,
  AdminRemoveUserFromGroupCommand,
  CognitoIdentityProviderClient,
  ListUsersCommand,
  ListUsersInGroupCommand,
} from '@aws-sdk/client-cognito-identity-provider';
import {
  DeleteItemCommand,
  DynamoDBClient,
  GetItemCommand,
  PutItemCommand,
  QueryCommand,
  ScanCommand,
  TransactWriteItemsCommand,
  UpdateItemCommand,
} from '@aws-sdk/client-dynamodb';
import { CODE_HOURS, codeId, codeStatus, generateCode, hashCode, MAX_USES_LIMIT } from '../shared/codes.mjs';
import { forgetGroups, liveGroups } from '../shared/cognito.mjs';
import {
  ASSIGNABLE_ROLES,
  assignmentError,
  can,
  CODE_ROLES,
  permissionsOf,
  ROLE_ORDER,
  ROLE_TITLES,
  ROLES,
  roleOf,
} from '../shared/roles.mjs';
import { codeFromItem, CodeRefused, useCode } from '../shared/team-codes.mjs';
import {
  BadRequest,
  elapsedSeconds,
  isoSeconds,
  newIncidentId,
  newMissionId,
  planMerge,
  validateDeclare,
  validateLogEntry,
  validateMission,
  validateSnapshot,
} from './rules.mjs';

const env = (/** @type {string} */ name) => process.env[name] ?? '';
const USER_POOL = () => env('USER_POOL_ID');
const INCIDENTS = () => env('INCIDENTS_TABLE');
const MISSIONS = () => env('MISSIONS_TABLE');
const ANNOTATIONS = () => env('ANNOTATIONS_TABLE');
const LOG = () => env('LOG_TABLE');
const CODES = () => env('TEAM_CODES_TABLE');

/** Key of the one item that says which incident is active. Declaring writes it only if it's absent. */
export const ACTIVE_KEY = 'ACTIVE';

const dynamo = new DynamoDBClient({});
const cognito = new CognitoIdentityProviderClient({});

/**
 * @typedef {{ statusCode: number, headers: Record<string, string>, body: string }} Reply
 * @typedef {{ sub: string, username: string, email: string, groups: string[], role: string | null }} Caller
 * @typedef {{
 *   routeKey?: string,
 *   pathParameters?: Record<string, string>,
 *   queryStringParameters?: Record<string, string>,
 *   body?: string,
 *   isBase64Encoded?: boolean,
 *   requestContext?: { authorizer?: { jwt?: { claims?: Record<string, any> } } },
 * }} HttpEvent
 */

class HttpError extends Error {
  constructor(/** @type {number} */ status, /** @type {string} */ message) {
    super(message);
    this.status = status;
  }
}
const forbidden = (/** @type {string} */ message) => new HttpError(403, message);
const notFound = (/** @type {string} */ message) => new HttpError(404, message);
const conflict = (/** @type {string} */ message) => new HttpError(409, message);

/** @param {number} statusCode @param {unknown} body @returns {Reply} */
const reply = (statusCode, body) => ({
  statusCode,
  headers: { 'content-type': 'application/json', 'cache-control': 'no-store' },
  body: JSON.stringify(body),
});

/** @param {HttpEvent} event */
function bodyOf(event) {
  try {
    return JSON.parse(event.isBase64Encoded ? Buffer.from(event.body ?? '', 'base64').toString() : event.body ?? '');
  } catch {
    throw new BadRequest('body must be JSON');
  }
}

/** @param {Caller} caller @param {Parameters<typeof can>[1]} action @param {string} message */
function allow(caller, action, message) {
  if (!can(caller.role, action)) throw forbidden(message);
}

const TEAM_ONLY = 'Join the team first: ask a commander for a team code.';

// ------------------------------------------------------------- audit trail

/** One structured CloudWatch line per change: searchable with Logs Insights. */
function auditLine(/** @type {string} */ event, /** @type {Caller} */ caller, /** @type {Record<string, unknown>} */ fields) {
  console.log(JSON.stringify({ event, by: caller.username, byEmail: caller.email, byRole: caller.role, ...fields }));
}

/**
 * Writes an Alerts & log entry for the incident, in the app's LogEntry format.
 * @param {{ incidentId: string, startedAtMs: number }} incident
 * @param {{ kind: string, title: string, detail: string, urgent?: boolean, author: string,
 *           coordinate?: { latitude: number, longitude: number }, colorHex?: number }} entry
 */
async function logEntry(incident, entry, nowMs = Date.now()) {
  const record = {
    id: randomUUID().toUpperCase(),
    kind: entry.kind,
    title: entry.title,
    detail: entry.detail,
    urgent: entry.urgent ?? false,
    deviceID: 'server',
    author: entry.author,
    createdAt: isoSeconds(nowMs),
    incidentId: incident.incidentId,
    elapsedSeconds: elapsedSeconds(nowMs, incident.startedAtMs),
    ...(entry.coordinate ? { coordinate: entry.coordinate } : {}),
    ...(entry.colorHex != null ? { colorHex: entry.colorHex } : {}),
  };
  await putLog(incident.incidentId, record);
}

/** @param {string} incidentId @param {Record<string, any>} record */
async function putLog(incidentId, record) {
  await dynamo
    .send(
      new PutItemCommand({
        TableName: LOG(),
        Item: {
          incidentId: { S: incidentId },
          sk: { S: `${record.createdAt}#${record.id}` },
          data: { S: JSON.stringify(record) },
        },
        ConditionExpression: 'attribute_not_exists(sk)', // a retried push isn't logged twice
      }),
    )
    .catch((error) => {
      if (error?.name !== 'ConditionalCheckFailedException') throw error;
    });
}

/** Logs to the active incident, if there is one. */
async function logToActive(/** @type {Parameters<typeof logEntry>[1]} */ entry) {
  const incident = await activeIncident();
  if (incident) await logEntry(incident, entry);
}

// --------------------------------------------------------------- incidents

/** @param {Record<string, any>} item */
function incidentFromItem(item) {
  return {
    incidentId: item.incidentId.S,
    name: item.name.S,
    type: item.type.S,
    status: item.status.S,
    startedAt: item.startedAt.S,
    startedAtMs: Number(item.startedAtMs.N),
    closedAt: item.closedAt?.S ?? null,
    declaredByEmail: item.declaredByEmail?.S ?? null,
    closedByEmail: item.closedByEmail?.S ?? null,
    origin: { latitude: Number(item.lat.N), longitude: Number(item.lon.N) },
  };
}

/** @param {string} incidentId */
async function getIncident(incidentId) {
  const { Item } = await dynamo.send(new GetItemCommand({ TableName: INCIDENTS(), Key: { incidentId: { S: incidentId } } }));
  return Item && incidentId !== ACTIVE_KEY ? incidentFromItem(Item) : null;
}

async function activeIncident() {
  const { Item } = await dynamo.send(
    new GetItemCommand({ TableName: INCIDENTS(), Key: { incidentId: { S: ACTIVE_KEY } }, ConsistentRead: true }),
  );
  return Item?.current?.S ? getIncident(Item.current.S) : null;
}

/** @param {string} incidentId */
async function requireIncident(incidentId) {
  const incident = await getIncident(incidentId);
  if (!incident) throw notFound('No such incident.');
  return incident;
}

/**
 * Declares an incident. Only one can be active: the ACTIVE item is written only
 * if absent, in the same transaction, so two commanders pressing at once get
 * one incident and one "already active".
 * @param {Caller} caller @param {ReturnType<typeof validateDeclare>} input
 */
async function declare(caller, input, nowMs = Date.now()) {
  const incidentId = newIncidentId(nowMs, randomBytes(2).toString('hex'));
  const startedAt = isoSeconds(nowMs);
  const startedAtMs = Date.parse(startedAt); // whole seconds, same as every device sees
  const name = input.name || `${input.type[0].toUpperCase()}${input.type.slice(1)} · ${startedAt.slice(0, 10)}`;
  try {
    await dynamo.send(
      new TransactWriteItemsCommand({
        TransactItems: [
          {
            Put: {
              TableName: INCIDENTS(),
              Item: { incidentId: { S: ACTIVE_KEY }, current: { S: incidentId }, since: { S: startedAt } },
              ConditionExpression: 'attribute_not_exists(incidentId)',
            },
          },
          {
            Put: {
              TableName: INCIDENTS(),
              Item: {
                incidentId: { S: incidentId },
                name: { S: name },
                type: { S: input.type },
                status: { S: 'active' },
                startedAt: { S: startedAt },
                startedAtMs: { N: String(startedAtMs) },
                lat: { N: String(input.origin.latitude) },
                lon: { N: String(input.origin.longitude) },
                declaredBy: { S: caller.username },
                declaredByEmail: { S: caller.email },
              },
              ConditionExpression: 'attribute_not_exists(incidentId)',
            },
          },
        ],
      }),
    );
  } catch (error) {
    if (/** @type {any} */ (error)?.name === 'TransactionCanceledException') {
      throw conflict('An incident is already active. Close it before declaring a new one.');
    }
    throw error;
  }
  const incident = { incidentId, startedAtMs };
  auditLine('incident_declared', caller, { incidentId, name, type: input.type });
  await logEntry(
    incident,
    {
      kind: 'incident_declared',
      title: `Incident declared · ${name}`,
      detail: `by ${caller.email} · Incident Commander`,
      urgent: true,
      author: caller.email,
      coordinate: input.origin,
    },
    nowMs,
  );
  return /** @type {NonNullable<Awaited<ReturnType<typeof getIncident>>>} */ (await getIncident(incidentId));
}

/** @param {Caller} caller @param {string} incidentId */
async function close(caller, incidentId, nowMs = Date.now()) {
  const incident = await requireIncident(incidentId);
  if (incident.status !== 'active') throw conflict('That incident is already closed.');
  const closedAt = isoSeconds(nowMs);
  try {
    await dynamo.send(
      new TransactWriteItemsCommand({
        TransactItems: [
          {
            Delete: {
              TableName: INCIDENTS(),
              Key: { incidentId: { S: ACTIVE_KEY } },
              ConditionExpression: '#current = :id',
              ExpressionAttributeNames: { '#current': 'current' },
              ExpressionAttributeValues: { ':id': { S: incidentId } },
            },
          },
          {
            Update: {
              TableName: INCIDENTS(),
              Key: { incidentId: { S: incidentId } },
              UpdateExpression: 'SET #status = :closed, closedAt = :at, closedBy = :by, closedByEmail = :email',
              ExpressionAttributeNames: { '#status': 'status' },
              ExpressionAttributeValues: {
                ':closed': { S: 'closed' },
                ':at': { S: closedAt },
                ':by': { S: caller.username },
                ':email': { S: caller.email },
              },
            },
          },
        ],
      }),
    );
  } catch (error) {
    if (/** @type {any} */ (error)?.name === 'TransactionCanceledException') throw conflict('That incident is not the active one.');
    throw error;
  }
  // Missions end with their incident.
  for (const mission of await missionsOf(incidentId)) {
    if (mission.status === 'active') await endMissionRecord(caller, incidentId, mission.missionId, closedAt);
  }
  auditLine('incident_closed', caller, { incidentId });
  await logEntry(
    incident,
    { kind: 'incident_closed', title: `Incident closed · ${incident.name}`, detail: `by ${caller.email}`, author: caller.email },
    nowMs,
  );
  return requireIncident(incidentId);
}

// ---------------------------------------------------------------- missions

/** @param {Record<string, any>} item */
function missionFromItem(item) {
  return { ...JSON.parse(item.data.S), status: item.status.S, endedAt: item.endedAt?.S ?? null };
}

/** @param {string} incidentId */
async function missionsOf(incidentId) {
  const { Items } = await dynamo.send(
    new QueryCommand({
      TableName: MISSIONS(),
      KeyConditionExpression: 'incidentId = :i',
      ExpressionAttributeValues: { ':i': { S: incidentId } },
    }),
  );
  return (Items ?? []).map(missionFromItem);
}

/**
 * Launches a mission. With no incident active, the Incident Commander's launch
 * declares one at the area; a Field Commander can't declare, so they're told so.
 * @param {Caller} caller @param {ReturnType<typeof validateMission>} input
 */
async function launch(caller, input, nowMs = Date.now()) {
  let incident = await activeIncident();
  if (!incident) {
    if (!can(caller.role, 'declareIncident')) {
      throw conflict('No incident is active. Only the Incident Commander can declare one.');
    }
    const centroid = {
      latitude: input.area.points.reduce((sum, p) => sum + p.latitude, 0) / input.area.points.length,
      longitude: input.area.points.reduce((sum, p) => sum + p.longitude, 0) / input.area.points.length,
    };
    incident = await declare(caller, { name: '', type: input.type, origin: centroid }, nowMs);
  }
  const missionId = newMissionId(nowMs, randomBytes(3).toString('hex'));
  const launchedAt = isoSeconds(nowMs);
  const mission = {
    missionId,
    incidentId: incident.incidentId,
    type: input.type,
    name: input.name || `${input.type[0].toUpperCase()}${input.type.slice(1)} search`,
    area: input.area,
    droneIds: input.droneIds,
    noDrones: input.noDrones,
    launchedAt,
    launchedByEmail: caller.email,
    launchedByRole: caller.role,
    elapsedSeconds: elapsedSeconds(nowMs, incident.startedAtMs),
  };
  await dynamo.send(
    new PutItemCommand({
      TableName: MISSIONS(),
      Item: {
        incidentId: { S: incident.incidentId },
        missionId: { S: missionId },
        status: { S: 'active' },
        data: { S: JSON.stringify(mission) },
      },
    }),
  );
  // The search area goes on everyone's map as an ordinary boundary.
  const boundary = { id: input.area.boundaryId, name: input.area.name, points: input.area.points, colorHex: input.area.colorHex, createdAt: launchedAt };
  await putAnnotation(incident.incidentId, `boundary#${boundary.id}`, 'boundary', boundary);

  const crew = input.noDrones ? 'no drones' : `${input.droneIds.length} drone${input.droneIds.length === 1 ? '' : 's'} (${input.droneIds.join(', ')})`;
  auditLine('mission_launched', caller, { incidentId: incident.incidentId, missionId, droneIds: input.droneIds, noDrones: input.noDrones });
  await logEntry(
    incident,
    {
      kind: 'mission_launched',
      title: `Mission launched · ${mission.name}`,
      detail: `${crew} · by ${caller.email}`,
      author: caller.email,
      coordinate: input.area.points[0],
      colorHex: input.area.colorHex,
    },
    nowMs,
  );
  return { incident, mission: { ...mission, status: 'active', endedAt: null } };
}

/** @param {Caller} caller @param {string} incidentId @param {string} missionId @param {string} endedAt */
async function endMissionRecord(caller, incidentId, missionId, endedAt) {
  await dynamo.send(
    new UpdateItemCommand({
      TableName: MISSIONS(),
      Key: { incidentId: { S: incidentId }, missionId: { S: missionId } },
      UpdateExpression: 'SET #status = :ended, endedAt = :at, endedByEmail = :email',
      ConditionExpression: 'attribute_exists(missionId)',
      ExpressionAttributeNames: { '#status': 'status' },
      ExpressionAttributeValues: { ':ended': { S: 'ended' }, ':at': { S: endedAt }, ':email': { S: caller.email } },
    }),
  );
}

// ----------------------------------------------------------- shared map

/** @param {string} incidentId @param {string} recordId @param {string} kind @param {Record<string, any>} record */
async function putAnnotation(incidentId, recordId, kind, record) {
  /** @type {Record<string, any>} */
  const item = {
    incidentId: { S: incidentId },
    recordId: { S: recordId },
    kind: { S: kind },
    data: { S: JSON.stringify(record) },
  };
  if (kind === 'boundary') {
    item.lastChanged = { S: record.editedAt ?? record.createdAt };
    item.colorHex = { N: String(record.colorHex) };
  }
  await dynamo.send(new PutItemCommand({ TableName: ANNOTATIONS(), Item: item }));
}

/** @param {string} incidentId */
async function storedAnnotations(incidentId) {
  /** @type {Record<string, any>[]} */
  const items = [];
  /** @type {Record<string, any> | undefined} */
  let ExclusiveStartKey;
  do {
    const page = await dynamo.send(
      new QueryCommand({
        TableName: ANNOTATIONS(),
        KeyConditionExpression: 'incidentId = :i',
        ExpressionAttributeValues: { ':i': { S: incidentId } },
        ExclusiveStartKey,
      }),
    );
    items.push(...(page.Items ?? []));
    ExclusiveStartKey = page.LastEvaluatedKey;
  } while (ExclusiveStartKey);

  const pins = new Map();
  const boundaries = new Map();
  /** @type {Map<string, string>} */
  const deletions = new Map();
  for (const item of items) {
    const record = JSON.parse(item.data.S);
    const [kind] = String(item.recordId.S).split('#');
    if (kind === 'pin') pins.set(record.id, record);
    else if (kind === 'boundary') boundaries.set(record.id, record);
    else if (kind === 'del') deletions.set(record.id, record.deletedAt);
  }
  return { pins, boundaries, deletions };
}

/** @param {Awaited<ReturnType<typeof storedAnnotations>>} stored */
function snapshotOf(stored) {
  const byTime = (/** @type {any} */ a, /** @type {any} */ b) =>
    a.createdAt === b.createdAt ? (a.id < b.id ? -1 : 1) : a.createdAt < b.createdAt ? -1 : 1;
  return {
    pins: [...stored.pins.values()].filter((p) => !stored.deletions.has(p.id)).sort(byTime),
    boundaries: [...stored.boundaries.values()].filter((b) => !stored.deletions.has(b.id)).sort(byTime),
    deletions: [...stored.deletions.entries()]
      .map(([id, deletedAt]) => ({ id, deletedAt }))
      .sort((a, b) => (a.deletedAt === b.deletedAt ? (a.id < b.id ? -1 : 1) : a.deletedAt < b.deletedAt ? -1 : 1)),
  };
}

/** @param {string} incidentId @param {ReturnType<typeof validateSnapshot>} incoming */
async function mergeAnnotations(incidentId, incoming) {
  const stored = await storedAnnotations(incidentId);
  const { puts, removes } = planMerge(stored, incoming);
  for (const put of puts) await putAnnotation(incidentId, put.recordId, put.kind, put.record);
  for (const recordId of removes) {
    await dynamo.send(
      new DeleteItemCommand({ TableName: ANNOTATIONS(), Key: { incidentId: { S: incidentId }, recordId: { S: recordId } } }),
    );
  }
  return { written: puts.length, removed: removes.length };
}

// -------------------------------------------------------------------- team

/** Everyone in the user pool with their role. */
async function listMembers() {
  /** @type {Map<string, { username: string, email: string, status: string, createdAt: string | null, role: string | null }>} */
  const members = new Map();
  /** @type {string | undefined} */
  let PaginationToken;
  do {
    const page = await cognito.send(new ListUsersCommand({ UserPoolId: USER_POOL(), PaginationToken, Limit: 60 }));
    for (const user of page.Users ?? []) {
      if (!user.Username) continue;
      const email = user.Attributes?.find((a) => a.Name === 'email')?.Value ?? user.Username;
      members.set(user.Username, {
        username: user.Username,
        email,
        status: user.UserStatus ?? 'UNKNOWN',
        createdAt: user.UserCreateDate ? isoSeconds(new Date(user.UserCreateDate).getTime()) : null,
        role: null,
      });
    }
    PaginationToken = page.PaginationToken;
  } while (PaginationToken);

  // Lowest-ranked group first, so the highest role is applied last and wins.
  for (const group of [...ROLE_ORDER].reverse()) {
    /** @type {string | undefined} */
    let NextToken;
    do {
      const page = await cognito.send(new ListUsersInGroupCommand({ UserPoolId: USER_POOL(), GroupName: group, NextToken }));
      for (const user of page.Users ?? []) {
        const member = user.Username ? members.get(user.Username) : undefined;
        if (member) member.role = group;
      }
      NextToken = page.NextToken;
    } while (NextToken);
  }
  return [...members.values()].sort((a, b) => a.email.localeCompare(b.email));
}

/** @param {Caller} caller @param {string} username @param {unknown} newRole */
async function setRole(caller, username, newRole) {
  forgetGroups(username); // decide on their groups as they are right now
  const targetGroups = await liveGroups(USER_POOL(), username).catch((error) => {
    if (error?.name === 'UserNotFoundException') throw notFound('No such account.');
    throw error;
  });
  const targetRole = roleOf(targetGroups);
  const problem = assignmentError({ actorRole: caller.role, actorUser: caller.username, targetUser: username, targetRole, newRole });
  if (problem) throw problem.startsWith('role must') ? new BadRequest(problem) : forbidden(problem);
  const role = /** @type {string} */ (newRole);

  // One assignable role at a time: add the new group, then leave the others.
  await cognito.send(new AdminAddUserToGroupCommand({ UserPoolId: USER_POOL(), Username: username, GroupName: role }));
  for (const group of ASSIGNABLE_ROLES) {
    if (group !== role && targetGroups.includes(group)) {
      await cognito.send(new AdminRemoveUserFromGroupCommand({ UserPoolId: USER_POOL(), Username: username, GroupName: group }));
    }
  }
  forgetGroups(username);

  const members = await listMembers();
  const email = members.find((m) => m.username === username)?.email ?? username;
  const from = targetRole ? ROLE_TITLES[targetRole] : 'no role';
  auditLine('role_changed', caller, { target: username, targetEmail: email, from: targetRole, to: role });
  await logToActive({
    kind: 'role_changed',
    title: `Role changed · ${email}`,
    detail: `${from} → ${ROLE_TITLES[role]} · by ${caller.email}`,
    author: caller.email,
  });
  return { username, email, role };
}

/** @param {Record<string, any>} item @param {number} nowMs */
function codeSummary(item, nowMs) {
  const code = /** @type {NonNullable<ReturnType<typeof codeFromItem>>} */ (codeFromItem(item));
  return {
    id: codeId(code.hash),
    role: code.role,
    createdByEmail: code.createdByEmail,
    createdAt: code.createdAt,
    expiresAt: isoSeconds(code.expiresAtMs),
    uses: code.uses,
    maxUses: code.maxUses,
    status: codeStatus(code, nowMs),
  };
}

async function allCodes() {
  /** @type {Record<string, any>[]} */
  const items = [];
  /** @type {Record<string, any> | undefined} */
  let ExclusiveStartKey;
  do {
    const page = await dynamo.send(new ScanCommand({ TableName: CODES(), ExclusiveStartKey }));
    items.push(...(page.Items ?? []));
    ExclusiveStartKey = page.LastEvaluatedKey;
  } while (ExclusiveStartKey);
  return items;
}

/** @param {Caller} caller @param {unknown} body */
async function createCode(caller, body, nowMs = Date.now()) {
  const b = /** @type {Record<string, any>} */ (typeof body === 'object' && body ? body : {});
  if (!CODE_ROLES.includes(b.role)) throw new BadRequest(`role must be one of: ${CODE_ROLES.join(', ')}`);
  const hours = b.hours ?? 24;
  if (!CODE_HOURS.includes(hours)) throw new BadRequest(`hours must be one of: ${CODE_HOURS.join(', ')}`);
  const maxUses = b.maxUses ?? null;
  if (maxUses !== null && (!Number.isInteger(maxUses) || maxUses < 1 || maxUses > MAX_USES_LIMIT)) {
    throw new BadRequest(`maxUses must be 1 to ${MAX_USES_LIMIT}`);
  }
  const code = generateCode();
  const hash = hashCode(code);
  const expiresAtMs = nowMs + hours * 3_600_000;
  /** @type {Record<string, any>} */
  const item = {
    codeHash: { S: hash },
    role: { S: b.role },
    expiresAtMs: { N: String(expiresAtMs) },
    // DynamoDB deletes the record 30 days after it expires.
    purgeAtEpoch: { N: String(Math.floor(expiresAtMs / 1000) + 30 * 86_400) },
    uses: { N: '0' },
    revoked: { BOOL: false },
    createdBy: { S: caller.username },
    createdByEmail: { S: caller.email },
    createdAt: { S: isoSeconds(nowMs) },
  };
  if (maxUses !== null) item.maxUses = { N: String(maxUses) };
  await dynamo.send(new PutItemCommand({ TableName: CODES(), Item: item, ConditionExpression: 'attribute_not_exists(codeHash)' }));

  const summary = codeSummary(item, nowMs);
  auditLine('code_created', caller, { codeId: summary.id, role: b.role, hours, maxUses });
  await logToActive({
    kind: 'code_created',
    title: `Team code created · ${ROLE_TITLES[b.role]}`,
    detail: `ends ${summary.expiresAt}${maxUses ? ` · ${maxUses} use${maxUses === 1 ? '' : 's'}` : ''} · by ${caller.email}`,
    author: caller.email,
  });
  // The only time the code itself is ever returned.
  return { ...summary, code };
}

/** @param {Caller} caller @param {string} id */
async function revokeCode(caller, id, nowMs = Date.now()) {
  const item = (await allCodes()).find((i) => codeId(String(i.codeHash.S)) === id);
  if (!item) throw notFound('No such team code.');
  await dynamo.send(
    new UpdateItemCommand({
      TableName: CODES(),
      Key: { codeHash: item.codeHash },
      UpdateExpression: 'SET revoked = :yes, revokedByEmail = :email',
      ExpressionAttributeValues: { ':yes': { BOOL: true }, ':email': { S: caller.email } },
    }),
  );
  auditLine('code_revoked', caller, { codeId: id });
  await logToActive({
    kind: 'code_revoked',
    title: `Team code revoked · ${ROLE_TITLES[String(item.role.S)] ?? item.role.S}`,
    detail: `by ${caller.email}`,
    author: caller.email,
  });
  return codeSummary({ ...item, revoked: { BOOL: true } }, nowMs);
}

/** @param {Caller} caller @param {unknown} body */
async function join(caller, body) {
  const code = typeof body === 'object' && body && typeof (/** @type {any} */ (body).code) === 'string' ? /** @type {any} */ (body).code : '';
  if (!code.trim()) throw new BadRequest('code is required');
  if (caller.role && caller.role !== ROLES.responder) throw conflict(`You're already on the team as ${ROLE_TITLES[caller.role]}.`);
  let role;
  try {
    role = await useCode(CODES(), code, Date.now());
  } catch (error) {
    if (error instanceof CodeRefused) throw forbidden(error.message);
    throw error;
  }
  if (caller.role === ROLES.responder && role === ROLES.responder) throw conflict("You're already on the team as Responder.");
  await cognito.send(new AdminAddUserToGroupCommand({ UserPoolId: USER_POOL(), Username: caller.username, GroupName: role }));
  if (caller.role === ROLES.responder && role !== ROLES.responder) {
    await cognito.send(new AdminRemoveUserFromGroupCommand({ UserPoolId: USER_POOL(), Username: caller.username, GroupName: ROLES.responder }));
  }
  forgetGroups(caller.username);
  auditLine('team_joined', caller, { role });
  await logToActive({ kind: 'role_changed', title: `Joined the team · ${caller.email}`, detail: `${ROLE_TITLES[role]} · team code`, author: caller.email });
  return me({ ...caller, groups: [role], role });
}

/** @param {Caller} caller */
function me(caller) {
  return {
    username: caller.username,
    email: caller.email,
    role: caller.role,
    roleTitle: caller.role ? ROLE_TITLES[caller.role] : null,
    isPilot: caller.groups.includes(ROLES.pilot),
    permissions: permissionsOf(caller.role),
  };
}

// ------------------------------------------------------------------ routes

/** @param {HttpEvent} event @param {Caller} caller */
async function route(event, caller) {
  const p = event.pathParameters ?? {};
  const nowMs = Date.now();
  switch (event.routeKey) {
    case 'GET /me':
      return reply(200, me(caller));
    case 'POST /me/join':
      return reply(200, await join(caller, bodyOf(event)));

    case 'GET /incidents/active': {
      allow(caller, 'readIncident', TEAM_ONLY);
      const incident = await activeIncident();
      const missions = incident ? await missionsOf(incident.incidentId) : [];
      // serverTimeMs lets every phone correct for its own clock, so all of them show the same T+.
      return reply(200, { incident, missions, serverTimeMs: Date.now() });
    }
    case 'POST /incidents': {
      allow(caller, 'declareIncident', 'Only the Incident Commander can declare an incident.');
      return reply(201, { incident: await declare(caller, validateDeclare(bodyOf(event)), nowMs), serverTimeMs: Date.now() });
    }
    case 'GET /incidents/{incidentId}':
      allow(caller, 'readIncident', TEAM_ONLY);
      return reply(200, { incident: await requireIncident(p.incidentId), serverTimeMs: Date.now() });
    case 'POST /incidents/{incidentId}/close':
      allow(caller, 'closeIncident', 'Only the Incident Commander can close the incident.');
      return reply(200, { incident: await close(caller, p.incidentId, nowMs) });

    case 'GET /incidents/{incidentId}/missions':
      allow(caller, 'readIncident', TEAM_ONLY);
      return reply(200, { missions: await missionsOf(p.incidentId) });
    case 'POST /missions':
      allow(caller, 'launchMission', 'Only commanders can launch a mission.');
      return reply(201, { ...(await launch(caller, validateMission(bodyOf(event)), nowMs)), serverTimeMs: Date.now() });
    case 'POST /incidents/{incidentId}/missions/{missionId}/end': {
      allow(caller, 'endMission', 'Only commanders can end a mission.');
      const incident = await requireIncident(p.incidentId);
      const mission = (await missionsOf(p.incidentId)).find((m) => m.missionId === p.missionId);
      if (!mission) throw notFound('No such mission.');
      if (mission.status !== 'active') throw conflict('That mission has already ended.');
      await endMissionRecord(caller, p.incidentId, p.missionId, isoSeconds(nowMs));
      auditLine('mission_ended', caller, { incidentId: p.incidentId, missionId: p.missionId });
      await logEntry(incident, { kind: 'mission_ended', title: `Mission ended · ${mission.name}`, detail: `by ${caller.email}`, author: caller.email }, nowMs);
      return reply(200, { missions: await missionsOf(p.incidentId) });
    }

    case 'GET /incidents/{incidentId}/annotations':
      allow(caller, 'readIncident', TEAM_ONLY);
      await requireIncident(p.incidentId);
      return reply(200, snapshotOf(await storedAnnotations(p.incidentId)));
    case 'PUT /incidents/{incidentId}/annotations': {
      allow(caller, 'editMap', TEAM_ONLY);
      const snapshot = validateSnapshot(bodyOf(event));
      // Closed incidents still accept late edits from phones that were offline.
      await requireIncident(p.incidentId);
      return reply(200, await mergeAnnotations(p.incidentId, snapshot));
    }

    case 'GET /incidents/{incidentId}/log': {
      allow(caller, 'readIncident', TEAM_ONLY);
      /** @type {any[]} */
      const entries = [];
      /** @type {Record<string, any> | undefined} */
      let ExclusiveStartKey;
      do {
        const page = await dynamo.send(
          new QueryCommand({
            TableName: LOG(),
            KeyConditionExpression: 'incidentId = :i',
            ExpressionAttributeValues: { ':i': { S: p.incidentId } },
            ScanIndexForward: false,
            ExclusiveStartKey,
          }),
        );
        entries.push(...(page.Items ?? []).map((i) => JSON.parse(String(i.data.S))));
        ExclusiveStartKey = page.LastEvaluatedKey;
      } while (ExclusiveStartKey && entries.length < 2000);
      return reply(200, { entries });
    }
    case 'POST /incidents/{incidentId}/log': {
      allow(caller, 'editMap', TEAM_ONLY);
      const entry = validateLogEntry(bodyOf(event));
      await requireIncident(p.incidentId);
      // The server records who sent it; a device can't log in someone else's name.
      await putLog(p.incidentId, { ...entry, incidentId: p.incidentId, author: caller.email });
      return reply(201, { id: entry.id });
    }

    case 'GET /team':
      allow(caller, 'manageTeam', 'Only commanders can see the team list.');
      return reply(200, { members: await listMembers() });
    case 'PUT /team/{username}/role': {
      const body = bodyOf(event);
      return reply(200, await setRole(caller, decodeURIComponent(p.username), body?.role));
    }
    case 'GET /team/codes': {
      allow(caller, 'manageTeam', 'Only commanders can manage team codes.');
      const codes = (await allCodes())
        .map((item) => codeSummary(item, nowMs))
        .sort((a, b) => String(b.createdAt).localeCompare(String(a.createdAt)));
      return reply(200, { codes });
    }
    case 'POST /team/codes':
      allow(caller, 'manageTeam', 'Only commanders can create team codes.');
      return reply(201, await createCode(caller, bodyOf(event), nowMs));
    case 'DELETE /team/codes/{codeId}':
      allow(caller, 'manageTeam', 'Only commanders can revoke team codes.');
      return reply(200, await revokeCode(caller, p.codeId, nowMs));

    default:
      return reply(404, { error: 'not found' });
  }
}

/** @param {HttpEvent} event @returns {Promise<Reply>} */
export async function handler(event) {
  const claims = event?.requestContext?.authorizer?.jwt?.claims ?? {};
  const username = String(claims['cognito:username'] ?? claims.sub ?? '');
  try {
    if (!username) throw new HttpError(401, 'Sign in first.');
    const groups = await liveGroups(USER_POOL(), username);
    /** @type {Caller} */
    const caller = { sub: String(claims.sub ?? ''), username, email: String(claims.email ?? username), groups, role: roleOf(groups) };
    return await route(event, caller);
  } catch (error) {
    if (error instanceof BadRequest) return reply(400, { error: error.message });
    if (error instanceof HttpError) return reply(error.status, { error: error.message });
    console.error('incidents failed', error);
    return reply(500, { error: 'internal error' });
  }
}
