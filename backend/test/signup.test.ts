import assert from 'node:assert/strict';
import { beforeEach, test } from 'node:test';
import { CognitoIdentityProviderClient } from '@aws-sdk/client-cognito-identity-provider';
import { SSMClient } from '@aws-sdk/client-ssm';

const storedCode: string | null = 'ORANGE-42';
let added: Array<{ UserPoolId: string; Username: string; GroupName: string }> = [];

(SSMClient.prototype as any).send = async () => {
  if (storedCode === null) throw Object.assign(new Error('missing'), { name: 'ParameterNotFound' });
  return { Parameter: { Value: storedCode } };
};
(CognitoIdentityProviderClient.prototype as any).send = async (command: any) => {
  added.push(command.input);
  return {};
};

const { handler, sameCode, WRONG_CODE } = await import('../lambda/signup/handler.mjs');

const event = (triggerSource: string, teamCode?: string) => ({
  triggerSource,
  userPoolId: 'us-east-2_pool',
  userName: 'user-1',
  request: { clientMetadata: teamCode === undefined ? undefined : { teamCode } },
});

beforeEach(() => {
  added = [];
});

test('right code at sign-up passes; confirming then makes the account a pilot', async () => {
  await handler(event('PreSignUp_SignUp', 'ORANGE-42'));
  await handler(event('PostConfirmation_ConfirmSignUp', ' orange-42 ')); // case and spaces don't matter
  assert.deepEqual(added, [{ UserPoolId: 'us-east-2_pool', Username: 'user-1', GroupName: 'pilot' }]);
});

test('a wrong code is refused at sign-up, before any email is sent', async () => {
  await assert.rejects(handler(event('PreSignUp_SignUp', 'GUESS')), { message: WRONG_CODE });
});

test('no code: the account is created but stays watch-only', async () => {
  await handler(event('PreSignUp_SignUp'));
  await handler(event('PostConfirmation_ConfirmSignUp'));
  await handler(event('PostConfirmation_ConfirmSignUp', ''));
  assert.deepEqual(added, []);
});

test('a wrong code at confirmation (sign-up check bypassed) never grants pilot', async () => {
  await handler(event('PostConfirmation_ConfirmSignUp', 'GUESS'));
  assert.deepEqual(added, []);
});

test('other triggers pass through untouched', async () => {
  const e = event('PostConfirmation_ConfirmForgotPassword', 'ORANGE-42');
  assert.equal(await handler(e), e);
  assert.deepEqual(added, []);
});

test('code comparison', () => {
  assert.equal(sameCode('orange-42', 'ORANGE-42'), true);
  assert.equal(sameCode('ORANGE-4', 'ORANGE-42'), false);
});

