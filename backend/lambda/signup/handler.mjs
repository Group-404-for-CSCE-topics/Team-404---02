// @ts-check
// Cognito triggers for self sign-up from the app's "Create account" screen.
//
//   Pre sign-up          a team code was typed but it can't be used → refuse, so
//                        the person finds out right away instead of after the email step
//   Post confirmation    email confirmed and the code is good → use it once and
//                        add the account to the role it grants
//
// Team codes are created by commanders in the app and stored (hashed) in the
// TeamCodes table; each grants pilot or responder. The older single code in
// SSM Parameter Store still works and grants pilot, so existing instructions
// keep working until it's deleted:
//   aws ssm delete-parameter --name /mercydrones/team-code
//
// No code at all is fine: the account can sign in, but it has no team role
// and can't see incident data until it joins with a code (POST /me/join) or a
// commander gives it a role. The app sends the code as ClientMetadata.teamCode
// on SignUp and ConfirmSignUp.

import { createHash, timingSafeEqual } from 'node:crypto';
import { AdminAddUserToGroupCommand, CognitoIdentityProviderClient } from '@aws-sdk/client-cognito-identity-provider';
import { GetParameterCommand, SSMClient } from '@aws-sdk/client-ssm';
import { STATUS_MESSAGES } from '../shared/codes.mjs';
import { checkCode, CodeRefused, useCode } from '../shared/team-codes.mjs';

const PARAMETER = process.env.TEAM_CODE_PARAMETER ?? '/mercydrones/team-code';
const PILOT_GROUP = process.env.PILOT_GROUP ?? 'pilot';
const CODES_TABLE = process.env.TEAM_CODES_TABLE ?? '';
const CACHE_MS = 60_000;

export const WRONG_CODE = STATUS_MESSAGES.unknown;

const ssm = new SSMClient({});
const cognito = new CognitoIdentityProviderClient({});
/** @type {{ value: string | null, at: number } | undefined} */
let cached;

/** The legacy team code, or null if none is set. */
async function legacyCode() {
  if (cached && Date.now() - cached.at < CACHE_MS) return cached.value;
  let value = null;
  try {
    const { Parameter } = await ssm.send(new GetParameterCommand({ Name: PARAMETER, WithDecryption: true }));
    value = Parameter?.Value?.trim() || null;
  } catch (error) {
    if (/** @type {any} */ (error)?.name !== 'ParameterNotFound') throw error;
  }
  cached = { value, at: Date.now() };
  return value;
}

/** Constant-time comparison, so response timing doesn't leak the code. */
export function sameCode(/** @type {string} */ typed, /** @type {string} */ expected) {
  const digest = (/** @type {string} */ s) => createHash('sha256').update(s.trim().toUpperCase()).digest();
  return timingSafeEqual(digest(typed), digest(expected));
}

async function isLegacyCode(/** @type {string} */ typed) {
  const expected = await legacyCode();
  return expected !== null && sameCode(typed, expected);
}

/**
 * @param {{ triggerSource: string, userPoolId: string, userName: string,
 *           request: { clientMetadata?: Record<string, string> } }} event
 */
export async function handler(event) {
  const typed = (event.request.clientMetadata?.teamCode ?? '').trim();
  const now = Date.now();

  if (event.triggerSource === 'PreSignUp_SignUp') {
    if (!typed) return event;
    if (CODES_TABLE) {
      const record = await checkCode(CODES_TABLE, typed, now);
      if (record?.status === 'active') return event;
      if (record) throw new Error(STATUS_MESSAGES[/** @type {'revoked'|'expired'|'used_up'} */ (record.status)]);
    }
    if (await isLegacyCode(typed)) return event;
    throw new Error(WRONG_CODE);
  }

  if (event.triggerSource === 'PostConfirmation_ConfirmSignUp' && typed) {
    /** @type {string | null} */
    let group = null;
    if (CODES_TABLE) {
      try {
        group = await useCode(CODES_TABLE, typed, now);
      } catch (error) {
        if (!(error instanceof CodeRefused)) throw error;
      }
    }
    if (!group && (await isLegacyCode(typed))) group = PILOT_GROUP;
    if (group) {
      await cognito.send(
        new AdminAddUserToGroupCommand({ UserPoolId: event.userPoolId, Username: event.userName, GroupName: group }),
      );
      console.log(JSON.stringify({ event: 'team_signup', userName: event.userName, role: group }));
    }
    // A code that ran out between sign-up and confirmation leaves the account
    // without a role; the person can join later with a fresh code.
  }
  // Every other trigger (admin-created users, forgotten-password confirmations…) passes through.
  return event;
}
