// @ts-check
// Cognito triggers for self sign-up from the app's "Create account" screen.
//
//   Pre sign-up          a team code was typed but it's wrong → refuse, so the
//                        person finds out right away instead of after the email step
//   Post confirmation    email confirmed and the team code is right → add to `pilot`
//
// No code at all is fine: the account can sign in and watch, but not fly.
// The code lives in SSM Parameter Store (SecureString), so it's never in the
// repo or the CloudFormation template, and it can change without a deploy:
//   aws ssm put-parameter --name /mercydrones/team-code --type SecureString --overwrite --value '<code>'
// The app sends it as ClientMetadata.teamCode on SignUp and ConfirmSignUp.

import { createHash, timingSafeEqual } from 'node:crypto';
import { AdminAddUserToGroupCommand, CognitoIdentityProviderClient } from '@aws-sdk/client-cognito-identity-provider';
import { GetParameterCommand, SSMClient } from '@aws-sdk/client-ssm';

const PARAMETER = process.env.TEAM_CODE_PARAMETER ?? '/mercydrones/team-code';
const PILOT_GROUP = process.env.PILOT_GROUP ?? 'pilot';
const CACHE_MS = 60_000;

export const WRONG_CODE = 'Team code is wrong. Leave it empty to create a watch-only account.';

const ssm = new SSMClient({});
const cognito = new CognitoIdentityProviderClient({});
/** @type {{ value: string | null, at: number } | undefined} */
let cached;

/** The team code, or null if none is set (then nobody becomes a pilot by sign-up). */
async function teamCode() {
  if (cached && Date.now() - cached.at < CACHE_MS) return cached.value;
  let value = null;
  try {
    const { Parameter } = await ssm.send(new GetParameterCommand({ Name: PARAMETER, WithDecryption: true }));
    value = Parameter?.Value?.trim() || null;
  } catch (error) {
    if (/** @type {any} */ (error)?.name !== 'ParameterNotFound') throw error;
    console.warn(`No ${PARAMETER} parameter: sign-ups can't become pilots until it's set.`);
  }
  cached = { value, at: Date.now() };
  return value;
}

/** Constant-time comparison, so response timing doesn't leak the code. */
export function sameCode(/** @type {string} */ typed, /** @type {string} */ expected) {
  const digest = (/** @type {string} */ s) => createHash('sha256').update(s.trim().toUpperCase()).digest();
  return timingSafeEqual(digest(typed), digest(expected));
}

/**
 * @param {{ triggerSource: string, userPoolId: string, userName: string,
 *           request: { clientMetadata?: Record<string, string> } }} event
 */
export async function handler(event) {
  const typed = (event.request.clientMetadata?.teamCode ?? '').trim();

  if (event.triggerSource === 'PreSignUp_SignUp') {
    if (typed) {
      const expected = await teamCode();
      if (!expected || !sameCode(typed, expected)) throw new Error(WRONG_CODE);
    }
    return event;
  }

  if (event.triggerSource === 'PostConfirmation_ConfirmSignUp' && typed) {
    const expected = await teamCode();
    if (expected && sameCode(typed, expected)) {
      await cognito.send(
        new AdminAddUserToGroupCommand({ UserPoolId: event.userPoolId, Username: event.userName, GroupName: PILOT_GROUP }),
      );
      console.log(JSON.stringify({ event: 'pilot_signup', userName: event.userName }));
    }
  }
  // Every other trigger (admin-created users, forgotten-password confirmations…) passes through.
  return event;
}
