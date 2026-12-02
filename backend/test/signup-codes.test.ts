import assert from 'node:assert/strict';
import { beforeEach, test } from 'node:test';
import { CognitoIdentityProviderClient } from '@aws-sdk/client-cognito-identity-provider';
import { DynamoDBClient } from '@aws-sdk/client-dynamodb';
import { SSMClient } from '@aws-sdk/client-ssm';
import { FakeDynamo } from './fake-dynamo.ts';
import { hashCode } from '../lambda/shared/codes.mjs';

// Team codes created by commanders in the app (TeamCodes table), at sign-up.

let db = new FakeDynamo({ Codes: ['codeHash'] });
let added: string[] = [];
(DynamoDBClient.prototype as any).send = async (command: any) => db.send(command.constructor.name, command.input);
(SSMClient.prototype as any).send = async () => ({ Parameter: { Value: 'ORANGE-42' } });
(CognitoIdentityProviderClient.prototype as any).send = async (command: any) => {
  added.push(command.input.GroupName);
  return {};
};
process.env.TEAM_CODES_TABLE = 'Codes';
const { handler } = await import('../lambda/signup/handler.mjs');

const event = (triggerSource: string, teamCode: string) => ({
  triggerSource,
  userPoolId: 'pool',
  userName: 'user-1',
  request: { clientMetadata: { teamCode } },
});

async function addCode(code: string, role: string, extra: Record<string, any> = {}) {
  await db.send('PutItemCommand', {
    TableName: 'Codes',
    Item: {
      codeHash: { S: hashCode(code) },
      role: { S: role },
      expiresAtMs: { N: String(Date.now() + 3_600_000) },
      uses: { N: '0' },
      revoked: { BOOL: false },
      ...extra,
    },
  });
}

beforeEach(() => {
  db = new FakeDynamo({ Codes: ['codeHash'] });
  added = [];
});

test('a responder code makes a responder; a pilot code makes a pilot', async () => {
  await addCode('RESP-2345', 'responder');
  await addCode('PILO-6789', 'pilot');
  await handler(event('PreSignUp_SignUp', 'resp2345'));
  await handler(event('PostConfirmation_ConfirmSignUp', 'resp-2345'));
  await handler(event('PostConfirmation_ConfirmSignUp', 'PILO-6789'));
  assert.deepEqual(added, ['responder', 'pilot']);
  assert.equal(db.get('Codes', { codeHash: { S: hashCode('RESP-2345') } })!.uses.N, '1');
});

test('expired, revoked and used-up codes are refused at sign-up with a reason', async () => {
  await addCode('OLD0-CODE', 'pilot', { expiresAtMs: { N: String(Date.now() - 1) } });
  await addCode('GONE-CODE', 'pilot', { revoked: { BOOL: true } });
  await addCode('ONCE-CODE', 'pilot', { maxUses: { N: '1' }, uses: { N: '1' } });
  await assert.rejects(handler(event('PreSignUp_SignUp', 'OLD0-CODE')), /expired/);
  await assert.rejects(handler(event('PreSignUp_SignUp', 'GONE-CODE')), /revoked/);
  await assert.rejects(handler(event('PreSignUp_SignUp', 'ONCE-CODE')), /maximum number of times/);
  await handler(event('PostConfirmation_ConfirmSignUp', 'ONCE-CODE'));
  assert.deepEqual(added, []);
});

test('the legacy SSM code still makes a pilot', async () => {
  await handler(event('PreSignUp_SignUp', 'orange-42'));
  await handler(event('PostConfirmation_ConfirmSignUp', 'ORANGE-42'));
  assert.deepEqual(added, ['pilot']);
});
