// @ts-check
// Live role lookups. A role taken away in the app must stop working quickly,
// but the groups inside a sign-in token stay valid until the token expires
// (up to an hour). So every permission check asks Cognito for the person's
// current groups, cached for 30 s per Lambda instance: a revoked pilot is
// locked out within 30 s, and a held stick (4 requests/s) costs Cognito one
// call every 30 s.

import { AdminListGroupsForUserCommand, CognitoIdentityProviderClient } from '@aws-sdk/client-cognito-identity-provider';

export const ROLE_CACHE_MS = 30_000;

const cognito = new CognitoIdentityProviderClient({});
/** @type {Map<string, { groups: string[], at: number }>} */
const cache = new Map();

/**
 * The user's current Cognito groups.
 * @param {string} userPoolId
 * @param {string} username  the `cognito:username` claim
 * @param {number} [nowMs]
 * @returns {Promise<string[]>}
 */
export async function liveGroups(userPoolId, username, nowMs = Date.now()) {
  const hit = cache.get(username);
  if (hit && nowMs - hit.at < ROLE_CACHE_MS) return hit.groups;
  /** @type {string[]} */
  const groups = [];
  /** @type {string | undefined} */
  let NextToken;
  do {
    const page = await cognito.send(
      new AdminListGroupsForUserCommand({ UserPoolId: userPoolId, Username: username, NextToken }),
    );
    for (const group of page.Groups ?? []) if (group.GroupName) groups.push(group.GroupName);
    NextToken = page.NextToken;
  } while (NextToken);
  cache.set(username, { groups, at: nowMs });
  return groups;
}

/** Drops a cached entry, e.g. right after this Lambda changed someone's role. */
export function forgetGroups(/** @type {string} */ username) {
  cache.delete(username);
}

/** For tests. */
export function clearGroupCache() {
  cache.clear();
}
