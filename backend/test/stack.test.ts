import assert from 'node:assert/strict';
import { test } from 'node:test';
import { App } from 'aws-cdk-lib';
import { Match, Template } from 'aws-cdk-lib/assertions';
import { MercyDronesStack } from '../lib/mercydrones-stack.ts';
import { DRONE_ID_PATTERN, dronePolicy, THING } from '../lib/iot-policies.ts';

const parts = { partition: 'aws', region: 'us-west-2', account: '123456789012' };
const prefix = 'arn:aws:iot:us-west-2:123456789012:';

function synth(budgetEmail?: string) {
  const app = new App();
  const stack = new MercyDronesStack(app, 'MercyDrones', {
    env: { account: '123456789012', region: 'us-west-2' },
    budgetEmail,
    monthlyBudgetUsd: 25,
  });
  return Template.fromStack(stack);
}

const resourcesFor = (action: string) =>
  dronePolicy(parts).Statement.filter((s) => s.Action.includes(action)).flatMap((s) => s.Resource);

test('drone can only connect as itself, and only with its own attached certificate', () => {
  const connect = dronePolicy(parts).Statement.find((s) => s.Action.includes('iot:Connect'))!;
  assert.deepEqual(connect.Resource, [`${prefix}client/${THING}`]);
  assert.deepEqual(connect.Condition, { Bool: { 'iot:Connection.Thing.IsAttached': 'true' } });
});

test('drone publish, subscribe and receive use the right ARN kinds and its own topics', () => {
  for (const r of resourcesFor('iot:Publish')) {
    assert.ok(r.startsWith(`${prefix}topic/`), r);
    assert.ok(r.includes(THING), r);
  }
  for (const r of resourcesFor('iot:Receive')) assert.ok(r.startsWith(`${prefix}topic/`) && r.includes(THING), r);
  for (const r of resourcesFor('iot:Subscribe')) assert.ok(r.startsWith(`${prefix}topicfilter/`) && r.includes(THING), r);
});

test('retained status (and its Last Will) is allowed', () => {
  const status = `${prefix}topic/mercy/*/drones/${THING}/status`;
  assert.ok(resourcesFor('iot:Publish').includes(status));
  assert.deepEqual(resourcesFor('iot:RetainPublish'), [status]);
});

test('drones cannot send commands to anyone, including themselves', () => {
  for (const r of resourcesFor('iot:Publish')) assert.ok(!r.endsWith('/cmd'), r);
});

test('only the pilot role can publish commands', () => {
  const template = synth();
  const roles = template.findResources('AWS::IAM::Role');
  const publishesCommands = (logicalId: string) =>
    JSON.stringify(roles[logicalId].Properties.Policies).includes('/cmd"');
  const id = (name: string) => Object.keys(roles).find((k) => k.startsWith(name))!;
  assert.equal(publishesCommands(id('PilotRole')), true);
  assert.equal(publishesCommands(id('ResponderRole')), false);
});

test('identity pool is sign-in only and maps roles from the token', () => {
  const template = synth();
  template.hasResourceProperties('AWS::Cognito::IdentityPool', { AllowUnauthenticatedIdentities: false });
  template.hasResourceProperties('AWS::Cognito::IdentityPoolRoleAttachment', {
    RoleMappings: { userPool: { Type: 'Token', AmbiguousRoleResolution: 'AuthenticatedRole' } },
  });
  template.hasResourceProperties('AWS::Cognito::UserPoolGroup', { GroupName: 'pilot', Precedence: 0 });
  template.hasResourceProperties('AWS::Cognito::UserPool', {
    AdminCreateUserConfig: { AllowAdminCreateUserOnly: true },
  });
  template.hasResourceProperties('AWS::Cognito::UserPoolClient', {
    GenerateSecret: false,
    ExplicitAuthFlows: Match.arrayWith(['ALLOW_USER_SRP_AUTH']),
  });
});

test('roles trust only signed-in identities from this identity pool', () => {
  const roles = synth().findResources('AWS::IAM::Role');
  for (const role of Object.values(roles)) {
    const [statement] = role.Properties.AssumeRolePolicyDocument.Statement;
    assert.equal(statement.Action, 'sts:AssumeRoleWithWebIdentity');
    assert.deepEqual(statement.Condition['ForAnyValue:StringLike'], {
      'cognito-identity.amazonaws.com:amr': 'authenticated',
    });
    assert.deepEqual(statement.Condition.StringEquals, {
      'cognito-identity.amazonaws.com:aud': { Ref: 'IdentityPool' },
    });
  }
});

test('four on-demand tables with point-in-time recovery', () => {
  const template = synth();
  template.resourceCountIs('AWS::DynamoDB::GlobalTable', 4);
  template.allResourcesProperties('AWS::DynamoDB::GlobalTable', {
    BillingMode: 'PAY_PER_REQUEST',
    Replicas: [Match.objectLike({ PointInTimeRecoverySpecification: { PointInTimeRecoveryEnabled: true } })],
  });
});

test('budget exists only when an email is given', () => {
  synth().resourceCountIs('AWS::Budgets::Budget', 0);
  const template = synth('team@example.com');
  template.hasResourceProperties('AWS::Budgets::Budget', {
    Budget: { BudgetLimit: { Amount: 25, Unit: 'USD' }, TimeUnit: 'MONTHLY' },
  });
});

test('drone IDs reject MQTT wildcards and separators', () => {
  for (const ok of ['MD-01', 'SIM-01', 'drone_7']) assert.ok(DRONE_ID_PATTERN.test(ok), ok);
  for (const bad of ['', 'MD/01', 'MD+01', 'MD#1', 'a b', 'x'.repeat(65)]) assert.ok(!DRONE_ID_PATTERN.test(bad), bad);
});
