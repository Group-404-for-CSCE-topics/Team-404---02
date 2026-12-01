// @ts-check
// Team codes that commanders create in the app (TeamCodes table).
//
// A code is 8 characters from an alphabet without look-alikes (no 0/O, 1/I/L),
// shown as XXXX-XXXX so it can be read over a radio. Only its SHA-256 is
// stored, so a leaked table doesn't leak working codes. Each code grants one
// role (pilot or responder), expires, and can be limited to a number of uses
// and revoked at any time.

import { createHash, randomInt } from 'node:crypto';

export const ALPHABET = '23456789ABCDEFGHJKMNPQRSTUVWXYZ';
/** How long a code may last, in hours: 12 h, 24 h or 7 days. */
export const CODE_HOURS = Object.freeze([12, 24, 168]);
export const MAX_USES_LIMIT = 500;

/** @param {(max: number) => number} [pick] random index source (tests pass a fixed one) */
export function generateCode(pick = (max) => randomInt(max)) {
  let raw = '';
  for (let i = 0; i < 8; i++) raw += ALPHABET[pick(ALPHABET.length)];
  return `${raw.slice(0, 4)}-${raw.slice(4)}`;
}

/** Case, spaces and dashes don't matter when typing a code. */
export const normalizeCode = (/** @type {string} */ code) => code.toUpperCase().replace(/[^A-Z0-9]/g, '');

/** Table key for a code. */
export const hashCode = (/** @type {string} */ code) => createHash('sha256').update(normalizeCode(code)).digest('hex');

/** Short, non-secret ID used to list and revoke a code. */
export const codeId = (/** @type {string} */ hash) => hash.slice(0, 12);

/**
 * @param {{ revoked?: boolean, expiresAtMs: number, uses?: number, maxUses?: number | null }} code
 * @param {number} nowMs
 * @returns {'active' | 'revoked' | 'expired' | 'used_up'}
 */
export function codeStatus(code, nowMs) {
  if (code.revoked) return 'revoked';
  if (nowMs >= code.expiresAtMs) return 'expired';
  if (code.maxUses != null && (code.uses ?? 0) >= code.maxUses) return 'used_up';
  return 'active';
}

/** Why a code can't be used, in words for the person typing it. */
export const STATUS_MESSAGES = Object.freeze({
  revoked: 'That team code was revoked. Ask your commander for a new one.',
  expired: 'That team code has expired. Ask your commander for a new one.',
  used_up: 'That team code has been used the maximum number of times.',
  unknown: 'Team code is wrong. Leave it empty to create an account without a team role.',
});
