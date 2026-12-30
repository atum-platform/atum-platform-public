// Monotonic-shape checks shared by the S1 pack author and its regression tests.

export function canon(value) { return JSON.stringify(sortDeep(value)); }

function sortDeep(value) {
  if (Array.isArray(value)) return value.map(sortDeep);
  if (value && typeof value === "object")
    return Object.fromEntries(Object.keys(value).sort().map((key) => [key, sortDeep(value[key])]));
  return value;
}

function sameExcept(a, b, keys) { return canon(omit(a, keys)) === canon(omit(b, keys)); }
function omit(object, keys) {
  return Object.fromEntries(Object.entries(object).filter(([key]) => !keys.includes(key)));
}

/** A missing bound is infinity. A minor version may remove a bound or move it outwards only. */
function boundsWiden(a, b) {
  const minimum = a.min === undefined ? b.min === undefined : b.min === undefined || b.min <= a.min;
  const maximum = a.max === undefined ? b.max === undefined : b.max === undefined || b.max >= a.max;
  return minimum && maximum;
}

export function widens(a, b) {
  if (canon(a) === canon(b)) return true;
  // A later minor may retain the exact prior shape as one branch while adding a
  // second authorization envelope. Likewise, a frozen literal may widen to a
  // closed version set that still contains the prior literal.
  if (b?.anyOf && !a?.anyOf) return b.anyOf.some((option) => widens(a, option));
  if (Object.prototype.hasOwnProperty.call(a ?? {}, "const") && b?.enum)
    return b.enum.some((value) => canon(value) === canon(a.const));
  if (!a || !b || typeof a !== "object" || typeof b !== "object" || "ref" in a || "ref" in b) return false;
  if (a.enum && b.enum) return sameExcept(a, b, ["enum"]) && a.enum.every((value) => b.enum.includes(value));
  if (a.anyOf && b.anyOf) {
    return sameExcept(a, b, ["anyOf"]) && b.anyOf.length >= a.anyOf.length && a.anyOf.every((option, i) => widens(option, b.anyOf[i]));
  }
  if (a.type === "object" && b.type === "object") {
    if (!sameExcept(a, b, ["required", "optional"])) return false;
    const [ar, br, ao, bo] = [a.required ?? {}, b.required ?? {}, a.optional ?? {}, b.optional ?? {}];
    if (canon(Object.keys(ar).sort()) !== canon(Object.keys(br).sort())) return false;
    return Object.keys(ar).every((key) => widens(ar[key], br[key])) && Object.keys(ao).every((key) => key in bo && widens(ao[key], bo[key]));
  }
  if (a.type === "array" && b.type === "array")
    return sameExcept(a, b, ["items", "min", "max"]) && boundsWiden(a, b) && widens(a.items, b.items);
  if (["string", "integer"].includes(a.type) && a.type === b.type)
    return sameExcept(a, b, ["min", "max"]) && boundsWiden(a, b);
  return false;
}

// Parameters are not schemas. Only bounds whose meaning is explicitly monotonic may widen in a
// minor version; all other numeric changes remain contract changes the harness rejects.
const MONOTONIC_MAX_PARAMETERS = new Set(["home_max_bytes", "outbox_body_max_bytes"]);

function hydrationWidens(base, next) {
  if (canon(base) === canon(next)) return true;
  if (!base || !next || typeof base !== "object" || typeof next !== "object") return false;
  if (!sameExcept(base, next, ["caps"])) return false;
  const a = base.caps, b = next.caps;
  return a && b && sameExcept(a, b, ["bytes"]) && Number.isSafeInteger(a.bytes) &&
    Number.isSafeInteger(b.bytes) && b.bytes >= a.bytes;
}

export function additiveProblems(base, next) {
  const out = [];
  for (const key of ["routes", "migrations", "s3"]) {
    if (key in base && canon(base[key]) !== canon(next[key])) out.push(`${key} changed`);
  }
  if (base.hydration && !hydrationWidens(base.hydration, next.hydration)) out.push("hydration changed");
  for (const [name, direction] of Object.entries(base.directions ?? {})) {
    if (canon(direction) !== canon(next.directions?.[name])) out.push(`direction ${name} changed`);
  }
  for (const [key, value] of Object.entries(base.parameters ?? {})) {
    const candidate = next.parameters?.[key];
    const allowed = candidate === value || MONOTONIC_MAX_PARAMETERS.has(key) &&
      Number.isSafeInteger(value) && Number.isSafeInteger(candidate) && candidate >= value;
    if (!allowed) out.push(`parameter ${key} changed`);
  }
  if (base.signing) {
    if (!sameExcept(base.signing, next.signing ?? {}, ["signers"])) out.push("signing changed");
    for (const [type, signer] of Object.entries(base.signing.signers ?? {})) {
      if (canon(next.signing?.signers?.[type]) !== canon(signer)) out.push(`signer of ${type} changed`);
    }
  }
  for (const [name, schema] of Object.entries(base.types ?? {}))
    if (!widens(schema, next.types?.[name])) out.push(`type ${name} narrowed or changed`);
  for (const [name, message] of Object.entries(base.messages ?? {})) {
    const nextMessage = next.messages?.[name];
    if (!nextMessage || nextMessage.direction !== message.direction || !widens(message.schema, nextMessage.schema))
      out.push(`message ${name} narrowed or changed`);
  }
  const nextInvariants = new Map((next.invariants ?? []).map((rule) => [rule.id, canon(rule)]));
  for (const rule of base.invariants ?? [])
    if (nextInvariants.get(rule.id) !== canon(rule)) out.push(`invariant ${rule.id} dropped or changed`);
  for (const [name, machine] of Object.entries(base.state_machines ?? {})) {
    if (canon(machine) !== canon(next.state_machines?.[name])) out.push(`state machine ${name} changed`);
  }
  return out;
}
