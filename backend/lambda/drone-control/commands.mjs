// @ts-check
// Turns a controller request into a drone command (docs/backend-plan.md §4).
// No AWS calls here, so the rules can be unit-tested (test/commands.test.ts).
// The drone checks the same rules again (drone/dronecore.py): never trust
// only one side.

/** Hard limits. The drone enforces its own (lower or equal) limits too. */
export const LIMITS = Object.freeze({
  /** Horizontal speed at full stick, m/s. */
  minSpeedMps: 1,
  maxSpeedMps: 10,
  defaultSpeedMps: 5,
  /** How long one `move` keeps the drone moving if no newer one arrives (the dead-man timer). */
  minDurationMs: 200,
  maxDurationMs: 2000,
  defaultDurationMs: 1000,
  /** Altitude above takeoff, m. 120 m is about the US 400 ft limit. */
  minAltM: 5,
  maxAltM: 120,
  defaultTakeoffAltM: 10,
  /** A `move` that is still in transit after this many seconds must not run. */
  moveTtlS: 3,
  /** Everything else. */
  commandTtlS: 30,
});

/** Every command type the controller may send. */
export const COMMAND_TYPES = Object.freeze([
  'move',
  'takeoff',
  'land',
  'hover',
  'return_home',
  'goto',
  'drop_payload',
  'video_start',
  'video_stop',
]);

/** Same rule as backend/lib/iot-policies.ts DRONE_ID_PATTERN. */
export const DRONE_ID_PATTERN = /^[A-Za-z0-9_-]{1,64}$/;

export class BadRequest extends Error {}

/**
 * ISO 8601 UTC with whole seconds. The app and the drone reject fractions.
 * @param {number} ms
 */
export const isoSeconds = (ms) => new Date(ms).toISOString().replace(/\.\d{3}Z$/, 'Z');

/**
 * Sorts by time as a plain string, so it doubles as the CommandLog sort key.
 * @param {number} nowMs
 * @param {string} random
 */
export const newCommandId = (nowMs, random) => `${new Date(nowMs).toISOString()}-${random}`;

/**
 * @param {unknown} value
 * @param {string} name
 * @param {number} min
 * @param {number} max
 * @param {number} [fallback]
 */
function number(value, name, min, max, fallback) {
  if (value === undefined || value === null) {
    if (fallback !== undefined) return fallback;
    throw new BadRequest(`${name} is required`);
  }
  if (typeof value !== 'number' || !Number.isFinite(value)) throw new BadRequest(`${name} must be a number`);
  if (value < min || value > max) throw new BadRequest(`${name} must be ${min} to ${max}`);
  return value;
}

/** Stick values: -1…1, rounded so tiny jitter doesn't bloat the log.
 * @param {unknown} value
 * @param {string} name */
const stick = (value, name) => Math.round(number(value, name, -1, 1, 0) * 100) / 100;

/**
 * Validates a controller request and builds the MQTT payload for the drone.
 *
 * @param {{ droneId: string, body: any, issuedBy: string, nowMs: number, random: string }} input
 * @returns {Record<string, unknown>} the command, ready to publish on mercy/{incident}/drones/{droneId}/cmd
 */
export function buildCommand({ droneId, body, issuedBy, nowMs, random }) {
  if (!DRONE_ID_PATTERN.test(droneId)) throw new BadRequest('bad drone ID');
  if (typeof body !== 'object' || body === null || Array.isArray(body)) throw new BadRequest('body must be a JSON object');
  const type = body.type;
  if (typeof type !== 'string' || !COMMAND_TYPES.includes(type)) {
    throw new BadRequest(`type must be one of: ${COMMAND_TYPES.join(', ')}`);
  }

  /** @type {Record<string, unknown>} */
  const fields = {};
  switch (type) {
    case 'move': {
      // Body frame, like a Mode 2 transmitter: forward/right = right stick,
      // up/yaw = left stick. All four zero means "hold position".
      fields.forward = stick(body.forward, 'forward');
      fields.right = stick(body.right, 'right');
      fields.up = stick(body.up, 'up');
      fields.yaw = stick(body.yaw, 'yaw');
      fields.speedMps = number(body.speedMps, 'speedMps', LIMITS.minSpeedMps, LIMITS.maxSpeedMps, LIMITS.defaultSpeedMps);
      fields.durationMs = Math.round(
        number(body.durationMs, 'durationMs', LIMITS.minDurationMs, LIMITS.maxDurationMs, LIMITS.defaultDurationMs),
      );
      break;
    }
    case 'takeoff':
      fields.altM = number(body.altM, 'altM', LIMITS.minAltM, LIMITS.maxAltM, LIMITS.defaultTakeoffAltM);
      break;
    case 'goto':
      fields.lat = number(body.lat, 'lat', -90, 90);
      fields.lon = number(body.lon, 'lon', -180, 180);
      fields.altM = number(body.altM, 'altM', LIMITS.minAltM, LIMITS.maxAltM, 40);
      break;
    default:
      // land, hover, return_home, drop_payload, video_*: no parameters.
      break;
  }

  const ttlS = type === 'move' ? LIMITS.moveTtlS : LIMITS.commandTtlS;
  return {
    v: 1,
    commandId: newCommandId(nowMs, random),
    type,
    ...fields,
    // The drone drops a manual command older than the last one it obeyed,
    // so a QoS 1 redelivery can't replay an old stick position.
    issuedAtMs: nowMs,
    issuedBy,
    expiresAt: isoSeconds(nowMs + ttlS * 1000),
  };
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

/** One-line summary for logs and the app's command list.
 * @param {Record<string, any>} command */
export function describe(command) {
  switch (command.type) {
    case 'move': {
      const { forward, right, up, yaw, speedMps } = command;
      if (!forward && !right && !up && !yaw) return 'move: hold position';
      const parts = [];
      if (forward) parts.push(`${forward > 0 ? 'forward' : 'back'} ${Math.abs(forward)}`);
      if (right) parts.push(`${right > 0 ? 'right' : 'left'} ${Math.abs(right)}`);
      if (up) parts.push(`${up > 0 ? 'up' : 'down'} ${Math.abs(up)}`);
      if (yaw) parts.push(`turn ${yaw > 0 ? 'right' : 'left'} ${Math.abs(yaw)}`);
      return `move: ${parts.join(', ')} @ ${speedMps} m/s`;
    }
    case 'takeoff':
      return `takeoff to ${command.altM} m`;
    case 'goto':
      return `goto ${command.lat.toFixed(5)}, ${command.lon.toFixed(5)} at ${command.altM} m`;
    default:
      return String(command.type).replace('_', ' ');
  }
}
