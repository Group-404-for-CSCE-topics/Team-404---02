import assert from 'node:assert/strict';
import { beforeEach, test } from 'node:test';
import { CognitoIdentityProviderClient } from '@aws-sdk/client-cognito-identity-provider';
import { DynamoDBClient } from '@aws-sdk/client-dynamodb';
import { FakeDynamo } from './fake-dynamo.ts';
import { assignmentError, can, permissionsOf, roleOf } from '../lambda/shared/roles.mjs';
import { ALPHABET, codeStatus, generateCode, hashCode, normalizeCode } from '../lambda/shared/codes.mjs';
import {
  BadRequest,
  elapsedSeconds,
  newIncidentId,
  planMerge,
  validateLogEntry,
  validateMission,
  validateSnapshot,
} from '../lambda/incidents/rules.mjs';

// ------------------------------------------------------------------- roles

const IC = 'incident_commander';
const FC = 'field_commander';

test('role matrix: who may do what', () => {
  const matrix: Record<string, string[]> = {
    [IC]: ['readIncident', 'editMap', 'declareIncident', 'closeIncident', 'launchMission', 'endMission', 'manageTeam', 'appointFieldCommander', 'takeover'],
    [FC]: ['readIncident', 'editMap', 'launchMission', 'endMission', 'manageTeam', 'takeover'],
    pilot: ['readIncident', 'editMap'],
    responder: ['readIncident', 'editMap'],
  };
  for (const [role, actions] of Object.entries(matrix)) assert.deepEqual(permissionsOf(role), actions, role);
  // Signed up without a team code: no access to incident data at all.
  assert.deepEqual(permissionsOf(null), []);
  assert.equal(can(null, 'readIncident'), false);
});

test('the highest group wins', () => {
  assert.equal(roleOf(['pilot', FC]), FC);
  assert.equal(roleOf(['responder', 'pilot']), 'pilot');
  assert.equal(roleOf([]), null);
});

test('role changes: commanders switch pilot ↔ responder; only the IC handles Field Commanders', () => {
  const change = (actorRole: string | null, targetRole: string | null, newRole: unknown, self = false) =>
    assignmentError({ actorRole, actorUser: 'a', targetUser: self ? 'a' : 'b', targetRole, newRole });
  assert.equal(change(IC, 'responder', 'pilot'), null);
  assert.equal(change(FC, 'pilot', 'responder'), null);
  assert.equal(change(FC, null, 'responder'), null);
  assert.equal(change(IC, 'pilot', FC), null);
  assert.equal(change(IC, FC, 'pilot'), null);
  assert.match(change(FC, 'pilot', FC)!, /Only the Incident Commander/);
  assert.match(change(FC, FC, 'responder')!, /Only the Incident Commander/);
  assert.match(change(IC, IC, 'pilot')!, /outside the app/);
  assert.match(change(IC, 'pilot', IC)!, /role must be one of/); // can't make another IC
  assert.match(change(FC, 'pilot', 'responder', true)!, /your own role/);
  assert.match(change('pilot', 'responder', 'pilot')!, /Only commanders/);
  assert.match(change('responder', 'responder', 'pilot')!, /Only commanders/);
});

// ------------------------------------------------------------------- codes

test('team codes read well over a radio and are stored only as a hash', () => {
  const code = generateCode();
  assert.match(code, /^[2-9A-HJKMNP-Z]{4}-[2-9A-HJKMNP-Z]{4}$/);
  for (const ch of '01ILO') assert.ok(!ALPHABET.includes(ch), ch);
  assert.equal(normalizeCode(' abcd-efgh '), 'ABCDEFGH');
  assert.equal(hashCode('abcd efgh'), hashCode('ABCD-EFGH'));
  assert.equal(hashCode('ABCD-EFGH').length, 64);
});

test('code status: revoked, expired and used up', () => {
  const base = { expiresAtMs: 1000, uses: 0, maxUses: null, revoked: false };
  assert.equal(codeStatus(base, 999), 'active');
  assert.equal(codeStatus(base, 1000), 'expired');
  assert.equal(codeStatus({ ...base, revoked: true }, 0), 'revoked');
  assert.equal(codeStatus({ ...base, maxUses: 2, uses: 2 }, 0), 'used_up');
  assert.equal(codeStatus({ ...base, maxUses: 2, uses: 1 }, 0), 'active');
});

// --------------------------------------------------------------- validation

const square = [
  { latitude: 40.0, longitude: -105.0 },
  { latitude: 40.001, longitude: -105.0 },
  { latitude: 40.001, longitude: -104.999 },
  { latitude: 40.0, longitude: -104.999 },
];
const area = { boundaryId: '6F9619FF-8B86-D011-B42D-00C04FC964FF', name: 'Search area', points: square, colorHex: 0x15924a };

test('a mission needs drones, or an explicit "no drones": never an empty list by accident', () => {
  assert.throws(() => validateMission({ type: 'wildfire', area, droneIds: [] }), /Launch without drones/);
  assert.throws(() => validateMission({ type: 'wildfire', area }), /Launch without drones/);
  assert.throws(() => validateMission({ type: 'wildfire', area, droneIds: ['SIM-01'], noDrones: true }), /not both/);
  assert.deepEqual(validateMission({ type: 'wildfire', area, noDrones: true }).droneIds, []);
  assert.deepEqual(validateMission({ type: 'flood', area, droneIds: ['SIM-01', 'SIM-01'] }).droneIds, ['SIM-01']);
  assert.throws(() => validateMission({ type: 'flood', area: { ...area, points: square.slice(0, 2) }, noDrones: true }), /at least 3 corners/);
  assert.throws(() => validateMission({ type: 'flood', area, droneIds: ['bad/id'] }), BadRequest);
});

test('incident IDs sort by time and read short', () => {
  assert.equal(newIncidentId(Date.UTC(2026, 11, 1, 14, 32, 7), 'ab12cd'), 'INC-20261201-1432-ab12');
  assert.equal(elapsedSeconds(Date.UTC(2026, 0, 1, 0, 18, 42), Date.UTC(2026, 0, 1)), 18 * 60 + 42);
  assert.equal(elapsedSeconds(5, null), null);
});

const pinA = { id: '11111111-1111-1111-1111-111111111111', category: 'person_trapped', note: '', coordinate: square[0], createdAt: '2026-12-01T14:32:07Z', incidentId: 'INC-1', elapsedSeconds: 1122 };
const boundaryB = { id: '22222222-2222-2222-2222-222222222222', name: 'Hot zone', points: square, colorHex: 0xdc2626, createdAt: '2026-12-01T14:00:00Z' };

test('snapshot validation keeps the app format, including T+ on pins', () => {
  const snapshot = validateSnapshot({ pins: [pinA], boundaries: [boundaryB], deletions: [] });
  assert.deepEqual(snapshot.pins[0], pinA);
  assert.throws(() => validateSnapshot({ pins: [{ ...pinA, createdAt: '2026-12-01T14:32:07.5Z' }] }), /whole seconds/);
  assert.throws(() => validateSnapshot({ pins: [{ ...pinA, category: 'alien' }] }), /pin category/);
  assert.throws(() => validateSnapshot({ pins: [{ ...pinA, coordinate: { latitude: 91, longitude: 0 } }] }), /latitude/);
});

test('merge writes only what is new, and deletions win', () => {
  const empty = { pins: new Map(), boundaries: new Map(), deletions: new Map<string, string>() };
  const first = planMerge(empty, validateSnapshot({ pins: [pinA], boundaries: [boundaryB] }));
  assert.deepEqual(first.puts.map((p) => p.recordId), [`pin#${pinA.id}`, `boundary#${boundaryB.id}`]);

  const stored = { pins: new Map([[pinA.id, pinA]]), boundaries: new Map([[boundaryB.id, boundaryB]]), deletions: new Map<string, string>() };
  assert.equal(planMerge(stored, validateSnapshot({ pins: [pinA], boundaries: [boundaryB] })).puts.length, 0);

  const recolored = { ...boundaryB, colorHex: 0xeab308, editedAt: '2026-12-01T14:10:00Z' };
  assert.deepEqual(planMerge(stored, validateSnapshot({ boundaries: [recolored] })).puts.map((p) => p.record.colorHex), [0xeab308]);
  const older = { ...boundaryB, colorHex: 0xeab308, editedAt: '2026-12-01T13:00:00Z' };
  assert.equal(planMerge({ ...stored, boundaries: new Map([[boundaryB.id, recolored]]) }, validateSnapshot({ boundaries: [older] })).puts.length, 0);

  const deletion = { id: pinA.id, deletedAt: '2026-12-01T15:00:00Z' };
  const del = planMerge(stored, validateSnapshot({ pins: [pinA], deletions: [deletion] }));
  assert.deepEqual(del.puts.map((p) => p.recordId), [`del#${pinA.id}`]);
  assert.deepEqual(del.removes, [`pin#${pinA.id}`]);
});

test('log entries: known kinds only', () => {
  const entry = { id: '33333333-3333-3333-3333-333333333333', kind: 'pin_placed', title: 'Pin placed', detail: '', urgent: true, deviceID: 'dev', createdAt: '2026-12-01T14:32:07Z', elapsedSeconds: 30 };
  assert.equal(validateLogEntry(entry).elapsedSeconds, 30);
  assert.throws(() => validateLogEntry({ ...entry, kind: 'whatever' }), /kind must be one of/);
});

// ---------------------------------------------- handler, with AWS faked out

const tables = {
  Incidents: ['incidentId'],
  Missions: ['incidentId', 'missionId'],
  Annotations: ['incidentId', 'recordId'],
  Log: ['incidentId', 'sk'],
  Codes: ['codeHash'],
};
let db = new FakeDynamo(tables);
(DynamoDBClient.prototype as any).send = async (command: any) => db.send(command.constructor.name, command.input);

type User = { email: string; groups: Set<string> };
let users = new Map<string, User>();
(CognitoIdentityProviderClient.prototype as any).send = async (command: any) => {
  const input = command.input;
  const user = users.get(input.Username);
  switch (command.constructor.name) {
    case 'AdminListGroupsForUserCommand':
      if (!user) throw Object.assign(new Error('no user'), { name: 'UserNotFoundException' });
      return { Groups: [...user.groups].map((GroupName) => ({ GroupName })) };
    case 'AdminAddUserToGroupCommand':
      user!.groups.add(input.GroupName);
      return {};
    case 'AdminRemoveUserFromGroupCommand':
      user!.groups.delete(input.GroupName);
      return {};
    case 'ListUsersCommand':
      return {
        Users: [...users.entries()].map(([Username, u]) => ({ Username, UserStatus: 'CONFIRMED', Attributes: [{ Name: 'email', Value: u.email }] })),
      };
    case 'ListUsersInGroupCommand':
      return { Users: [...users.entries()].filter(([, u]) => u.groups.has(input.GroupName)).map(([Username]) => ({ Username })) };
    default:
      throw new Error(`fake cognito: ${command.constructor.name}`);
  }
};

Object.assign(process.env, {
  USER_POOL_ID: 'pool',
  INCIDENTS_TABLE: 'Incidents',
  MISSIONS_TABLE: 'Missions',
  ANNOTATIONS_TABLE: 'Annotations',
  LOG_TABLE: 'Log',
  TEAM_CODES_TABLE: 'Codes',
});
const { handler } = await import('../lambda/incidents/handler.mjs');
const { clearGroupCache } = await import('../lambda/shared/cognito.mjs');

const call = async (username: string, routeKey: string, body?: unknown, pathParameters?: Record<string, string>) => {
  const response = await handler({
    routeKey,
    pathParameters,
    body: body === undefined ? undefined : JSON.stringify(body),
    requestContext: { authorizer: { jwt: { claims: { sub: `sub-${username}`, 'cognito:username': username, email: users.get(username)?.email ?? `${username}@example.com` } } } },
  });
  return { status: response.statusCode, body: JSON.parse(response.body) };
};

const here = { latitude: 40.0005, longitude: -104.9995 };
const log = () => db.all('Log').map((i) => JSON.parse(String(i.data.S)));

beforeEach(() => {
  db = new FakeDynamo(tables);
  clearGroupCache();
  users = new Map([
    ['ic', { email: 'ic@example.com', groups: new Set([IC]) }],
    ['fc', { email: 'fc@example.com', groups: new Set([FC]) }],
    ['pilot', { email: 'pilot@example.com', groups: new Set(['pilot']) }],
    ['resp', { email: 'resp@example.com', groups: new Set(['responder']) }],
    ['stranger', { email: 'stranger@example.com', groups: new Set() }],
  ]);
});

test('only the Incident Commander declares; one incident at a time; the server sets the clock', async () => {
  for (const who of ['fc', 'pilot', 'resp', 'stranger']) {
    assert.equal((await call(who, 'POST /incidents', { type: 'wildfire', origin: here })).status, 403, who);
  }
  const before = Date.now();
  const declared = await call('ic', 'POST /incidents', { type: 'wildfire', name: 'Ridge fire', origin: here });
  assert.equal(declared.status, 201);
  const incident = declared.body.incident;
  assert.match(incident.incidentId, /^INC-\d{8}-\d{4}-[0-9a-f]{4}$/);
  assert.equal(incident.status, 'active');
  assert.match(incident.startedAt, /Z$/);
  assert.ok(incident.startedAtMs >= before - 1000 && incident.startedAtMs <= Date.now());
  assert.deepEqual(incident.origin, here);

  // A second declaration, even at the same moment, is refused rather than duplicated.
  const again = await call('ic', 'POST /incidents', { type: 'flood', origin: here });
  assert.equal(again.status, 409);

  // Everyone on the team sees it, with the server's time to correct their clocks.
  const seen = await call('resp', 'GET /incidents/active');
  assert.equal(seen.body.incident.incidentId, incident.incidentId);
  assert.equal(typeof seen.body.serverTimeMs, 'number');
  // Someone who never joined the team sees nothing.
  assert.equal((await call('stranger', 'GET /incidents/active')).status, 403);

  assert.equal(log()[0].kind, 'incident_declared');
  assert.equal(log()[0].urgent, true);
  assert.equal(log()[0].elapsedSeconds, 0);
});

test('closing: Incident Commander only, ends its missions, frees the slot', async () => {
  const { body } = await call('ic', 'POST /incidents', { type: 'wildfire', origin: here });
  const id = body.incident.incidentId;
  await call('fc', 'POST /missions', { type: 'wildfire', area, noDrones: true });
  assert.equal((await call('fc', 'POST /incidents/{incidentId}/close', undefined, { incidentId: id })).status, 403);
  const closed = await call('ic', 'POST /incidents/{incidentId}/close', undefined, { incidentId: id });
  assert.equal(closed.status, 200);
  assert.equal(closed.body.incident.status, 'closed');
  const missions = await call('resp', 'GET /incidents/{incidentId}/missions', undefined, { incidentId: id });
  assert.equal(missions.body.missions[0].status, 'ended');
  assert.equal((await call('resp', 'GET /incidents/active')).body.incident, null);
  assert.equal((await call('ic', 'POST /incidents', { type: 'flood', origin: here })).status, 201);
});

test('missions: commanders launch; a Field Commander needs an incident; the IC launching declares one', async () => {
  assert.equal((await call('pilot', 'POST /missions', { type: 'wildfire', area, noDrones: true })).status, 403);
  const fcFirst = await call('fc', 'POST /missions', { type: 'wildfire', area, noDrones: true });
  assert.equal(fcFirst.status, 409);
  assert.match(fcFirst.body.error, /Only the Incident Commander can declare/);

  const launched = await call('ic', 'POST /missions', { type: 'wildfire', area, droneIds: ['SIM-01'] });
  assert.equal(launched.status, 201);
  assert.equal(launched.body.incident.status, 'active'); // declared by the launch
  assert.deepEqual(launched.body.mission.droneIds, ['SIM-01']);
  assert.equal(launched.body.mission.noDrones, false);

  const byFc = await call('fc', 'POST /missions', { type: 'wildfire', area: { ...area, boundaryId: '7F9619FF-8B86-D011-B42D-00C04FC964FF' }, noDrones: true });
  assert.equal(byFc.status, 201);
  assert.equal(byFc.body.mission.noDrones, true);

  // The search area is on everyone's shared map.
  const map = await call('resp', 'GET /incidents/{incidentId}/annotations', undefined, { incidentId: launched.body.incident.incidentId });
  assert.deepEqual(map.body.boundaries.map((b: any) => b.id).sort(), [area.boundaryId, '7F9619FF-8B86-D011-B42D-00C04FC964FF']);
  assert.ok(log().some((e) => e.kind === 'mission_launched' && /no drones/.test(e.detail)));
});

test('the shared map merges every phone, keeps T+ on pins, and deletions stick', async () => {
  const { body } = await call('ic', 'POST /incidents', { type: 'wildfire', origin: here });
  const incidentId = body.incident.incidentId;
  const path = { incidentId };
  assert.equal((await call('stranger', 'PUT /incidents/{incidentId}/annotations', { pins: [pinA] }, path)).status, 403);
  assert.equal((await call('resp', 'PUT /incidents/{incidentId}/annotations', { pins: [pinA] }, path)).status, 200);
  assert.equal((await call('pilot', 'PUT /incidents/{incidentId}/annotations', { boundaries: [boundaryB] }, path)).status, 200);
  let map = (await call('fc', 'GET /incidents/{incidentId}/annotations', undefined, path)).body;
  assert.equal(map.pins.length, 1);
  assert.equal(map.pins[0].elapsedSeconds, 1122);
  assert.equal(map.boundaries.length, 1);

  // A phone that was offline still has the pin; the deletion from another phone wins.
  await call('pilot', 'PUT /incidents/{incidentId}/annotations', { deletions: [{ id: pinA.id, deletedAt: '2026-12-01T15:00:00Z' }] }, path);
  await call('resp', 'PUT /incidents/{incidentId}/annotations', { pins: [pinA] }, path);
  map = (await call('fc', 'GET /incidents/{incidentId}/annotations', undefined, path)).body;
  assert.equal(map.pins.length, 0);
  assert.equal(map.deletions[0].id, pinA.id);
});

test('log entries from phones are stored once, under the sender\'s own name', async () => {
  const { body } = await call('ic', 'POST /incidents', { type: 'wildfire', origin: here });
  const path = { incidentId: body.incident.incidentId };
  const entry = { id: '44444444-4444-4444-4444-444444444444', kind: 'pin_placed', title: 'Pin placed · Gas leak', detail: '', urgent: true, deviceID: 'phone', createdAt: '2026-12-01T14:32:07Z', author: 'someone-else@example.com' };
  assert.equal((await call('resp', 'POST /incidents/{incidentId}/log', entry, path)).status, 201);
  assert.equal((await call('resp', 'POST /incidents/{incidentId}/log', entry, path)).status, 201); // retried push
  const entries = (await call('pilot', 'GET /incidents/{incidentId}/log', undefined, path)).body.entries;
  const mine = entries.filter((e: any) => e.id === entry.id);
  assert.equal(mine.length, 1);
  assert.equal(mine[0].author, 'resp@example.com');
});

test('roles: commanders promote and demote pilots; only the IC appoints Field Commanders', async () => {
  assert.equal((await call('fc', 'PUT /team/{username}/role', { role: 'pilot' }, { username: 'resp' })).status, 200);
  assert.ok(users.get('resp')!.groups.has('pilot'));
  assert.ok(!users.get('resp')!.groups.has('responder'));
  assert.equal((await call('fc', 'PUT /team/{username}/role', { role: 'responder' }, { username: 'pilot' })).status, 200);
  assert.ok(!users.get('pilot')!.groups.has('pilot'));

  assert.equal((await call('fc', 'PUT /team/{username}/role', { role: FC }, { username: 'resp' })).status, 403);
  assert.equal((await call('ic', 'PUT /team/{username}/role', { role: FC }, { username: 'resp' })).status, 200);
  assert.equal((await call('fc', 'PUT /team/{username}/role', { role: 'pilot' }, { username: 'ic' })).status, 403);
  assert.equal((await call('ic', 'PUT /team/{username}/role', { role: IC }, { username: 'fc' })).status, 400);
  assert.equal((await call('pilot', 'PUT /team/{username}/role', { role: 'pilot' }, { username: 'stranger' })).status, 403);
  assert.equal((await call('ic', 'PUT /team/{username}/role', { role: 'pilot' }, { username: 'nobody' })).status, 404);

  const team = await call('ic', 'GET /team');
  assert.equal(team.body.members.find((m: any) => m.username === 'stranger').role, null);
  assert.equal(team.body.members.find((m: any) => m.username === 'ic').role, IC);
  assert.equal((await call('pilot', 'GET /team')).status, 403);
});

test('a role taken away stops working within the 30 s cache, not at token expiry', async () => {
  await call('ic', 'POST /incidents', { type: 'wildfire', origin: here });
  assert.equal((await call('fc', 'POST /missions', { type: 'wildfire', area, noDrones: true })).status, 201);
  users.get('fc')!.groups.clear(); // removed outside this Lambda instance (e.g. the CLI)
  clearGroupCache(); // ...and 30 s have passed
  assert.equal((await call('fc', 'POST /missions', { type: 'wildfire', area, noDrones: true })).status, 403);
});

test('team codes: created by commanders, shown once, single-use limits, revocable', async () => {
  assert.equal((await call('pilot', 'POST /team/codes', { role: 'pilot' })).status, 403);
  assert.equal((await call('fc', 'POST /team/codes', { role: FC })).status, 400); // codes never grant commander
  const created = await call('fc', 'POST /team/codes', { role: 'pilot', hours: 12, maxUses: 1 });
  assert.equal(created.status, 201);
  const { code, id } = created.body;
  assert.match(code, /^[A-Z0-9]{4}-[A-Z0-9]{4}$/);
  // Only the hash is stored.
  assert.ok(!JSON.stringify(db.all('Codes')).includes(code));

  const listed = await call('ic', 'GET /team/codes');
  assert.equal(listed.body.codes[0].id, id);
  assert.equal(listed.body.codes[0].code, undefined);

  // An account without a role joins with the code (lowercase, no dash is fine)...
  const joined = await call('stranger', 'POST /me/join', { code: code.toLowerCase().replace('-', '') });
  assert.equal(joined.status, 200);
  assert.equal(joined.body.role, 'pilot');
  // ...and the code is now used up.
  users.set('late', { email: 'late@example.com', groups: new Set() });
  const late = await call('late', 'POST /me/join', { code });
  assert.equal(late.status, 403);
  assert.match(late.body.error, /maximum number of times/);

  const second = await call('ic', 'POST /team/codes', { role: 'responder', hours: 24 });
  assert.equal((await call('ic', 'DELETE /team/codes/{codeId}', undefined, { codeId: second.body.id })).body.status, 'revoked');
  const revoked = await call('late', 'POST /me/join', { code: second.body.code });
  assert.equal(revoked.status, 403);
  assert.match(revoked.body.error, /revoked/);
});

test('GET /me reports the live role and permissions', async () => {
  const me = await call('fc', 'GET /me');
  assert.equal(me.body.role, FC);
  assert.equal(me.body.roleTitle, 'Field Commander');
  assert.equal(me.body.isPilot, false);
  assert.ok(me.body.permissions.includes('takeover'));
  assert.ok(!me.body.permissions.includes('declareIncident'));
  assert.equal((await call('stranger', 'GET /me')).body.role, null);
});
