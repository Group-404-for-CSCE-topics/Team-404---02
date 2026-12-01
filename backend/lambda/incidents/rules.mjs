// @ts-check
// Validation and merge rules for incidents, missions, the shared map and the
// log. No AWS calls here, so everything is unit-tested (test/incidents.test.ts).
//
// The JSON shapes match the app's Codable types exactly (MapAnnotations.swift,
// IncidentLog.swift, IncidentSession.swift), so records pass through as-is.

export class BadRequest extends Error {}

export const INCIDENT_TYPES = Object.freeze(['wildfire', 'earthquake', 'flood', 'other']);
export const PIN_CATEGORIES = Object.freeze(['person_trapped', 'person_not_trapped', 'accelerant', 'gas_leak', 'drone', 'other']);
export const DRONE_ID_PATTERN = /^[A-Za-z0-9_-]{1,64}$/;
const UUID = /^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$/;
const ISO_SECONDS = /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$/;

export const LIMITS = Object.freeze({
  pins: 2000,
  boundaries: 500,
  deletions: 5000,
  polygonCorners: 200,
  missionDrones: 20,
  text: 200,
  detail: 500,
});

/** ISO 8601 UTC with whole seconds, the app's date format. */
export const isoSeconds = (/** @type {number} */ ms) => new Date(ms).toISOString().replace(/\.\d{3}Z$/, 'Z');

/** INC-20261201-1432-ab12: sortable, and short enough to read out on a radio. */
export function newIncidentId(/** @type {number} */ nowMs, /** @type {string} */ random) {
  const iso = new Date(nowMs).toISOString();
  return `INC-${iso.slice(0, 10).replace(/-/g, '')}-${iso.slice(11, 16).replace(':', '')}-${random.slice(0, 4)}`;
}

/** Sorts by launch time as a plain string. */
export const newMissionId = (/** @type {number} */ nowMs, /** @type {string} */ random) =>
  `M-${new Date(nowMs).toISOString()}-${random.slice(0, 6)}`;

/** Seconds since the incident started (negative if before), or null without an incident. */
export function elapsedSeconds(/** @type {number} */ atMs, /** @type {number | null | undefined} */ startedAtMs) {
  return startedAtMs == null ? null : Math.floor((atMs - startedAtMs) / 1000);
}

// ------------------------------------------------------------ field checks

/** @param {unknown} body */
function object(body, name = 'body') {
  if (typeof body !== 'object' || body === null || Array.isArray(body)) throw new BadRequest(`${name} must be a JSON object`);
  return /** @type {Record<string, any>} */ (body);
}

/** @param {unknown} value @param {string} name @param {number} max @param {boolean} [required] */
function text(value, name, max, required = false) {
  if (value === undefined || value === null || value === '') {
    if (required) throw new BadRequest(`${name} is required`);
    return '';
  }
  if (typeof value !== 'string') throw new BadRequest(`${name} must be text`);
  const trimmed = value.trim();
  if (required && !trimmed) throw new BadRequest(`${name} is required`);
  if (trimmed.length > max) throw new BadRequest(`${name} must be at most ${max} characters`);
  return trimmed;
}

/** @param {unknown} value @param {string} name */
function uuid(value, name) {
  if (typeof value !== 'string' || !UUID.test(value)) throw new BadRequest(`${name} must be a UUID`);
  return value.toUpperCase();
}

/** @param {unknown} value @param {string} name */
function isoDate(value, name) {
  if (typeof value !== 'string' || !ISO_SECONDS.test(value) || Number.isNaN(Date.parse(value))) {
    throw new BadRequest(`${name} must be an ISO 8601 UTC time with whole seconds`);
  }
  return value;
}

/** @param {unknown} value @param {string} name */
export function point(value, name = 'point') {
  const p = object(value, name);
  const { latitude, longitude } = p;
  if (typeof latitude !== 'number' || !Number.isFinite(latitude) || latitude < -90 || latitude > 90) {
    throw new BadRequest(`${name}.latitude must be -90 to 90`);
  }
  if (typeof longitude !== 'number' || !Number.isFinite(longitude) || longitude < -180 || longitude > 180) {
    throw new BadRequest(`${name}.longitude must be -180 to 180`);
  }
  return { latitude, longitude };
}

/** @param {unknown} value @param {string} name */
function polygon(value, name) {
  if (!Array.isArray(value) || value.length < 3) throw new BadRequest(`${name} needs at least 3 corners`);
  if (value.length > LIMITS.polygonCorners) throw new BadRequest(`${name} has more than ${LIMITS.polygonCorners} corners`);
  return value.map((p, i) => point(p, `${name}[${i}]`));
}

/** @param {unknown} value @param {string} name */
function color(value, name) {
  if (typeof value !== 'number' || !Number.isInteger(value) || value < 0 || value > 0xffffff) {
    throw new BadRequest(`${name} must be a 0xRRGGBB number`);
  }
  return value;
}

/** @param {unknown} value @param {string} name */
function optionalInt(value, name) {
  if (value === undefined || value === null) return undefined;
  if (typeof value !== 'number' || !Number.isInteger(value)) throw new BadRequest(`${name} must be a whole number`);
  return value;
}

// --------------------------------------------------------------- requests

/** POST /incidents (and a mission launched with no incident active). */
export function validateDeclare(/** @type {unknown} */ body) {
  const b = object(body);
  const type = b.type ?? 'other';
  if (!INCIDENT_TYPES.includes(type)) throw new BadRequest(`type must be one of: ${INCIDENT_TYPES.join(', ')}`);
  return { name: text(b.name, 'name', 80), type, origin: point(b.origin, 'origin') };
}

/** POST /missions */
export function validateMission(/** @type {unknown} */ body) {
  const b = object(body);
  const type = b.type;
  if (!INCIDENT_TYPES.includes(type)) throw new BadRequest(`type must be one of: ${INCIDENT_TYPES.join(', ')}`);
  const area = object(b.area, 'area');
  const droneIds = b.droneIds ?? [];
  if (!Array.isArray(droneIds) || droneIds.some((id) => typeof id !== 'string' || !DRONE_ID_PATTERN.test(id))) {
    throw new BadRequest('droneIds must be a list of drone IDs');
  }
  if (droneIds.length > LIMITS.missionDrones) throw new BadRequest(`at most ${LIMITS.missionDrones} drones per mission`);
  const noDrones = b.noDrones === true;
  // Launching without drones must be a deliberate choice, never an empty list.
  if (noDrones && droneIds.length > 0) throw new BadRequest('Choose drones or launch without drones, not both.');
  if (!noDrones && droneIds.length === 0) {
    throw new BadRequest('Choose at least one drone, or select "Launch without drones".');
  }
  return {
    type,
    name: text(b.name, 'name', 80),
    area: {
      boundaryId: uuid(area.boundaryId, 'area.boundaryId'),
      name: text(area.name, 'area.name', 80, true),
      points: polygon(area.points, 'area.points'),
      colorHex: color(area.colorHex ?? 0x15924a, 'area.colorHex'),
    },
    droneIds: [...new Set(droneIds)],
    noDrones,
  };
}

// ------------------------------------------------------- pins and boundaries

/** @param {unknown} value @param {number} i */
function pin(value, i) {
  const p = object(value, `pins[${i}]`);
  if (!PIN_CATEGORIES.includes(p.category)) throw new BadRequest(`pins[${i}].category is not a pin category`);
  /** @type {Record<string, unknown>} */
  const out = {
    id: uuid(p.id, `pins[${i}].id`),
    category: p.category,
    note: text(p.note, `pins[${i}].note`, LIMITS.text),
    coordinate: point(p.coordinate, `pins[${i}].coordinate`),
    createdAt: isoDate(p.createdAt, `pins[${i}].createdAt`),
  };
  if (p.incidentId != null) out.incidentId = text(p.incidentId, `pins[${i}].incidentId`, 64);
  const elapsed = optionalInt(p.elapsedSeconds, `pins[${i}].elapsedSeconds`);
  if (elapsed !== undefined) out.elapsedSeconds = elapsed;
  if (p.author != null) out.author = text(p.author, `pins[${i}].author`, LIMITS.text);
  return out;
}

/** @param {unknown} value @param {number} i */
function boundary(value, i) {
  const b = object(value, `boundaries[${i}]`);
  /** @type {Record<string, unknown>} */
  const out = {
    id: uuid(b.id, `boundaries[${i}].id`),
    name: text(b.name, `boundaries[${i}].name`, 80, true),
    points: polygon(b.points, `boundaries[${i}].points`),
    colorHex: color(b.colorHex, `boundaries[${i}].colorHex`),
    createdAt: isoDate(b.createdAt, `boundaries[${i}].createdAt`),
  };
  if (b.editedAt != null) out.editedAt = isoDate(b.editedAt, `boundaries[${i}].editedAt`);
  return out;
}

/** PUT /incidents/{id}/annotations: the app's MapAnnotationSnapshot. */
export function validateSnapshot(/** @type {unknown} */ body) {
  const b = object(body);
  const list = (/** @type {unknown} */ v, /** @type {string} */ name, /** @type {number} */ max) => {
    if (v === undefined) return [];
    if (!Array.isArray(v)) throw new BadRequest(`${name} must be a list`);
    if (v.length > max) throw new BadRequest(`${name} has more than ${max} entries`);
    return v;
  };
  return {
    pins: list(b.pins, 'pins', LIMITS.pins).map(pin),
    boundaries: list(b.boundaries, 'boundaries', LIMITS.boundaries).map(boundary),
    deletions: list(b.deletions, 'deletions', LIMITS.deletions).map((d, i) => {
      const o = object(d, `deletions[${i}]`);
      return { id: uuid(o.id, `deletions[${i}].id`), deletedAt: isoDate(o.deletedAt, `deletions[${i}].deletedAt`) };
    }),
  };
}

/** Same rule as the app: the later recolor wins; a same-second tie goes to the higher color. */
export function supersedes(/** @type {any} */ a, /** @type {any} */ b) {
  const changed = (/** @type {any} */ x) => Date.parse(x.editedAt ?? x.createdAt);
  return changed(a) !== changed(b) ? changed(a) > changed(b) : a.colorHex > b.colorHex;
}

/**
 * What to write so the stored map includes `incoming`, by the same merge rules
 * as the app (MapAnnotationSnapshot.merged): nothing is lost, a deletion on any
 * device wins, and the later boundary edit wins. Only changes are written.
 * @param {{ pins: Map<string, any>, boundaries: Map<string, any>, deletions: Map<string, string> }} stored
 * @param {ReturnType<typeof validateSnapshot>} incoming
 */
export function planMerge(stored, incoming) {
  /** @type {Array<{ recordId: string, kind: 'pin' | 'boundary' | 'del', record: any }>} */
  const puts = [];
  /** @type {string[]} */
  const removes = [];
  const deleted = new Map(stored.deletions);

  for (const d of incoming.deletions) {
    const known = deleted.get(d.id);
    if (known && Date.parse(known) <= Date.parse(d.deletedAt)) continue;
    deleted.set(d.id, d.deletedAt);
    puts.push({ recordId: `del#${d.id}`, kind: 'del', record: d });
    if (stored.pins.has(d.id)) removes.push(`pin#${d.id}`);
    if (stored.boundaries.has(d.id)) removes.push(`boundary#${d.id}`);
  }
  for (const p of incoming.pins) {
    const id = String(p.id);
    if (deleted.has(id) || stored.pins.has(id)) continue; // pins can't be edited
    puts.push({ recordId: `pin#${id}`, kind: 'pin', record: p });
  }
  for (const b of incoming.boundaries) {
    const id = String(b.id);
    if (deleted.has(id)) continue;
    const kept = stored.boundaries.get(id);
    if (kept && !supersedes(b, kept)) continue;
    puts.push({ recordId: `boundary#${id}`, kind: 'boundary', record: b });
  }
  return { puts, removes };
}

// --------------------------------------------------------------------- log

export const LOG_KINDS = Object.freeze([
  'pin_placed',
  'pin_removed',
  'boundary_drawn',
  'boundary_removed',
  'incident_declared',
  'incident_closed',
  'mission_launched',
  'mission_ended',
  'role_changed',
  'code_created',
  'code_revoked',
  'drone_takeover',
  'drone_released',
]);

/** POST /incidents/{id}/log: one of the app's LogEntry values. */
export function validateLogEntry(/** @type {unknown} */ body) {
  const b = object(body);
  if (!LOG_KINDS.includes(b.kind)) throw new BadRequest(`kind must be one of: ${LOG_KINDS.join(', ')}`);
  /** @type {Record<string, unknown>} */
  const out = {
    id: uuid(b.id, 'id'),
    kind: b.kind,
    title: text(b.title, 'title', LIMITS.text, true),
    detail: text(b.detail, 'detail', LIMITS.detail),
    urgent: b.urgent === true,
    deviceID: text(b.deviceID, 'deviceID', 64, true),
    createdAt: isoDate(b.createdAt, 'createdAt'),
  };
  if (b.pinCategory != null) {
    if (!PIN_CATEGORIES.includes(b.pinCategory)) throw new BadRequest('pinCategory is not a pin category');
    out.pinCategory = b.pinCategory;
  }
  if (b.colorHex != null) out.colorHex = color(b.colorHex, 'colorHex');
  if (b.coordinate != null) out.coordinate = point(b.coordinate, 'coordinate');
  const elapsed = optionalInt(b.elapsedSeconds, 'elapsedSeconds');
  if (elapsed !== undefined) out.elapsedSeconds = elapsed;
  return out;
}
