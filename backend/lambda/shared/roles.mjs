// @ts-check
// Who may do what. One table, used by every Lambda and checked on the server
// for every request: the app hiding a button is a convenience, not security.
//
//   Incident Commander (IC)   declares and closes the incident; appoints Field
//                             Commanders; everything a Field Commander can do.
//                             Assigned outside the app only (CLI), never by API.
//   Field Commander (FC)      launches and ends missions, manages team codes,
//                             switches people between pilot and responder, and
//                             can take over a drone in an emergency.
//   Pilot                     flies drones.
//   Responder                 sees the incident and adds pins and boundaries.
//
// Commanders are not pilots: they fly only after an Emergency takeover, which
// locks the drone to them (drone-control/handler.mjs).
// No code here talks to AWS, so the rules are unit-tested directly.

export const ROLES = Object.freeze({
  incidentCommander: 'incident_commander',
  fieldCommander: 'field_commander',
  pilot: 'pilot',
  responder: 'responder',
});

/** Highest first: someone in several groups gets the highest role.
 * @type {readonly string[]} */
export const ROLE_ORDER = Object.freeze([ROLES.incidentCommander, ROLES.fieldCommander, ROLES.pilot, ROLES.responder]);

/** Roles a commander can hand out in the app. Incident Commander is not one of them.
 * @type {readonly string[]} */
export const ASSIGNABLE_ROLES = Object.freeze([ROLES.fieldCommander, ROLES.pilot, ROLES.responder]);

/** Roles a team code can grant at sign-up. Commanders are appointed, never self-served.
 * @type {readonly string[]} */
export const CODE_ROLES = Object.freeze([ROLES.pilot, ROLES.responder]);

const COMMANDERS = [ROLES.incidentCommander, ROLES.fieldCommander];
const TEAM = [...ROLE_ORDER];

/** @type {Readonly<Record<string, readonly string[]>>} action → roles allowed */
export const PERMISSIONS = Object.freeze({
  readIncident: TEAM,
  editMap: TEAM,
  declareIncident: [ROLES.incidentCommander],
  closeIncident: [ROLES.incidentCommander],
  launchMission: COMMANDERS,
  endMission: COMMANDERS,
  manageTeam: COMMANDERS,
  appointFieldCommander: [ROLES.incidentCommander],
  takeover: COMMANDERS,
});

/** @type {Readonly<Record<string, string>>} */
export const ROLE_TITLES = Object.freeze({
  [ROLES.incidentCommander]: 'Incident Commander',
  [ROLES.fieldCommander]: 'Field Commander',
  [ROLES.pilot]: 'Pilot',
  [ROLES.responder]: 'Responder',
});

/**
 * The person's role from their Cognito groups, or null if they aren't on the
 * team (signed up without a team code).
 * @param {readonly string[]} groups
 * @returns {string | null}
 */
export function roleOf(groups) {
  return ROLE_ORDER.find((role) => groups.includes(role)) ?? null;
}

/**
 * @param {string | null} role
 * @param {keyof typeof PERMISSIONS} action
 */
export function can(role, action) {
  return role !== null && (PERMISSIONS[action] ?? []).includes(role);
}

/** Every action this role may take, for the app to decide what to show. */
export function permissionsOf(/** @type {string | null} */ role) {
  return Object.keys(PERMISSIONS).filter((action) => can(role, /** @type {any} */ (action)));
}

/** Flying needs the pilot group itself; commanders fly only through a takeover. */
export const isPilot = (/** @type {readonly string[]} */ groups) => groups.includes(ROLES.pilot);

/**
 * Why `actor` may not give `target` the role `newRole`, or null if they may.
 * @param {{ actorRole: string | null, actorUser: string, targetUser: string,
 *           targetRole: string | null, newRole: unknown }} change
 * @returns {string | null}
 */
export function assignmentError({ actorRole, actorUser, targetUser, targetRole, newRole }) {
  if (typeof newRole !== 'string' || !ASSIGNABLE_ROLES.includes(newRole)) {
    return `role must be one of: ${ASSIGNABLE_ROLES.join(', ')}`;
  }
  if (!can(actorRole, 'manageTeam')) return 'Only commanders can change roles.';
  if (actorUser === targetUser) return "You can't change your own role.";
  if (targetRole === ROLES.incidentCommander) return 'The Incident Commander is assigned outside the app.';
  if ((newRole === ROLES.fieldCommander || targetRole === ROLES.fieldCommander) && !can(actorRole, 'appointFieldCommander')) {
    return 'Only the Incident Commander can appoint or remove Field Commanders.';
  }
  return null;
}

/**
 * Cognito puts groups in the ID token as an array; API Gateway HTTP APIs hand
 * array claims to Lambda as the string "[a b]".
 * @param {unknown} claim
 * @returns {string[]}
 */
export function groupsFrom(claim) {
  if (Array.isArray(claim)) return claim.map(String);
  if (typeof claim !== 'string' || claim.trim() === '') return [];
  return claim
    .replace(/^\[|\]$/g, '')
    .split(/[\s,]+/)
    .filter(Boolean);
}
