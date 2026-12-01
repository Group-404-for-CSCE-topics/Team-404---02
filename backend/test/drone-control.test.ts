import assert from 'node:assert/strict';
import { beforeEach, test } from 'node:test';
import { App } from 'aws-cdk-lib';
import { Match, Template } from 'aws-cdk-lib/assertions';
import { CognitoIdentityProviderClient } from '@aws-sdk/client-cognito-identity-provider';
import { DynamoDBClient } from '@aws-sdk/client-dynamodb';
import { FakeDynamo } from './fake-dynamo.ts';
import { IoTClient } from '@aws-sdk/client-iot';
import { IoTDataPlaneClient } from '@aws-sdk/client-iot-data-plane';
import { MercyDronesStack } from '../lib/mercydrones-stack.ts';
import {
  BadRequest,
  buildCommand,
  COMMAND_TYPES,
  describe as summarize,
  groupsFrom,
  LIMITS,
} from '../lambda/drone-control/commands.mjs';

const NOW = Date.UTC(2026, 10, 30, 18, 12, 3, 456);
const build = (body: unknown, droneId = 'SIM-01') =>
  buildCommand({ droneId, body, issuedBy: 'user-sub', nowMs: NOW, random: 'abcd1234' });

// ----------------------------------------------------------- command rules

test('move: stick values, defaults, and a short expiry', () => {
  const command = build({ type: 'move', forward: 0.5, yaw: -0.25 });
  assert.deepEqual(command, {
    v: 1,
    commandId: '2026-11-30T18:12:03.456Z-abcd1234',
    type: 'move',
    forward: 0.5,
    right: 0,
    up: 0,
    yaw: -0.25,
    speedMps: LIMITS.defaultSpeedMps,
    durationMs: LIMITS.defaultDurationMs,
    issuedAtMs: NOW,
    issuedBy: 'user-sub',
    expiresAt: '2026-11-30T18:12:06Z', // whole seconds: the app and drone reject fractions
  });
});

test('other commands get 30 s to arrive', () => {
  assert.equal(build({ type: 'hover' }).expiresAt, '2026-11-30T18:12:33Z');
  assert.equal(build({ type: 'takeoff' }).altM, LIMITS.defaultTakeoffAltM);
});

test('command IDs sort by time as plain strings', () => {
  const a = buildCommand({ droneId: 'X', body: { type: 'hover' }, issuedBy: 's', nowMs: NOW, random: 'ffffffff' });
  const b = buildCommand({ droneId: 'X', body: { type: 'hover' }, issuedBy: 's', nowMs: NOW + 1, random: '00000000' });
  assert.ok(String(a.commandId) < String(b.commandId));
});

test('bad requests are refused before anything is published', () => {
  const bad: Array<[unknown, RegExp]> = [
    [null, /JSON object/],
    [[1], /JSON object/],
    [{ type: 'self_destruct' }, /type must be one of/],
    [{ type: 'move', forward: 2 }, /forward must be -1 to 1/],
    [{ type: 'move', up: '1' }, /up must be a number/],
    [{ type: 'move', speedMps: 50 }, /speedMps must be 1 to 10/],
    [{ type: 'move', durationMs: 60_000 }, /durationMs must be 200 to 2000/],
    [{ type: 'takeoff', altM: 500 }, /altM must be 5 to 120/],
    [{ type: 'goto', lat: 34 }, /lon is required/],
    [{ type: 'goto', lat: Number.NaN, lon: 0 }, /lat must be a number/],
  ];
  for (const [body, message] of bad) assert.throws(() => build(body), (e: Error) => e instanceof BadRequest && message.test(e.message), JSON.stringify(body));
  assert.throws(() => build({ type: 'hover' }, 'SIM/01'), BadRequest);
  assert.throws(() => build({ type: 'hover' }, '#'), BadRequest);
});

test('groups claim parses both formats API Gateway may hand over', () => {
  assert.deepEqual(groupsFrom(['pilot', 'responder']), ['pilot', 'responder']);
  assert.deepEqual(groupsFrom('[pilot responder]'), ['pilot', 'responder']);
  assert.deepEqual(groupsFrom('[pilot]'), ['pilot']);
  assert.deepEqual(groupsFrom(undefined), []);
});

test('summaries read like a pilot would say them', () => {
  assert.equal(summarize(build({ type: 'move', forward: 1, right: -0.5, speedMps: 3 })), 'move: forward 1, left 0.5 @ 3 m/s');
  assert.equal(summarize(build({ type: 'move' })), 'move: hold position');
  assert.equal(summarize(build({ type: 'return_home' })), 'return home');
  assert.equal(summarize(build({ type: 'takeoff', altM: 15 })), 'takeoff to 15 m');
});

// --------------------------------------------- handler, with AWS stubbed out

type Sent = { client: string; command: string; input: any };
let sent: Sent[] = [];
let shadows: Record<string, unknown> = {};

function stub(Client: any, name: string, answer: (command: string, input: any) => unknown) {
  Client.prototype.send = async function (command: any) {
    const commandName = command.constructor.name;
    sent.push({ client: name, command: commandName, input: command.input });
    return answer(commandName, command.input);
  };
}

const json = (value: unknown) => new TextEncoder().encode(JSON.stringify(value));

stub(IoTClient, 'iot', (command) =>
  command === 'DescribeEndpointCommand'
    ? { endpointAddress: 'example-ats.iot.us-west-2.amazonaws.com' }
    : { things: [{ thingName: 'SIM-02' }, { thingName: 'SIM-01' }] },
);
stub(IoTDataPlaneClient, 'data', (command, input) => {
  if (command === 'GetThingShadowCommand') {
    if (!shadows[input.thingName]) throw Object.assign(new Error('no shadow'), { name: 'ResourceNotFoundException' });
    return { payload: json({ state: { reported: shadows[input.thingName] } }) };
  }
  if (command === 'GetRetainedMessageCommand') return { payload: json({ online: true, status: 'hovering' }) };
  return {};
});
let db = new FakeDynamo({ CommandLog: ['droneId', 'commandId'], DroneLocks: ['droneId'], Incidents: ['incidentId'], Log: ['incidentId', 'sk'] });
const defaultDynamo = (command: string, input: any) => db.send(command, input);
stub(DynamoDBClient, 'dynamo', defaultDynamo);

/** Live Cognito groups by username (the Lambda asks Cognito, not the token). */
let groupsByUser: Record<string, string[]> = {};
stub(CognitoIdentityProviderClient, 'cognito', (command, input) => {
  if (command !== 'AdminListGroupsForUserCommand') throw new Error(command);
  return { Groups: (groupsByUser[input.Username] ?? []).map((GroupName) => ({ GroupName })) };
});

Object.assign(process.env, {
  COMMAND_LOG_TABLE: 'CommandLog',
  USER_POOL_ID: 'pool',
  LOCKS_TABLE: 'DroneLocks',
  INCIDENTS_TABLE: 'Incidents',
  LOG_TABLE: 'Log',
});
const lambda = await import('../lambda/drone-control/handler.mjs');
const { clearGroupCache } = await import('../lambda/shared/cognito.mjs');
/** HTTP routes always answer; only IoT rule invocations return nothing. */
const handler = async (event: any) => (await lambda.handler(event))!;

const claimsFor = (username: string) => ({ sub: `sub-${username}`, 'cognito:username': username, email: `${username}@example.com` });
const pilot = { ...claimsFor('pilot-1'), sub: 'sub-1', email: 'pilot@example.com' };
const request = (routeKey: string, droneId: string | undefined, body: unknown, claims: object = pilot) => ({
  routeKey,
  pathParameters: droneId ? { droneId } : undefined,
  body: body === undefined ? undefined : JSON.stringify(body),
  requestContext: { authorizer: { jwt: { claims } } },
});

beforeEach(() => {
  sent = [];
  shadows = {};
  db = new FakeDynamo({ CommandLog: ['droneId', 'commandId'], DroneLocks: ['droneId'], Incidents: ['incidentId'], Log: ['incidentId', 'sk'] });
  clearGroupCache();
  lambda.clearIncidentCache();
  groupsByUser = { 'pilot-1': ['pilot'], pilot2: ['pilot'], resp: ['responder'], fc: ['field_commander'], ic: ['incident_commander'] };
});

test('a pilot command is published to the drone topic, saved and logged', async () => {
  const out: string[] = [];
  const write = process.stdout.write;
  process.stdout.write = ((line: string) => (out.push(line), true)) as typeof process.stdout.write;
  let response;
  try {
    response = await handler(request('POST /drones/{droneId}/commands', 'SIM-01', { type: 'move', forward: 1 }));
  } finally {
    process.stdout.write = write;
  }

  assert.equal(response.statusCode, 202);
  const body = JSON.parse(response.body);
  assert.equal(body.topic, 'mercy/default/drones/SIM-01/cmd');

  const publish = sent.find((s) => s.command === 'PublishCommand')!;
  assert.equal(publish.input.topic, 'mercy/default/drones/SIM-01/cmd');
  assert.equal(publish.input.qos, 1);
  const payload = JSON.parse(new TextDecoder().decode(publish.input.payload));
  assert.equal(payload.type, 'move');
  assert.equal(payload.issuedBy, 'sub-1');

  const put = sent.find((s) => s.command === 'PutItemCommand')!;
  assert.equal(put.input.Item.droneId.S, 'SIM-01');
  assert.equal(put.input.Item.commandId.S, payload.commandId);
  assert.equal(put.input.Item.issuedByEmail.S, 'pilot@example.com');

  const log = JSON.parse(out.join(''));
  assert.equal(log.event, 'drone_command');
  assert.equal(log.CommandType, 'move');
  assert.deepEqual(log._aws.CloudWatchMetrics[0].Metrics, [{ Name: 'CommandsSent', Unit: 'Count' }]);
});

test('responders can look but not fly, whatever their token claims', async () => {
  const response = await handler(
    request('POST /drones/{droneId}/commands', 'SIM-01', { type: 'hover' }, { ...claimsFor('resp'), 'cognito:groups': '[pilot]' }),
  );
  assert.equal(response.statusCode, 403);
  assert.equal(sent.filter((s) => s.command === 'PublishCommand').length, 0);
});

test('a pilot demoted in Cognito is refused once the 30 s role cache lapses', async () => {
  const fly = () => handler(request('POST /drones/{droneId}/commands', 'SIM-01', { type: 'hover' }));
  assert.equal((await fly()).statusCode, 202);
  groupsByUser['pilot-1'] = ['responder'];
  clearGroupCache();
  assert.equal((await fly()).statusCode, 403);
});

test('commanders are not pilots: they fly only after an Emergency takeover', async () => {
  const command = (who: string) =>
    handler(request('POST /drones/{droneId}/commands', 'SIM-01', { type: 'hover' }, claimsFor(who)));
  const before = await command('fc');
  assert.equal(before.statusCode, 403);
  assert.match(JSON.parse(before.body).error, /Emergency takeover/);

  assert.equal((await handler(request('POST /drones/{droneId}/takeover', 'SIM-01', undefined, claimsFor('pilot2')))).statusCode, 403);
  const takeover = await handler(request('POST /drones/{droneId}/takeover', 'SIM-01', undefined, claimsFor('fc')));
  assert.equal(takeover.statusCode, 200);
  // The drone is told to hover straight away, issued by the commander.
  const stop = sent.filter((s) => s.command === 'PublishCommand').map((s) => JSON.parse(new TextDecoder().decode(s.input.payload)));
  assert.deepEqual(stop.map((c) => [c.type, c.issuedBy]), [['hover', 'sub-fc']]);

  assert.equal((await command('fc')).statusCode, 202);
  const pilotBlocked = await handler(request('POST /drones/{droneId}/commands', 'SIM-01', { type: 'move', forward: 1 }));
  assert.equal(pilotBlocked.statusCode, 409);
  assert.match(JSON.parse(pilotBlocked.body).error, /fc@example.com \(Field Commander\) has taken over SIM-01/);
  // Another commander can't silently grab it back and forth.
  assert.equal((await handler(request('POST /drones/{droneId}/takeover', 'SIM-01', undefined, claimsFor('ic')))).statusCode, 409);
  // Other drones are unaffected.
  assert.equal((await handler(request('POST /drones/{droneId}/commands', 'SIM-02', { type: 'hover' }))).statusCode, 202);

  const list = JSON.parse((await handler(request('GET /drones', undefined, undefined))).body).drones;
  assert.equal(list.find((d: any) => d.droneId === 'SIM-01').takeover.byEmail, 'fc@example.com');
  assert.equal(list.find((d: any) => d.droneId === 'SIM-02').takeover, null);

  // The pilot can't release it; any commander can.
  assert.equal((await handler(request('DELETE /drones/{droneId}/takeover', 'SIM-01', undefined))).statusCode, 403);
  assert.equal((await handler(request('DELETE /drones/{droneId}/takeover', 'SIM-01', undefined, claimsFor('ic')))).statusCode, 200);
  assert.equal((await handler(request('POST /drones/{droneId}/commands', 'SIM-01', { type: 'hover' }))).statusCode, 202);
  assert.equal((await command('fc')).statusCode, 403);
});

test('a takeover during an incident is logged as urgent, with T+', async () => {
  const startedAtMs = Date.now() - 65_000;
  await db.send('PutItemCommand', { TableName: 'Incidents', Item: { incidentId: { S: 'ACTIVE' }, current: { S: 'INC-1' } } });
  await db.send('PutItemCommand', { TableName: 'Incidents', Item: { incidentId: { S: 'INC-1' }, startedAtMs: { N: String(startedAtMs) } } });
  await handler(request('POST /drones/{droneId}/takeover', 'SIM-01', undefined, claimsFor('ic')));
  const [entry] = db.all('Log').map((i) => JSON.parse(String(i.data.S)));
  assert.equal(entry.kind, 'drone_takeover');
  assert.equal(entry.urgent, true);
  assert.equal(entry.incidentId, 'INC-1');
  assert.ok(entry.elapsedSeconds >= 65);
  // Commands are tagged with the declared incident too.
  const row = db.all('CommandLog')[0];
  assert.equal(row.declaredIncidentId.S, 'INC-1');
  assert.equal(row.issuedByRole.S, 'incident_commander');
});

test('invalid commands get a 400 and are never published', async () => {
  const response = await handler(request('POST /drones/{droneId}/commands', 'SIM-01', { type: 'move', up: 9 }));
  assert.equal(response.statusCode, 400);
  assert.match(JSON.parse(response.body).error, /up must be -1 to 1/);
  assert.equal(sent.filter((s) => s.command === 'PublishCommand').length, 0);
});

test('GET /drones lists things sorted, with shadow and online status', async () => {
  shadows = { 'SIM-01': { battery: 80, altM: 12, lat: 34, lon: -118, status: 'hovering' } };
  const response = await handler(request('GET /drones', undefined, undefined));
  const { drones } = JSON.parse(response.body);
  assert.deepEqual(
    drones.map((d: any) => [d.droneId, d.online, d.battery]),
    [
      ['SIM-01', true, 80],
      ['SIM-02', true, null],
    ],
  );
});

test('only pilots and commanders see who sent a command', async () => {
  const row = { droneId: { S: 'SIM-01' }, commandId: { S: 'c-1' }, type: { S: 'hover' }, issuedByEmail: { S: 'pilot@example.com' } };
  await db.send('PutItemCommand', { TableName: 'CommandLog', Item: row });
  const asPilot = await handler(request('GET /drones/{droneId}/commands', 'SIM-01', undefined));
  assert.equal(JSON.parse(asPilot.body).commands[0].issuedByEmail, 'pilot@example.com');
  const asCommander = await handler(request('GET /drones/{droneId}/commands', 'SIM-01', undefined, claimsFor('fc')));
  assert.equal(JSON.parse(asCommander.body).commands[0].issuedByEmail, 'pilot@example.com');
  for (const who of ['resp', 'nobody']) {
    const asWatcher = await handler(request('GET /drones/{droneId}/commands', 'SIM-01', undefined, claimsFor(who)));
    assert.equal(asWatcher.statusCode, 200);
    assert.equal(JSON.parse(asWatcher.body).commands[0].issuedByEmail, null);
  }
});

test('acks from the IoT rule update the matching command row only', async () => {
  await db.send('PutItemCommand', { TableName: 'CommandLog', Item: { droneId: { S: 'SIM-01' }, commandId: { S: 'c-1' } } });
  await handler({ ackDroneId: 'SIM-01', commandId: 'c-1', result: 'rejected', reason: 'expired', createdAt: '2026-11-30T18:12:04Z' });
  await handler({ ackDroneId: 'SIM-01', commandId: 'not-ours', result: 'accepted' }); // no half rows
  assert.equal(db.all('CommandLog').length, 1);
  assert.equal(db.all('CommandLog')[0].ackResult.S, 'rejected');
  const update = sent.find((s) => s.command === 'UpdateItemCommand')!;
  assert.deepEqual(update.input.Key, { droneId: { S: 'SIM-01' }, commandId: { S: 'c-1' } });
  assert.equal(update.input.ConditionExpression, 'attribute_exists(commandId)');
  assert.equal(update.input.ExpressionAttributeValues[':r'].S, 'rejected');
});

// ------------------------------------------------------------- the stack

const template = Template.fromStack(
  new MercyDronesStack(new App(), 'MercyDrones', {
    env: { account: '123456789012', region: 'us-west-2' },
    monthlyBudgetUsd: 25,
  }),
);

test('every route needs a Cognito sign-in', () => {
  const routes = template.findResources('AWS::ApiGatewayV2::Route');
  const keys = Object.values(routes).map((r: any) => r.Properties.RouteKey);
  for (const key of [
    'GET /drones',
    'GET /drones/{droneId}/commands',
    'POST /drones/{droneId}/commands',
    'POST /drones/{droneId}/takeover',
    'DELETE /drones/{droneId}/takeover',
    'POST /incidents',
    'POST /missions',
    'PUT /team/{username}/role',
    'POST /team/codes',
  ]) {
    assert.ok(keys.includes(key), key);
  }
  assert.equal(keys.length, 5 + 18);
  for (const route of Object.values(routes)) assert.equal((route as any).Properties.AuthorizationType, 'JWT');
  template.hasResourceProperties('AWS::ApiGatewayV2::Stage', {
    StageName: '$default',
    DefaultRouteSettings: { ThrottlingRateLimit: 50, ThrottlingBurstLimit: 100 },
  });
});

test("the drone Lambda can't manage accounts, and the incidents Lambda can't reach drones", () => {
  const policies = Object.entries(template.findResources('AWS::IAM::Policy'));
  const actionsOf = (prefix: string) =>
    policies
      .filter(([id]) => id.startsWith(prefix))
      .flatMap(([, p]: any) => p.Properties.PolicyDocument.Statement.flatMap((s: any) => [s.Action].flat()));
  const drone = actionsOf('DroneControlHandler');
  const incidents = actionsOf('IncidentsApiHandler');
  assert.ok(drone.includes('cognito-idp:AdminListGroupsForUser'));
  assert.ok(!drone.some((a: string) => /AdminAddUserToGroup|AdminRemoveUserFromGroup/.test(a)));
  assert.ok(incidents.includes('cognito-idp:AdminAddUserToGroup'));
  assert.ok(!incidents.some((a: string) => a.startsWith('iot:')));
});

test('the controller Lambda may only publish on drone command topics', () => {
  const policies = template.findResources('AWS::IAM::Policy');
  const statements = Object.values(policies).flatMap((p: any) => p.Properties.PolicyDocument.Statement);
  const publish = statements.filter((s: any) => [s.Action].flat().includes('iot:Publish'));
  assert.equal(publish.length, 1);
  assert.match(JSON.stringify(publish[0].Resource), /topic\/mercy\/\*\/drones\/\*\/cmd"/);
});

test('acks are routed to the Lambda by an IoT rule', () => {
  template.hasResourceProperties('AWS::IoT::TopicRule', {
    TopicRulePayload: Match.objectLike({ Sql: "SELECT *, topic(4) AS ackDroneId FROM 'mercy/+/drones/+/cmd/ack'" }),
  });
  template.hasResourceProperties('AWS::Lambda::Permission', { Principal: 'iot.amazonaws.com' });
});

test('commands are kept 30 days, logs a month, and the app can sign in with a password', () => {
  template.hasResourceProperties('AWS::DynamoDB::GlobalTable', {
    KeySchema: [
      { AttributeName: 'droneId', KeyType: 'HASH' },
      { AttributeName: 'commandId', KeyType: 'RANGE' },
    ],
    TimeToLiveSpecification: { AttributeName: 'expiresAtEpoch', Enabled: true },
  });
  template.hasResourceProperties('AWS::Logs::LogGroup', { LogGroupName: '/mercydrones/drone-control', RetentionInDays: 30 });
  template.hasResourceProperties('AWS::CloudWatch::Dashboard', { DashboardName: 'MercyDrones-DroneControl' });
  template.hasResourceProperties('AWS::Cognito::UserPoolClient', {
    ExplicitAuthFlows: Match.arrayWith(['ALLOW_USER_PASSWORD_AUTH', 'ALLOW_USER_SRP_AUTH']),
  });
});

test('every command type has a summary', () => {
  for (const type of COMMAND_TYPES) {
    const body = type === 'goto' ? { type, lat: 34, lon: -118 } : { type };
    assert.ok(summarize(build(body)).length > 0, type);
  }
});
