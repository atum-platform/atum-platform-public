#!/usr/bin/env node
// Authors spec/apple-device/v1: the iPhone Apple-sources to-device wire
// (REQ-APPLE-INTEGRATIONS-01 Wave 3). The pack is frozen once merged; this
// script exists so the pack can be re-derived and proven unchanged.
//
//   node spec/apple-device/author-pack.mjs           # write v1/
//   node spec/apple-device/author-pack.mjs --check   # prove v1/ is exactly this
//
// README prose lives in readme-1.md (this directory) and is copied to v1/README.md.
// The decision vectors are generated twice over: as fixtures, and by the small
// reference functions below, which follow the order of the Sol-approved Swift
// (atum-mobile-client 907b9e73: AppleDeviceGate, AppleWriteLedger). Authoring
// fails if a fixture and its reference function disagree.

import { createHash } from "node:crypto";
import { existsSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const family = dirname(fileURLToPath(import.meta.url));
const root = join(family, "v1");
const check = process.argv.includes("--check");

const SAFE = Number.MAX_SAFE_INTEGER;
const object = (required, optional = {}, extra = {}) => ({ type: "object", required, optional, additional: false, ...extra });
const ref = (name) => ({ ref: name });
const text = (min, max) => ({ type: "string", min, max });
const int = (min, max) => ({ type: "integer", min, max });
const rows = (items, max) => ({ type: "array", items, min: 0, max });
const bool = { type: "boolean" };
const T = { const: true };
const F = { const: false };
const json = (value) => `${JSON.stringify(value, null, 2)}\n`;
const canonical = (value) => {
  if (Array.isArray(value)) return `[${value.map(canonical).join(",")}]`;
  if (value !== null && typeof value === "object") {
    return `{${Object.keys(value).sort().map((key) => `${JSON.stringify(key)}:${canonical(value[key])}`).join(",")}}`;
  }
  return JSON.stringify(value);
};
const encodedBytes = (value) => Buffer.byteLength(canonical(value), "utf8");
const must = (ok, message) => { if (!ok) throw new Error(`apple-device author: ${message}`); };

// ------------------------------------------------------------------ constants

const parameters = {
  request_max_bytes: 4096,
  response_max_bytes: 65536,
  hint_wait_ms: 2000,
  silent_window_ms: 15000,
  prompt_window_ms: 90000,
  cancel_confirm_window_ms: 15000,
  own_send_window_ms: 600000,
  presence_recent_turn_ms: 600000,
  background_grace_ms: 8000,
  requests_per_owner_event_max: 20,
  completions_per_owner_event_max: 3,
  same_device_retransmits_max: 1,
  calendar_span_max_ms: 2678400000,
  rows_max: 50,
  reminder_days_max: 30,
  contact_matches_max: 10,
  contact_rows_per_response_max: 1,
  contact_values_per_kind_max: 1,
};

const SOURCES = ["calendar", "reminders", "contacts"];
const operations = {
  "calendar.events": { source: "calendar", kind: "read", effect_id: "optional" },
  "calendar.create": { source: "calendar", kind: "create", effect_id: "required" },
  "reminders.list": { source: "reminders", kind: "read", effect_id: "optional" },
  "reminders.create": { source: "reminders", kind: "create", effect_id: "required" },
  "reminders.complete": { source: "reminders", kind: "completion", effect_id: "required" },
  "contacts.search": { source: "contacts", kind: "read", effect_id: "optional" },
  status: { source: null, kind: "read", effect_id: "optional" },
};
const OPS = Object.keys(operations);
const WRITES = OPS.filter((op) => operations[op].kind !== "read");
const STATUSES = [
  "ok", "source_off", "needs_permission", "phone_not_open", "outcome_unknown",
  "cancelled", "confirm_required", "limit_reached", "unavailable", "conflict",
];
const REFUSALS = STATUSES.filter((status) => status !== "ok");
const SHIELD_DROP = ["red_unknown_device", "red_mismatched_sender"];
const SHIELD_PASS = [
  "none", "grey", "red_authenticity_not_guaranteed", "red_unsigned_device",
  "red_unverified_identity", "red_verification_violation",
];
const SOURCE_STATES = ["ready", "limited", "off", "needs_permission", "restricted"];
const GATE_DROPS = [
  "cleartext", "sender_not_own_assistant", "device_not_trusted", "malformed", "room_not_proven",
  "not_own_send", "nonce_mismatch", "expired", "replay", "cancel_mismatch",
];
const PHONE_EVENTS = ["io.atum.origin", "io.atum.device.presence", "io.atum.device.progress", "io.atum.device.response"];

const INSTANT = "[0-9]{4}-(0[1-9]|1[0-2])-(0[1-9]|[12][0-9]|3[01])T([01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9]([.][0-9]{3})?(Z|[+-]([01][0-9]|2[0-3]):[0-5][0-9])";
const DATE = "[0-9]{4}-(0[1-9]|1[0-2])-(0[1-9]|[12][0-9]|3[01])";

// ------------------------------------------------------------------ types

const envelope = (required, optional = {}) => object(required, optional, { maxEncodedBytes: parameters.request_max_bytes });
const requestType = (op) => {
  const fields = {
    v: ref("version"), id: ref("identifier"), op: { const: op }, args: ref(`args.${op}`), room_id: ref("room_id"),
    owner_event_id: ref("event_id"), nonce: ref("nonce"), expires_at: ref("millis"),
  };
  return operations[op].effect_id === "required"
    ? envelope({ ...fields, effect_id: ref("identifier") })
    : envelope(fields, { effect_id: ref("identifier") });
};
const exactly = (items, count) => ({ type: "array", items, min: count, max: count });
const contactRow = (phones, emails) => object({ name: text(1, 200), phones, emails }, { organization: text(1, 200) });
const writeResult = (fields) => ({ ...fields, destination: ref("destination"), confirmed: bool });
const readiness = ["ready", "off", "needs_permission", "restricted"];

const types = {
  version: { const: 1 },
  identifier: { type: "string", min: 1, max: 255, pattern: "[!-~]+" },
  room_id: { type: "string", min: 2, max: 255, pattern: "![!-~]+" },
  event_id: { type: "string", min: 2, max: 255, pattern: "[$][!-~]+" },
  nonce: { type: "string", min: 1, max: 128, pattern: "[!-~]+" },
  millis: int(1, SAFE),
  source: { enum: SOURCES },
  op: { enum: OPS },
  status: { enum: STATUSES },
  instant: { type: "string", min: 20, max: 29, pattern: INSTANT },
  date: { type: "string", min: 10, max: 10, pattern: DATE },
  due: { anyOf: [ref("instant"), ref("date")] },
  repeat: { enum: ["daily", "weekly", "monthly", "yearly"] },
  title: text(1, 200),
  location: text(1, 200),
  notes: text(1, 2000),
  row_title: text(0, 200),
  row_notes: text(1, 500),
  list_name: text(1, 200),
  destination: object({ name: ref("list_name"), verified_personal: bool }),
  event_row: object(
    { id: ref("identifier"), title: ref("row_title"), start: ref("instant"), end: ref("instant"), all_day: bool, calendar: ref("list_name") },
    { location: ref("location"), notes: ref("row_notes") },
  ),
  reminder_row: object(
    { id: ref("identifier"), title: ref("row_title"), list: ref("list_name") },
    { due: ref("due"), notes: ref("row_notes") },
  ),
  contact_value: object({ value: text(1, 254) }, { label: text(1, 64) }),
  // A contact as it leaves the phone. `contact_row`: the one match had at most one phone and
  // at most one email, so there was nothing to choose. `contact_row_phone` and
  // `contact_row_email`: the person chose on the phone, and only the chosen value is here.
  contact_row: contactRow(rows(ref("contact_value"), parameters.contact_values_per_kind_max), rows(ref("contact_value"), parameters.contact_values_per_kind_max)),
  contact_row_phone: contactRow(exactly(ref("contact_value"), 1), exactly(ref("contact_value"), 0)),
  contact_row_email: contactRow(exactly(ref("contact_value"), 0), exactly(ref("contact_value"), 1)),

  "args.calendar.events": object({ start: ref("instant"), end: ref("instant") }, { limit: int(1, parameters.rows_max) }),
  "args.calendar.create": object(
    { title: ref("title"), start: ref("instant"), end: ref("instant"), external_content_read_in_turn: bool },
    { all_day: bool, location: ref("location"), notes: ref("notes") },
  ),
  "args.reminders.list": object(
    { scope: { enum: ["open", "due"] } },
    { days: int(1, parameters.reminder_days_max), limit: int(1, parameters.rows_max) },
  ),
  "args.reminders.create": object(
    { title: ref("title"), external_content_read_in_turn: bool },
    { due: ref("due"), notes: ref("notes"), repeat: ref("repeat") },
  ),
  "args.reminders.complete": object({ id: ref("identifier"), external_content_read_in_turn: bool }),
  "args.contacts.search": object({ query: text(2, 80) }, { limit: int(1, parameters.contact_matches_max) }),
  "args.status": object({}),

  "result.calendar.events": object({ events: rows(ref("event_row"), parameters.rows_max), more: bool }),
  "result.calendar.create": object(writeResult({
    id: ref("identifier"),
    saved: object(
      { title: ref("title"), start: ref("instant"), end: ref("instant"), all_day: bool },
      { location: ref("location"), notes: ref("notes") },
    ),
  })),
  "result.reminders.list": object({ reminders: rows(ref("reminder_row"), parameters.rows_max), more: bool }),
  "result.reminders.create": object(writeResult({
    id: ref("identifier"),
    saved: object({ title: ref("title") }, { due: ref("due"), notes: ref("notes"), repeat: ref("repeat") }),
  })),
  "result.reminders.complete": object(writeResult({ id: ref("identifier"), title: ref("row_title") })),
  "result.contacts.search": { anyOf: [
    object({ contacts: exactly(ref("contact_row"), 0), picked: F }),
    object({ contacts: exactly(ref("contact_row"), 1), picked: F }),
    object({ contacts: exactly(ref("contact_row_phone"), 1), picked: T }),
    object({ contacts: exactly(ref("contact_row_email"), 1), picked: T }),
  ] },
  "result.status": object({
    calendar: { enum: readiness },
    reminders: { enum: readiness },
    contacts: { enum: ["ready", "limited", "off", "needs_permission", "restricted"] },
  }),

  origin: envelope({
    v: ref("version"), room_id: ref("room_id"), event_id: ref("event_id"), device_id: ref("identifier"), nonce: ref("nonce"),
    apple_capable: T, apple: { type: "array", items: ref("source"), min: 0, max: SOURCES.length, unique: true }, fg: bool,
  }),
  ...Object.fromEntries(OPS.map((op) => [`request.${op}`, requestType(op)])),
  progress: envelope({ v: ref("version"), id: ref("identifier"), waiting: { enum: ["consent", "confirm", "picker"] } }),
  response_ok: object(
    { v: ref("version"), id: ref("identifier"), status: { const: "ok" }, result: { anyOf: OPS.map((op) => ref(`result.${op}`)) } },
    { effect_id: ref("identifier") },
    { maxEncodedBytes: parameters.response_max_bytes },
  ),
  response_refusal: object(
    { v: ref("version"), id: ref("identifier"), status: { enum: REFUSALS } },
    { effect_id: ref("identifier") },
    { maxEncodedBytes: parameters.response_max_bytes },
  ),
  presence: envelope({ v: ref("version"), device_id: ref("identifier"), state: { const: "background" } }),
  cancel: envelope({ v: ref("version"), id: ref("identifier") }),

  receipt_metadata: object({}, {
    op: ref("op"), source: ref("source"), status: ref("status"), drop: { enum: GATE_DROPS },
    id: ref("identifier"), effect_id: ref("identifier"), count: int(0, parameters.rows_max),
    bytes: int(0, parameters.response_max_bytes), duration_ms: int(0, 600000),
  }, { minProperties: 1 }),
};

// ------------------------------------------------------------------ decision vectors (schemas)

// Gate. `own_send_age_ms` is now minus the own-send time of the entry this phone holds for the
// request's owner event, room and assistant (null: no such entry). `expires_in_ms` is
// expires_at minus now. Both are read on the phone's own clock.
const gateFree = {
  encrypted: bool, sender_in_own_assistants: bool, sender_device_present: bool,
  shield_strict: { enum: [...SHIELD_PASS, ...SHIELD_DROP] }, parses: bool, room_proven_for_sender: bool,
  own_send_age_ms: { anyOf: [int(-SAFE, SAFE), { type: "null" }] }, nonce_matches: bool, expires_in_ms: int(-SAFE, SAFE),
  id_seen: bool, served_for_owner_event: int(0, SAFE), scene_active: bool, session_current: bool, ai_consent: bool,
  source: { enum: [...SOURCES, "none"] }, source_state: { enum: SOURCE_STATES },
};
const gateUndropped = {
  encrypted: T, sender_in_own_assistants: T, sender_device_present: T, shield_strict: { enum: SHIELD_PASS }, parses: T,
  room_proven_for_sender: T, own_send_age_ms: int(0, parameters.own_send_window_ms - 1), nonce_matches: T,
  expires_in_ms: int(1, SAFE), id_seen: F,
};
const gateAdmitted = { ...gateUndropped, served_for_owner_event: int(0, parameters.requests_per_owner_event_max - 1) };
const gateInFront = { ...gateAdmitted, scene_active: T, session_current: T };
const gateConsented = { ...gateInFront, ai_consent: T };
const gateSourced = { ...gateConsented, source: { enum: SOURCES } };
const gateCase = (facts, verdict, status) => object({
  facts: object({ ...gateFree, ...facts }), verdict: { const: verdict }, ...(status ? { status: { const: status } } : {}),
});
const gateVector = { anyOf: [
  ...[
    { encrypted: F }, { sender_in_own_assistants: F }, { sender_device_present: F }, { shield_strict: { enum: SHIELD_DROP } },
    { parses: F }, { room_proven_for_sender: F }, { own_send_age_ms: { type: "null" } },
    { own_send_age_ms: int(parameters.own_send_window_ms, SAFE) }, { own_send_age_ms: int(-SAFE, -1) },
    { nonce_matches: F }, { expires_in_ms: int(-SAFE, 0) }, { id_seen: T },
  ].map((failed) => gateCase(failed, "drop")),
  gateCase({ ...gateUndropped, served_for_owner_event: int(parameters.requests_per_owner_event_max, SAFE) }, "respond", "limit_reached"),
  gateCase({ ...gateAdmitted, scene_active: F }, "respond", "phone_not_open"),
  gateCase({ ...gateAdmitted, scene_active: T, session_current: F }, "respond", "phone_not_open"),
  gateCase({ ...gateInFront, ai_consent: F }, "respond", "source_off"),
  gateCase({ ...gateSourced, source_state: { const: "off" } }, "respond", "source_off"),
  gateCase({ ...gateSourced, source_state: { enum: ["needs_permission", "restricted"] } }, "respond", "needs_permission"),
  gateCase({ ...gateSourced, source_state: { enum: ["ready", "limited"] } }, "execute"),
  gateCase({ ...gateConsented, source: { const: "none" } }, "execute"),
] };

const cancelFree = {
  encrypted: bool, sender_in_own_assistants: bool, sender_device_present: bool,
  shield_strict: { enum: [...SHIELD_PASS, ...SHIELD_DROP] }, sender_matches_pending: bool, device_matches_pending: bool,
  parses: bool, id_matches_pending: bool,
};
const cancelCase = (facts, verdict) => object({ facts: object({ ...cancelFree, ...facts }), verdict: { const: verdict } });
const cancelVector = { anyOf: [
  cancelCase({
    encrypted: T, sender_in_own_assistants: T, sender_device_present: T, shield_strict: { enum: SHIELD_PASS },
    sender_matches_pending: T, device_matches_pending: T, parses: T, id_matches_pending: T,
  }, "cancel"),
  ...[
    { encrypted: F }, { sender_in_own_assistants: F }, { sender_device_present: F }, { shield_strict: { enum: SHIELD_DROP } },
    { sender_matches_pending: F }, { device_matches_pending: F }, { parses: F }, { id_matches_pending: F },
  ].map((failed) => cancelCase(failed, "drop")),
] };

// Ledger begin (step 1 of a write). `same_write` exists only when a record exists: the
// repeat names the same owner event, operation and canonical arguments.
const LEDGER_RECORDS = ["pending", "done", "outcome_unknown"];
const ledgerCase = (required, begin) => object({
  facts: object({ completion: bool, completions_begun_for_owner_event: int(0, SAFE), ledger_full: bool, ...required }),
  begin: { const: begin },
});
const underCap = int(0, parameters.completions_per_owner_event_max - 1);
const ledgerVector = { anyOf: [
  ledgerCase({ record: { enum: LEDGER_RECORDS }, same_write: F }, "conflict"),
  ledgerCase({ record: { const: "done" }, same_write: T }, "replay"),
  ledgerCase({ record: { enum: ["pending", "outcome_unknown"] }, same_write: T }, "outcome_unknown"),
  ledgerCase({
    record: { const: "absent" }, completion: T,
    completions_begun_for_owner_event: int(parameters.completions_per_owner_event_max, SAFE),
  }, "limit_reached"),
  ledgerCase({ record: { const: "absent" }, completion: F, ledger_full: T }, "unavailable"),
  ledgerCase({ record: { const: "absent" }, completion: T, completions_begun_for_owner_event: underCap, ledger_full: T }, "unavailable"),
  ledgerCase({ record: { const: "absent" }, completion: F, ledger_full: F }, "proceed"),
  ledgerCase({ record: { const: "absent" }, completion: T, completions_begun_for_owner_event: underCap, ledger_full: F }, "proceed"),
] };

// OD-2. The destination is what EventKit reports for the OS default calendar or list
// (or the completed reminder's list).
const DESTINATION_TYPES = ["local", "caldav", "exchange", "subscription", "birthday"];
const od2Free = {
  kind: { enum: ["create", "completion", "update", "delete"] }, live_owner_turn: bool, external_content_read_in_turn: bool,
  destination: object({ type: { enum: DESTINATION_TYPES }, subscribed: bool }),
};
const od2Case = (facts, decision, reason) => object({
  facts: object({ ...od2Free, ...facts }), decision: { const: decision }, ...(reason ? { reason: { const: reason } } : {}),
});
const od2Simple = { kind: { enum: ["create", "completion"] } };
const od2Live = { ...od2Simple, live_owner_turn: T };
const od2Clean = { ...od2Live, external_content_read_in_turn: F };
const od2Vector = { anyOf: [
  od2Case({ kind: { enum: ["update", "delete"] } }, "confirm_required", "mutation"),
  od2Case({ ...od2Simple, live_owner_turn: F }, "confirm_required", "not_live_owner_turn"),
  od2Case({ ...od2Live, external_content_read_in_turn: T }, "confirm_required", "external_content"),
  od2Case({ ...od2Clean, destination: object({ type: { enum: DESTINATION_TYPES.filter((type) => type !== "local") }, subscribed: bool }) },
    "confirm_required", "destination_unverified"),
  od2Case({ ...od2Clean, destination: object({ type: { enum: DESTINATION_TYPES }, subscribed: T }) }, "confirm_required", "destination_unverified"),
  od2Case({ ...od2Clean, destination: object({ type: { const: "local" }, subscribed: F }) }, "auto_save"),
] };

// Platform attestation of a phone-sent event. `attested_device_id` is the device the
// platform's crypto store holds for (sender, sender_key) (null: none). `expected_device_id`
// is `content.device_id` for origin and presence, and the device the pending request was
// sent to for progress and response.
const attestationFree = {
  event: { enum: PHONE_EVENTS }, olm_decrypted: bool, sender_is_owner: bool,
  attested_device_id: { anyOf: [ref("identifier"), { type: "null" }] }, expected_device_id: ref("identifier"),
  pending_request: { enum: ["not_applicable", "known", "unknown"] },
};
const HINTS = ["io.atum.origin", "io.atum.device.presence"];
const REPLIES = ["io.atum.device.progress", "io.atum.device.response"];
const attestationCase = (facts, verdict, reason) => object({
  facts: object({ ...attestationFree, ...facts }), verdict: { const: verdict }, ...(reason ? { reason: { const: reason } } : {}),
});
const attested = { olm_decrypted: T, sender_is_owner: T, attested_device_id: ref("identifier") };
const attestationVector = { anyOf: [
  attestationCase({ ...attested, event: { enum: HINTS }, pending_request: { const: "not_applicable" } }, "accept"),
  attestationCase({ ...attested, event: { enum: REPLIES }, pending_request: { const: "known" } }, "accept"),
  attestationCase({ olm_decrypted: F }, "drop", "cleartext"),
  attestationCase({ olm_decrypted: T, sender_is_owner: F }, "drop", "not_owner"),
  attestationCase({ olm_decrypted: T, sender_is_owner: T, attested_device_id: { type: "null" } }, "drop", "unknown_device"),
  attestationCase(attested, "drop", "device_mismatch"),
  attestationCase({ ...attested, event: { enum: REPLIES }, pending_request: { const: "unknown" } }, "drop", "no_pending_request"),
] };

// Calendar window. `span_ms` is end minus start.
const spanCase = (op, span, parses) => object({
  op: { const: op }, start: ref("instant"), end: ref("instant"), span_ms: span, parses: { const: parses },
});
const spanVector = { anyOf: [
  spanCase("calendar.events", int(1, parameters.calendar_span_max_ms), true),
  spanCase("calendar.events", int(-SAFE, 0), false),
  spanCase("calendar.events", int(parameters.calendar_span_max_ms + 1, SAFE), false),
  spanCase("calendar.create", int(0, parameters.calendar_span_max_ms), true),
  spanCase("calendar.create", int(-SAFE, -1), false),
  spanCase("calendar.create", int(parameters.calendar_span_max_ms + 1, SAFE), false),
] };

// Recheck before release. Read on the phone after the device work and before the response is
// sent (`holding: "result"`), and for a write after any prompt and immediately before the
// save (`holding: "save"`). Same facts and statuses as gate check 8's consent, switch and grant.
const releaseFree = {
  holding: { enum: ["result", "save"] }, ai_consent: bool, source: { enum: [...SOURCES, "none"] }, source_state: { enum: SOURCE_STATES },
};
const releaseCase = (facts, verdict, status) => object({
  facts: object({ ...releaseFree, ...facts }), verdict: { const: verdict }, ...(status ? { status: { const: status } } : {}),
});
const releaseSourced = { ai_consent: T, source: { enum: SOURCES } };
const releaseVector = { anyOf: [
  releaseCase({ ai_consent: F }, "refuse", "source_off"),
  releaseCase({ ...releaseSourced, source_state: { const: "off" } }, "refuse", "source_off"),
  releaseCase({ ...releaseSourced, source_state: { enum: ["needs_permission", "restricted"] } }, "refuse", "needs_permission"),
  releaseCase({ ...releaseSourced, source_state: { enum: ["ready", "limited"] } }, "proceed"),
  releaseCase({ ai_consent: T, source: { const: "none" }, holding: { const: "result" } }, "proceed"),
] };

// What the platform's tool call reports. `dispatched`: at least one request left for the
// phone. `stopped`: Stop arrived before a response was accepted. `phone_status`: the status
// of the response the waiter accepted before it ended (null: none).
const outcomeCase = (facts, status) => object({
  facts: object({
    kind: { enum: ["read", "write"] }, dispatched: bool, stopped: bool, phone_status: { anyOf: [ref("status"), { type: "null" }] }, ...facts,
  }),
  status: { const: status },
});
const silent = { dispatched: T, phone_status: { type: "null" } };
const waiterOutcomeVector = { anyOf: [
  outcomeCase({ dispatched: F, stopped: F, phone_status: { type: "null" } }, "phone_not_open"),
  outcomeCase({ dispatched: F, stopped: T, phone_status: { type: "null" } }, "cancelled"),
  ...STATUSES.map((status) => outcomeCase({ dispatched: T, phone_status: { const: status } }, status)),
  outcomeCase({ ...silent, stopped: F, kind: { const: "read" } }, "unavailable"),
  outcomeCase({ ...silent, stopped: F, kind: { const: "write" } }, "outcome_unknown"),
  outcomeCase({ ...silent, stopped: T, kind: { const: "read" } }, "cancelled"),
  outcomeCase({ ...silent, stopped: T, kind: { const: "write" } }, "outcome_unknown"),
] };

// A refusal never denies a recorded write. `gate_status` is what gate checks 7 and 8 would
// answer for this request. `record` is the ledger's state for the request's effect_id, and
// `same_write` (present only when a record exists) says the request repeats that record's
// owner event, operation and arguments. A read has no record.
const GATE_REFUSALS = ["limit_reached", "unavailable", "phone_not_open", "source_off", "needs_permission"];
const recordedCase = (facts, status) => object({ facts: object(facts), status: { const: status } });
const recordedWriteVector = { anyOf: [
  ...GATE_REFUSALS.flatMap((status) => [
    recordedCase({ gate_status: { const: status }, kind: { enum: ["read", "write"] }, record: { const: "absent" } }, status),
    recordedCase({ gate_status: { const: status }, kind: { const: "write" }, record: { enum: LEDGER_RECORDS }, same_write: F }, status),
  ]),
  recordedCase({ gate_status: { enum: GATE_REFUSALS }, kind: { const: "write" }, record: { enum: LEDGER_RECORDS }, same_write: T }, "outcome_unknown"),
] };

// Which request ids Stop cancels. `answered`: a response was already accepted.
const stopCancelCase = (facts, cancel) => object({ facts: object(facts), cancel: { const: cancel } });
const stopCancelVector = { anyOf: [
  stopCancelCase({ dispatched: F, retransmitted: F, answered: F }, "none"),
  stopCancelCase({ dispatched: T, retransmitted: bool, answered: T }, "none"),
  stopCancelCase({ dispatched: T, retransmitted: F, answered: F }, "original"),
  stopCancelCase({ dispatched: T, retransmitted: T, answered: F }, "original_and_retransmit"),
] };

// ------------------------------------------------------------------ reference decisions

const gateReference = (f) => {
  const drop = { verdict: "drop" };
  const respond = (status) => ({ verdict: "respond", status });
  if (!f.encrypted || !f.sender_in_own_assistants) return drop;                                  // 1, 2
  if (!f.sender_device_present || SHIELD_DROP.includes(f.shield_strict)) return drop;            // 3
  if (!f.parses) return drop;                                                                    // 9
  if (!f.room_proven_for_sender) return drop;                                                    // 4
  const age = f.own_send_age_ms;
  if (age === null || age < 0 || age >= parameters.own_send_window_ms || !f.nonce_matches) return drop; // 5
  if (f.expires_in_ms <= 0) return drop;                                                         // 6
  if (f.id_seen) return drop;                                                                    // 7
  if (f.served_for_owner_event >= parameters.requests_per_owner_event_max) return respond("limit_reached");
  if (!f.scene_active || !f.session_current) return respond("phone_not_open");                   // 8
  if (!f.ai_consent) return respond("source_off");
  if (f.source !== "none") {
    if (f.source_state === "off") return respond("source_off");
    if (f.source_state === "needs_permission" || f.source_state === "restricted") return respond("needs_permission");
  }
  return { verdict: "execute" };
};
const cancelReference = (f) => ({
  verdict: f.encrypted && f.sender_in_own_assistants && f.sender_device_present && !SHIELD_DROP.includes(f.shield_strict)
    && f.sender_matches_pending && f.device_matches_pending && f.parses && f.id_matches_pending ? "cancel" : "drop",
});
const ledgerReference = (f) => {
  if (f.record !== "absent") {
    if (!f.same_write) return { begin: "conflict" };
    return { begin: f.record === "done" ? "replay" : "outcome_unknown" };
  }
  if (f.completion && f.completions_begun_for_owner_event >= parameters.completions_per_owner_event_max) return { begin: "limit_reached" };
  return { begin: f.ledger_full ? "unavailable" : "proceed" };
};
const od2Reference = (f) => {
  const confirm = (reason) => ({ decision: "confirm_required", reason });
  if (f.kind === "update" || f.kind === "delete") return confirm("mutation");
  if (!f.live_owner_turn) return confirm("not_live_owner_turn");
  if (f.external_content_read_in_turn) return confirm("external_content");
  if (!(f.destination.type === "local" && !f.destination.subscribed)) return confirm("destination_unverified");
  return { decision: "auto_save" };
};
const attestationReference = (f) => {
  const drop = (reason) => ({ verdict: "drop", reason });
  if (!f.olm_decrypted) return drop("cleartext");
  if (!f.sender_is_owner) return drop("not_owner");
  if (f.attested_device_id === null) return drop("unknown_device");
  if (f.attested_device_id !== f.expected_device_id) return drop("device_mismatch");
  if (REPLIES.includes(f.event) && f.pending_request !== "known") return drop("no_pending_request");
  return { verdict: "accept" };
};
const releaseReference = (f) => {
  const refuse = (status) => ({ verdict: "refuse", status });
  if (!f.ai_consent) return refuse("source_off");
  if (f.source !== "none") {
    if (f.source_state === "off") return refuse("source_off");
    if (f.source_state === "needs_permission" || f.source_state === "restricted") return refuse("needs_permission");
  }
  return { verdict: "proceed" };
};
const waiterOutcomeReference = (f) => {
  if (!f.dispatched) return { status: f.stopped ? "cancelled" : "phone_not_open" };
  if (f.phone_status !== null) return { status: f.phone_status };
  if (f.kind === "write") return { status: "outcome_unknown" };
  return { status: f.stopped ? "cancelled" : "unavailable" };
};
const recordedWriteReference = (f) => ({
  status: f.kind === "write" && f.record !== "absent" && f.same_write ? "outcome_unknown" : f.gate_status,
});
const stopCancelReference = (f) => {
  if (!f.dispatched || f.answered) return { cancel: "none" };
  return { cancel: f.retransmitted ? "original_and_retransmit" : "original" };
};
const spanReference = (v) => {
  const span = Date.parse(v.end) - Date.parse(v.start);
  const floor = v.op === "calendar.events" ? 1 : 0;
  return { span_ms: span, parses: span >= floor && span <= parameters.calendar_span_max_ms };
};

// ------------------------------------------------------------------ fixture values
// Every string below is invented. Titles, names, numbers and queries double as canaries:
// a log or receipt test greps for them and must find none.

const ROOM = "!hN4wQpZrT8sLm2VxYc:atum.example";
const OWNER_EVENT = "$b7Qm1xT9cVe2LkR8sWz4YpA6nUdJ3hGfO5iKtBr0EwM";
const PHONE = "PHONEDEVICEA";
const OTHER_PHONE = "PHONEDEVICEB";
const NONCE = "5f1c0e9a7b3d2c4e6f8091a2b3c4d5e6f708192a3b4c5d6e7f8091a2b3c4d5e6";
const OWN_SEND_MS = Date.parse("2026-12-11T09:00:05.000+07:00");
const EXPIRES_AT = OWN_SEND_MS + 120000;

const origin = (apple, extra = {}) => ({
  v: 1, room_id: ROOM, event_id: OWNER_EVENT, device_id: PHONE, nonce: NONCE, apple_capable: true, apple, fg: true, ...extra,
});
const request = (id, op, args, effectId) => ({
  v: 1, id, ...(effectId ? { effect_id: effectId } : {}), op, args,
  room_id: ROOM, owner_event_id: OWNER_EVENT, nonce: NONCE, expires_at: EXPIRES_AT,
});
const response = (from, status, result) => ({
  v: 1, id: from.id, ...(from.effect_id ? { effect_id: from.effect_id } : {}), status, ...(result ? { result } : {}),
});

const personal = { name: "On My iPhone", verified_personal: true };
const icloud = { name: "Home", verified_personal: false };

const args = {
  "calendar.events": { start: "2026-12-12T00:00:00+07:00", end: "2026-12-13T00:00:00+07:00", limit: 20 },
  "calendar.create": {
    title: "Dentist check-up", start: "2026-12-15T14:00:00+07:00", end: "2026-12-15T14:45:00+07:00", all_day: false,
    location: "22 Ly Thuong Kiet", notes: "Bring the insurance card.", external_content_read_in_turn: false,
  },
  "reminders.list": { scope: "due", days: 7, limit: 20 },
  "reminders.create": { title: "Call the bank about the card", due: "2026-12-12T09:00:00+07:00", external_content_read_in_turn: false },
  "reminders.complete": { id: "A3C5E7F9-1B2D-4F60-8A9C-0E1D2C3B4A59", external_content_read_in_turn: false },
  "contacts.search": { query: "Linh", limit: 5 },
  status: {},
};
const results = {
  "calendar.events": {
    events: [
      {
        id: "6B1F0D2C-58A3-4E71-9C0A-3D2E1F4A5B6C:9E8D7C6B-5A49-4382-B1C0-D9E8F7A6B5C4",
        title: "Họp nhóm thiết kế", start: "2026-12-12T09:30:00+07:00", end: "2026-12-12T10:30:00+07:00", all_day: false,
        calendar: "Công việc", location: "Phòng họp 3, tầng 12", notes: "Mang bản in sơ đồ luồng đăng ký.",
      },
      {
        id: "0D9C8B7A-6F5E-4D3C-2B1A-0F9E8D7C6B5A:1A2B3C4D-5E6F-4071-8293-A4B5C6D7E8F9",
        title: "Sinh nhật Mai", start: "2026-12-12T00:00:00+07:00", end: "2026-12-12T23:59:59+07:00", all_day: true,
        calendar: "Gia đình",
      },
    ],
    more: false,
  },
  "calendar.create": {
    id: "4C3B2A19-0F8E-4D7C-B6A5-94837261F0E1:5D6E7F80-91A2-4B3C-8D4E-5F60718293A4",
    saved: {
      title: "Dentist check-up", start: "2026-12-15T07:00:00Z", end: "2026-12-15T07:45:00Z", all_day: false,
      location: "22 Ly Thuong Kiet", notes: "Bring the insurance card.",
    },
    destination: personal, confirmed: false,
  },
  "reminders.list": {
    reminders: [
      {
        id: "A3C5E7F9-1B2D-4F60-8A9C-0E1D2C3B4A59", title: "Buy jasmine rice", list: "Groceries",
        due: "2026-12-11T18:00:00+07:00", notes: "The five-kilo bag.",
      },
      { id: "B4D6F801-2C3E-4071-9BAD-1F2E3D4C5B6A", title: "Gia hạn hộ chiếu", list: "Giấy tờ", due: "2026-12-14" },
      { id: "C5E70912-3D4F-4182-ACBE-203F4E5D6C7B", title: "Water the fig tree", list: "Home" },
    ],
    more: true,
  },
  "reminders.create": {
    id: "D6F81A23-4E50-4293-BDCF-31405F6E7D8C",
    saved: { title: "Call the bank about the card", due: "2026-12-12T02:00:00Z" },
    destination: { name: "Reminders", verified_personal: false }, confirmed: true,
  },
  "reminders.complete": {
    id: "A3C5E7F9-1B2D-4F60-8A9C-0E1D2C3B4A59", title: "Buy jasmine rice", destination: { name: "Groceries", verified_personal: false },
    confirmed: true,
  },
  "contacts.search": {
    contacts: [{
      name: "Linh Tran", organization: "Lotus Lane Studio",
      phones: [{ label: "mobile", value: "+1 202 555 0143" }], emails: [{ label: "work", value: "linh.tran@lotus-lane.example" }],
    }],
    picked: false,
  },
  status: { calendar: "ready", reminders: "off", contacts: "limited" },
};
const requests = {
  "calendar.events": request("2f6d1c1e-7a41-4c1b-9f0e-5b2a8d3c4e01", "calendar.events", args["calendar.events"], "9a0b1c2d-3e4f-4a5b-8c6d-7e8f9a0b1c01"),
  "calendar.create": request("2f6d1c1e-7a41-4c1b-9f0e-5b2a8d3c4e02", "calendar.create", args["calendar.create"], "9a0b1c2d-3e4f-4a5b-8c6d-7e8f9a0b1c02"),
  "reminders.list": request("2f6d1c1e-7a41-4c1b-9f0e-5b2a8d3c4e03", "reminders.list", args["reminders.list"], "9a0b1c2d-3e4f-4a5b-8c6d-7e8f9a0b1c03"),
  "reminders.create": request("2f6d1c1e-7a41-4c1b-9f0e-5b2a8d3c4e04", "reminders.create", args["reminders.create"], "9a0b1c2d-3e4f-4a5b-8c6d-7e8f9a0b1c04"),
  "reminders.complete": request("2f6d1c1e-7a41-4c1b-9f0e-5b2a8d3c4e05", "reminders.complete", args["reminders.complete"], "9a0b1c2d-3e4f-4a5b-8c6d-7e8f9a0b1c05"),
  "contacts.search": request("2f6d1c1e-7a41-4c1b-9f0e-5b2a8d3c4e06", "contacts.search", args["contacts.search"]),
  status: request("2f6d1c1e-7a41-4c1b-9f0e-5b2a8d3c4e07", "status", args.status),
};
const retransmit = { ...requests["reminders.create"], id: "2f6d1c1e-7a41-4c1b-9f0e-5b2a8d3c4e14" };

const oversizeRow = (index) => ({
  id: `EVENT-${String(index).padStart(2, "0")}`, title: "Ghi chú dài", start: "2026-12-12T09:30:00+07:00",
  end: "2026-12-12T10:30:00+07:00", all_day: false, calendar: "Công việc", notes: "ệ".repeat(500),
});
const oversize = response(requests["calendar.events"], "ok", {
  events: Array.from({ length: parameters.rows_max }, (_, index) => oversizeRow(index + 1)), more: false,
});

const gateFacts = (overrides = {}) => ({
  encrypted: true, sender_in_own_assistants: true, sender_device_present: true, shield_strict: "none", parses: true,
  room_proven_for_sender: true, own_send_age_ms: 4200, nonce_matches: true, expires_in_ms: 115800, id_seen: false,
  served_for_owner_event: 0, scene_active: true, session_current: true, ai_consent: true, source: "calendar",
  source_state: "ready", ...overrides,
});
const cancelFacts = (overrides = {}) => ({
  encrypted: true, sender_in_own_assistants: true, sender_device_present: true, shield_strict: "none",
  sender_matches_pending: true, device_matches_pending: true, parses: true, id_matches_pending: true, ...overrides,
});
const ledgerFacts = (overrides = {}) => ({
  record: "absent", completion: false, completions_begun_for_owner_event: 0, ledger_full: false, ...overrides,
});
const od2Facts = (overrides = {}) => ({
  kind: "create", live_owner_turn: true, external_content_read_in_turn: false, destination: { type: "local", subscribed: false },
  ...overrides,
});
const attestationFacts = (overrides = {}) => ({
  event: "io.atum.origin", olm_decrypted: true, sender_is_owner: true, attested_device_id: PHONE, expected_device_id: PHONE,
  pending_request: "not_applicable", ...overrides,
});
const releaseFacts = (overrides = {}) => ({ holding: "result", ai_consent: true, source: "calendar", source_state: "ready", ...overrides });
const outcomeFacts = (overrides = {}) => ({ kind: "write", dispatched: true, stopped: false, phone_status: null, ...overrides });
const recordedFacts = (overrides = {}) => ({ gate_status: "source_off", kind: "write", record: "done", same_write: true, ...overrides });
const stopFacts = (overrides = {}) => ({ dispatched: true, retransmitted: false, answered: false, ...overrides });
const span = (op, start, end) => ({ op, start, end });

// ------------------------------------------------------------------ fixtures

const fixtures = [];
const accept = (name, message, body) => fixtures.push({ file: `fixtures/${name}.json`, message, expect: "accept", body });
const reject = (name, message, violation, body) =>
  fixtures.push({ file: `fixtures/${name}.reject.json`, message, expect: "reject", violation, body });
const sequence = (name, machine, steps) =>
  fixtures.push({ file: `fixtures/${name}.json`, machine, expect: "accept", body: { steps: steps.map(([from, to, event]) => ({ from, to, event })) } });
const illegal = (name, machine, steps) => fixtures.push({
  file: `fixtures/${name}.reject.json`, machine, expect: "reject", violation: "transition",
  body: { steps: steps.map(([from, to, event]) => ({ from, to, event })) },
});
const without = (value, ...keys) => Object.fromEntries(Object.entries(value).filter(([key]) => !keys.includes(key)));

// io.atum.origin
accept("origin.all-sources", "io.atum.origin", origin(SOURCES));
accept("origin.calendar-only", "io.atum.origin", origin(["calendar"]));
accept("origin.no-sources", "io.atum.origin", origin([]));
accept("origin.not-foreground", "io.atum.origin", origin(["calendar"], { fg: false }));
reject("origin.duplicate-source", "io.atum.origin", "unique", origin(["calendar", "calendar"]));
reject("origin.notes-source", "io.atum.origin", "enum", origin(["calendar", "notes"]));
reject("origin.not-capable", "io.atum.origin", "const", origin([], { apple_capable: false }));
reject("origin.missing-nonce", "io.atum.origin", "missing", without(origin(SOURCES), "nonce"));
reject("origin.carries-data", "io.atum.origin", "unknown_field", origin(SOURCES, { query: "Linh" }));
reject("origin.names-sender", "io.atum.origin", "forbidden_field", origin(SOURCES, { user_id: "@owner:atum.example" }));

// io.atum.device.request and args.<op>
for (const op of OPS) {
  accept(`request.${op}`, "io.atum.device.request", requests[op]);
  accept(`args.${op}`, `args.${op}`, args[op]);
}
accept("request.reminders.create.retransmit", "io.atum.device.request", retransmit);
accept("request.calendar.events.no-effect-id", "io.atum.device.request", without(requests["calendar.events"], "effect_id"));
reject("request.notes.search", "io.atum.device.request", "variant", request("2f6d1c1e-7a41-4c1b-9f0e-5b2a8d3c4e21", "notes.search", { query: "passport", limit: 5 }));
reject("request.calendar.update", "io.atum.device.request", "variant", request(
  "2f6d1c1e-7a41-4c1b-9f0e-5b2a8d3c4e22", "calendar.update",
  { id: results["calendar.create"].id, title: "Dentist check-up (moved)", external_content_read_in_turn: false },
  "9a0b1c2d-3e4f-4a5b-8c6d-7e8f9a0b1c22",
));
reject("request.calendar.delete", "io.atum.device.request", "variant", request(
  "2f6d1c1e-7a41-4c1b-9f0e-5b2a8d3c4e23", "calendar.delete",
  { id: results["calendar.create"].id, external_content_read_in_turn: false }, "9a0b1c2d-3e4f-4a5b-8c6d-7e8f9a0b1c23",
));
reject("request.write-without-effect-id", "io.atum.device.request", "variant", without(requests["reminders.create"], "effect_id"));
reject("request.write-without-external-flag", "io.atum.device.request", "variant", {
  ...requests["calendar.create"], args: without(args["calendar.create"], "external_content_read_in_turn"),
});
reject("request.version-2", "io.atum.device.request", "variant", { ...requests.status, v: 2 });
reject("request.unknown-key", "io.atum.device.request", "variant", { ...requests.status, device_id: PHONE });
reject("request.expires-at-string", "io.atum.device.request", "variant", { ...requests.status, expires_at: "2026-12-11T09:02:05+07:00" });
reject("request.attendees", "io.atum.device.request", "forbidden_field", {
  ...requests["calendar.create"], args: { ...args["calendar.create"], attendees: ["linh.tran@lotus-lane.example"] },
});
reject("request.names-destination", "io.atum.device.request", "variant", {
  ...requests["reminders.create"], args: { ...args["reminders.create"], list: "Shared family list" },
});
reject("request.oversize", "io.atum.device.request", "variant", {
  ...requests["calendar.create"], args: { ...args["calendar.create"], notes: "ệ".repeat(2000) },
});

accept("args.calendar.events.default-limit", "args.calendar.events", without(args["calendar.events"], "limit"));
accept("args.calendar.events.milliseconds", "args.calendar.events", { start: "2026-12-12T00:00:00.000Z", end: "2026-12-12T23:59:59.999Z" });
reject("args.calendar.events.limit-51", "args.calendar.events", "bound", { ...args["calendar.events"], limit: 51 });
reject("args.calendar.events.limit-0", "args.calendar.events", "bound", { ...args["calendar.events"], limit: 0 });
reject("args.calendar.events.limit-string", "args.calendar.events", "type", { ...args["calendar.events"], limit: "20" });
reject("args.calendar.events.no-offset", "args.calendar.events", "pattern", { ...args["calendar.events"], start: "2026-12-12T00:00:00" });
reject("args.calendar.events.missing-end", "args.calendar.events", "missing", without(args["calendar.events"], "end"));
reject("args.calendar.events.query", "args.calendar.events", "unknown_field", { ...args["calendar.events"], query: "dentist" });

accept("args.calendar.create.minimal", "args.calendar.create", {
  title: "Lunch with Minh", start: "2026-12-16T12:00:00+07:00", end: "2026-12-16T13:00:00+07:00", external_content_read_in_turn: true,
});
accept("args.calendar.create.all-day", "args.calendar.create", {
  title: "Team offsite", start: "2026-12-18T00:00:00+07:00", end: "2026-12-18T23:59:59+07:00", all_day: true,
  external_content_read_in_turn: false,
});
reject("args.calendar.create.attendees", "args.calendar.create", "forbidden_field", { ...args["calendar.create"], attendees: ["linh.tran@lotus-lane.example"] });
reject("args.calendar.create.names-calendar", "args.calendar.create", "unknown_field", { ...args["calendar.create"], calendar: "Work" });
reject("args.calendar.create.missing-external-flag", "args.calendar.create", "missing", without(args["calendar.create"], "external_content_read_in_turn"));
reject("args.calendar.create.external-flag-string", "args.calendar.create", "type", { ...args["calendar.create"], external_content_read_in_turn: "false" });
reject("args.calendar.create.empty-title", "args.calendar.create", "bound", { ...args["calendar.create"], title: "" });
reject("args.calendar.create.title-201", "args.calendar.create", "bound", { ...args["calendar.create"], title: "t".repeat(201) });
reject("args.calendar.create.notes-2001", "args.calendar.create", "bound", { ...args["calendar.create"], notes: "n".repeat(2001) });
reject("args.calendar.create.date-only-start", "args.calendar.create", "pattern", { ...args["calendar.create"], start: "2026-12-15" });

accept("args.reminders.list.open", "args.reminders.list", { scope: "open" });
reject("args.reminders.list.completed-scope", "args.reminders.list", "enum", { scope: "completed" });
reject("args.reminders.list.days-31", "args.reminders.list", "bound", { scope: "due", days: 31 });
reject("args.reminders.list.days-0", "args.reminders.list", "bound", { scope: "due", days: 0 });

accept("args.reminders.create.minimal", "args.reminders.create", { title: "Water the fig tree", external_content_read_in_turn: false });
accept("args.reminders.create.date-only-repeat", "args.reminders.create", {
  title: "Pay the electricity bill", due: "2026-12-20", notes: "Customer code 0042.", repeat: "monthly", external_content_read_in_turn: true,
});
reject("args.reminders.create.hourly-repeat", "args.reminders.create", "enum", { ...args["reminders.create"], repeat: "hourly" });
reject("args.reminders.create.due-in-words", "args.reminders.create", "variant", { ...args["reminders.create"], due: "tomorrow at nine" });
reject("args.reminders.create.missing-external-flag", "args.reminders.create", "missing", without(args["reminders.create"], "external_content_read_in_turn"));
reject("args.reminders.create.names-list", "args.reminders.create", "unknown_field", { ...args["reminders.create"], list: "Shared family list" });

reject("args.reminders.complete.many-ids", "args.reminders.complete", "unknown_field", {
  ids: ["A3C5E7F9-1B2D-4F60-8A9C-0E1D2C3B4A59", "B4D6F801-2C3E-4071-9BAD-1F2E3D4C5B6A"], external_content_read_in_turn: false,
});
reject("args.reminders.complete.id-array", "args.reminders.complete", "type", {
  id: ["A3C5E7F9-1B2D-4F60-8A9C-0E1D2C3B4A59"], external_content_read_in_turn: false,
});
reject("args.reminders.complete.missing-external-flag", "args.reminders.complete", "missing", { id: args["reminders.complete"].id });

accept("args.contacts.search.default-limit", "args.contacts.search", { query: "Dr An" });
reject("args.contacts.search.query-1", "args.contacts.search", "bound", { query: "L" });
reject("args.contacts.search.query-81", "args.contacts.search", "bound", { query: "q".repeat(81) });
reject("args.contacts.search.limit-11", "args.contacts.search", "bound", { query: "Linh", limit: 11 });
reject("args.contacts.search.asks-for-notes", "args.contacts.search", "unknown_field", { query: "Linh", fields: ["notes"] });

reject("args.status.names-source", "args.status", "unknown_field", { source: "calendar" });

// io.atum.device.progress
for (const waiting of ["consent", "confirm", "picker"]) {
  accept(`progress.${waiting}`, "io.atum.device.progress", { v: 1, id: requests["reminders.create"].id, waiting });
}
reject("progress.unknown-waiting", "io.atum.device.progress", "enum", { v: 1, id: requests["reminders.create"].id, waiting: "typing" });
reject("progress.carries-result", "io.atum.device.progress", "unknown_field", { v: 1, id: requests.status.id, waiting: "consent", result: results.status });
reject("progress.missing-id", "io.atum.device.progress", "missing", { v: 1, waiting: "confirm" });
reject("progress.echoes-nonce", "io.atum.device.progress", "forbidden_field", { v: 1, id: requests["reminders.create"].id, waiting: "confirm", nonce: NONCE });

// io.atum.device.response and result.<op>
for (const op of OPS) {
  accept(`response.ok.${op}`, "io.atum.device.response", response(requests[op], "ok", results[op]));
  accept(`result.${op}`, `result.${op}`, results[op]);
}
const refusalFrom = {
  source_off: "calendar.events", needs_permission: "contacts.search", phone_not_open: "reminders.list",
  outcome_unknown: "reminders.create", cancelled: "calendar.create", confirm_required: "calendar.create",
  limit_reached: "reminders.complete", unavailable: "calendar.events", conflict: "reminders.create",
};
for (const status of REFUSALS) {
  accept(`response.${status}`, "io.atum.device.response", response(requests[refusalFrom[status]], status));
}
accept("response.unavailable.oversize", "io.atum.device.response", response(requests["calendar.events"], "unavailable"));
accept("response.outcome_unknown.retransmit", "io.atum.device.response", response(retransmit, "outcome_unknown"));
reject("response.oversize", "io.atum.device.response", "variant", oversize);
reject("response.unknown-status", "io.atum.device.response", "variant", response(requests["calendar.events"], "timeout"));
reject("response.result-with-refusal", "io.atum.device.response", "variant", response(requests["calendar.create"], "cancelled", results["calendar.create"]));
reject("response.ok-without-result", "io.atum.device.response", "variant", response(requests.status, "ok"));
reject("response.auto-save-unverified", "io.atum.device.response", "invariant",
  response(requests["calendar.create"], "ok", { ...results["calendar.create"], destination: icloud, confirmed: false }));
reject("response.echoes-nonce", "io.atum.device.response", "forbidden_field", { ...response(requests.status, "ok", results.status), nonce: NONCE });
reject("response.two-contacts", "io.atum.device.response", "variant", response(requests["contacts.search"], "ok", {
  contacts: [results["contacts.search"].contacts[0], { name: "Linh Pham", phones: [{ value: "+1 202 555 0178" }], emails: [] }], picked: false,
}));
reject("response.unselected-phone", "io.atum.device.response", "variant", response(requests["contacts.search"], "ok", {
  contacts: [{ name: "Linh Tran", phones: [{ label: "mobile", value: "+1 202 555 0143" }, { label: "home", value: "+1 202 555 0164" }], emails: [] }],
  picked: true,
}));

accept("result.calendar.events.empty", "result.calendar.events", { events: [], more: false });
reject("result.calendar.events.51-rows", "result.calendar.events", "bound", {
  events: Array.from({ length: 51 }, (_, index) => without(oversizeRow(index + 1), "notes")), more: true,
});
reject("result.calendar.events.attendees", "result.calendar.events", "forbidden_field", {
  events: [{ ...results["calendar.events"].events[0], attendees: ["linh.tran@lotus-lane.example"] }], more: false,
});
reject("result.calendar.events.notes-501", "result.calendar.events", "bound", {
  events: [{ ...results["calendar.events"].events[0], notes: "n".repeat(501) }], more: false,
});
reject("result.calendar.events.missing-more", "result.calendar.events", "missing", { events: [] });

accept("result.calendar.create.confirmed", "result.calendar.create", { ...results["calendar.create"], destination: icloud, confirmed: true });
reject("result.calendar.create.auto-save-unverified", "result.calendar.create", "invariant", { ...results["calendar.create"], destination: icloud, confirmed: false });
reject("result.calendar.create.missing-destination", "result.calendar.create", "missing", without(results["calendar.create"], "destination"));

accept("result.reminders.list.empty", "result.reminders.list", { reminders: [], more: false });
reject("result.reminders.list.51-rows", "result.reminders.list", "bound", {
  reminders: Array.from({ length: 51 }, (_, index) => ({ id: `REMINDER-${index + 1}`, title: "Buy jasmine rice", list: "Groceries" })), more: true,
});

accept("result.reminders.create.auto-saved", "result.reminders.create", {
  id: "E7091B34-5F61-43A4-8EDF-4251607F8E9D", saved: { title: "Pay the electricity bill", due: "2026-12-20", notes: "Customer code 0042.", repeat: "monthly" },
  destination: personal, confirmed: false,
});
reject("result.reminders.create.auto-save-unverified", "result.reminders.create", "invariant", { ...results["reminders.create"], confirmed: false });

accept("result.reminders.complete.auto-saved", "result.reminders.complete", { ...results["reminders.complete"], destination: personal, confirmed: false });
reject("result.reminders.complete.auto-save-unverified", "result.reminders.complete", "invariant", { ...results["reminders.complete"], confirmed: false });

const linh = results["contacts.search"].contacts[0];
const mobile = { label: "mobile", value: "+1 202 555 0143" };
const home = { label: "home", value: "+1 202 555 0164" };
accept("result.contacts.search.no-match", "result.contacts.search", { contacts: [], picked: false });
accept("result.contacts.search.no-values", "result.contacts.search", {
  contacts: [{ name: "An Nguyen", phones: [], emails: [] }], picked: false,
});
accept("result.contacts.search.picked-phone", "result.contacts.search", {
  contacts: [{ name: "Linh Tran", organization: "Lotus Lane Studio", phones: [mobile], emails: [] }], picked: true,
});
accept("result.contacts.search.picked-email", "result.contacts.search", {
  contacts: [{ name: "Linh Pham", phones: [], emails: [{ label: "home", value: "linh.pham@riverside.example" }] }], picked: true,
});
reject("result.contacts.search.two-contacts", "result.contacts.search", "variant", {
  contacts: [linh, { name: "Linh Pham", phones: [{ value: "+1 202 555 0178" }], emails: [] }], picked: false,
});
reject("result.contacts.search.two-phones-unpicked", "result.contacts.search", "variant", {
  contacts: [{ name: "Linh Tran", phones: [mobile, home], emails: [] }], picked: false,
});
reject("result.contacts.search.picked-with-unselected-phone", "result.contacts.search", "variant", {
  contacts: [{ name: "Linh Tran", phones: [mobile, home], emails: [] }], picked: true,
});
reject("result.contacts.search.picked-with-unselected-email", "result.contacts.search", "variant", {
  contacts: [{ ...linh }], picked: true,
});
reject("result.contacts.search.two-emails-unpicked", "result.contacts.search", "variant", {
  contacts: [{ name: "Linh Tran", phones: [], emails: [{ value: "linh.tran@lotus-lane.example" }, { value: "linh@riverside.example" }] }], picked: false,
});
reject("result.contacts.search.picked-without-contact", "result.contacts.search", "variant", { contacts: [], picked: true });
reject("result.contacts.search.missing-picked", "result.contacts.search", "variant", { contacts: [linh] });
reject("result.contacts.search.notes", "result.contacts.search", "variant", {
  contacts: [{ ...linh, notes: "Gate code 4471." }], picked: false,
});
reject("result.contacts.search.note-key", "result.contacts.search", "forbidden_field", {
  contacts: [{ ...linh, note: "Gate code 4471." }], picked: false,
});
reject("result.contacts.search.birthday", "result.contacts.search", "forbidden_field", {
  contacts: [{ ...linh, birthday: "1990-04-02" }], picked: false,
});

reject("result.status.calendar-limited", "result.status", "enum", { ...results.status, calendar: "limited" });
reject("result.status.notes-source", "result.status", "unknown_field", { ...results.status, notes: "off" });

// io.atum.device.presence and io.atum.device.cancel
accept("presence.background", "io.atum.device.presence", { v: 1, device_id: PHONE, state: "background" });
reject("presence.foreground", "io.atum.device.presence", "const", { v: 1, device_id: PHONE, state: "foreground" });
reject("presence.missing-device", "io.atum.device.presence", "missing", { v: 1, state: "background" });
reject("presence.carries-nonce", "io.atum.device.presence", "forbidden_field", { v: 1, device_id: PHONE, state: "background", nonce: NONCE });
accept("cancel", "io.atum.device.cancel", { v: 1, id: requests["reminders.create"].id });
accept("cancel.retransmit", "io.atum.device.cancel", { v: 1, id: retransmit.id });
reject("cancel.carries-nonce", "io.atum.device.cancel", "unknown_field", { v: 1, id: requests["reminders.create"].id, nonce: NONCE });
reject("cancel.reason", "io.atum.device.cancel", "unknown_field", { v: 1, id: requests["calendar.create"].id, reason: "stop" });
reject("cancel.numeric-id", "io.atum.device.cancel", "type", { v: 1, id: 7 });

// receipt.metadata
accept("receipt.metadata.read", "receipt.metadata", {
  op: "calendar.events", source: "calendar", status: "ok", id: requests["calendar.events"].id,
  effect_id: requests["calendar.events"].effect_id, count: 2, bytes: 742, duration_ms: 310,
});
accept("receipt.metadata.write", "receipt.metadata", {
  op: "reminders.create", source: "reminders", status: "outcome_unknown", effect_id: requests["reminders.create"].effect_id, duration_ms: 15000,
});
accept("receipt.metadata.drop", "receipt.metadata", { drop: "nonce_mismatch" });
reject("receipt.metadata.title", "receipt.metadata", "forbidden_field", { op: "calendar.create", status: "ok", title: "Dentist check-up" });
reject("receipt.metadata.result", "receipt.metadata", "forbidden_field", { op: "contacts.search", status: "ok", result: results["contacts.search"] });
reject("receipt.metadata.query", "receipt.metadata", "forbidden_field", { op: "contacts.search", status: "ok", query: "Linh" });
reject("receipt.metadata.nonce", "receipt.metadata", "forbidden_field", { op: "status", status: "ok", nonce: NONCE });
reject("receipt.metadata.empty", "receipt.metadata", "bound", {});

// vector.gate
const gate = (name, overrides) => {
  const facts = gateFacts(overrides);
  accept(`vector.gate.${name}`, "vector.gate", { facts, ...gateReference(facts) });
};
const gateWrong = (name, overrides, claim) => {
  const facts = gateFacts(overrides);
  must(canonical(claim) !== canonical(gateReference(facts)), `gate reject ${name} states the true verdict`);
  reject(`vector.gate.${name}`, "vector.gate", "variant", { facts, ...claim });
};
gate("execute", {});
gate("execute.unsigned-device", { shield_strict: "red_unsigned_device" });
gate("execute.status-with-sources-off", { source: "none", source_state: "off" });
gate("execute.contacts-limited", { source: "contacts", source_state: "limited" });
gate("execute.last-instant", { own_send_age_ms: 599999, expires_in_ms: 1 });
gate("execute.twentieth-request", { served_for_owner_event: 19 });
gate("drop.cleartext", { encrypted: false });
gate("drop.sender-not-own-assistant", { sender_in_own_assistants: false });
gate("drop.no-sender-device", { sender_device_present: false });
gate("drop.unknown-device", { shield_strict: "red_unknown_device" });
gate("drop.mismatched-sender", { shield_strict: "red_mismatched_sender" });
gate("drop.malformed", { parses: false });
gate("drop.room-not-proven", { room_proven_for_sender: false });
gate("drop.not-own-send", { own_send_age_ms: null });
gate("drop.own-send-ten-minutes-old", { own_send_age_ms: 600000 });
gate("drop.own-send-eleven-minutes-old", { own_send_age_ms: 660000, expires_in_ms: 60000 });
gate("drop.own-send-in-future", { own_send_age_ms: -1 });
gate("drop.nonce-mismatch", { nonce_matches: false });
gate("drop.expired", { expires_in_ms: 0 });
gate("drop.replay", { id_seen: true });
gate("drop.replay-over-limit", { id_seen: true, served_for_owner_event: 20 });
gate("drop.malformed-in-background", { parses: false, scene_active: false });
gate("respond.limit-reached", { served_for_owner_event: 20 });
gate("respond.limit-reached.in-background", { served_for_owner_event: 20, scene_active: false });
gate("respond.phone-not-open.background", { scene_active: false });
gate("respond.phone-not-open.stale-session", { session_current: false });
gate("respond.phone-not-open.before-consent", { scene_active: false, ai_consent: false });
gate("respond.source-off.no-ai-consent", { ai_consent: false });
gate("respond.source-off.status-without-ai-consent", { ai_consent: false, source: "none" });
gate("respond.source-off.switch-off", { source: "reminders", source_state: "off" });
gate("respond.needs-permission", { source: "contacts", source_state: "needs_permission" });
gate("respond.needs-permission.restricted", { source_state: "restricted" });
gateWrong("cleartext-executed", { encrypted: false }, { verdict: "execute" });
gateWrong("unknown-device-executed", { shield_strict: "red_unknown_device" }, { verdict: "execute" });
gateWrong("unsigned-device-dropped", { shield_strict: "red_unsigned_device" }, { verdict: "drop" });
gateWrong("eleventh-minute-executed", { own_send_age_ms: 660000, expires_in_ms: 60000 }, { verdict: "execute" });
gateWrong("malformed-answered", { parses: false }, { verdict: "respond", status: "unavailable" });
gateWrong("over-limit-dropped", { served_for_owner_event: 20 }, { verdict: "drop" });
gateWrong("status-without-ai-consent-executed", { ai_consent: false, source: "none" }, { verdict: "execute" });
gateWrong("source-off-executed", { source_state: "off" }, { verdict: "execute" });

// vector.cancel
const cancelVectorOf = (name, overrides) => {
  const facts = cancelFacts(overrides);
  accept(`vector.cancel.${name}`, "vector.cancel", { facts, ...cancelReference(facts) });
};
cancelVectorOf("cancel", {});
cancelVectorOf("drop.other-device", { device_matches_pending: false });
cancelVectorOf("drop.other-assistant", { sender_matches_pending: false });
cancelVectorOf("drop.cleartext", { encrypted: false });
cancelVectorOf("drop.malformed", { parses: false });
cancelVectorOf("drop.no-such-request", { id_matches_pending: false });
reject("vector.cancel.other-device-cancels", "vector.cancel", "variant", { facts: cancelFacts({ device_matches_pending: false }), verdict: "cancel" });

// vector.ledger-begin
const ledger = (name, overrides) => {
  const facts = ledgerFacts(overrides);
  accept(`vector.ledger-begin.${name}`, "vector.ledger-begin", { facts, ...ledgerReference(facts) });
};
const ledgerWrong = (name, overrides, begin) => {
  const facts = ledgerFacts(overrides);
  must(ledgerReference(facts).begin !== begin, `ledger reject ${name} states the true answer`);
  reject(`vector.ledger-begin.${name}`, "vector.ledger-begin", "variant", { facts, begin });
};
ledger("proceed", {});
ledger("proceed.third-completion", { completion: true, completions_begun_for_owner_event: 2 });
ledger("replay.done", { record: "done", same_write: true });
ledger("outcome-unknown.pending", { record: "pending", same_write: true });
ledger("outcome-unknown.terminal", { record: "outcome_unknown", same_write: true });
ledger("conflict.changed-write", { record: "done", same_write: false });
ledger("conflict.changed-write-while-pending", { record: "pending", same_write: false });
ledger("limit-reached.fourth-completion", { completion: true, completions_begun_for_owner_event: 3 });
ledger("replay.done-completion-over-cap", { record: "done", same_write: true, completion: true, completions_begun_for_owner_event: 3 });
ledger("unavailable.ledger-full", { ledger_full: true });
ledgerWrong("changed-write-replayed", { record: "done", same_write: false }, "replay");
ledgerWrong("pending-retried", { record: "pending", same_write: true }, "proceed");
ledgerWrong("outcome-unknown-retried", { record: "outcome_unknown", same_write: true }, "proceed");
ledgerWrong("fourth-completion-proceeds", { completion: true, completions_begun_for_owner_event: 3 }, "proceed");

// vector.od2
const od2 = (name, overrides) => {
  const facts = od2Facts(overrides);
  accept(`vector.od2.${name}`, "vector.od2", { facts, ...od2Reference(facts) });
};
od2("auto-save.local", {});
od2("auto-save.completion", { kind: "completion" });
od2("confirm.external-content", { external_content_read_in_turn: true });
od2("confirm.icloud", { destination: { type: "caldav", subscribed: false } });
od2("confirm.exchange", { destination: { type: "exchange", subscribed: false } });
od2("confirm.subscribed", { destination: { type: "local", subscribed: true } });
od2("confirm.not-live-owner-turn", { live_owner_turn: false });
od2("confirm.update", { kind: "update" });
od2("confirm.external-content-first", { external_content_read_in_turn: true, destination: { type: "caldav", subscribed: false } });
reject("vector.od2.icloud-auto-saved", "vector.od2", "variant", { facts: od2Facts({ destination: { type: "caldav", subscribed: false } }), decision: "auto_save" });
reject("vector.od2.external-content-auto-saved", "vector.od2", "variant", { facts: od2Facts({ external_content_read_in_turn: true }), decision: "auto_save" });

// vector.attestation
const attestation = (name, overrides) => {
  const facts = attestationFacts(overrides);
  accept(`vector.attestation.${name}`, "vector.attestation", { facts, ...attestationReference(facts) });
};
attestation("accept.origin", {});
attestation("accept.presence", { event: "io.atum.device.presence" });
attestation("accept.response", { event: "io.atum.device.response", pending_request: "known" });
attestation("accept.progress", { event: "io.atum.device.progress", pending_request: "known" });
attestation("drop.cleartext", { olm_decrypted: false });
attestation("drop.not-owner", { sender_is_owner: false });
attestation("drop.unknown-device", { attested_device_id: null });
attestation("drop.origin-names-other-device", { attested_device_id: OTHER_PHONE });
attestation("drop.response-from-other-phone", { event: "io.atum.device.response", attested_device_id: OTHER_PHONE, pending_request: "known" });
attestation("drop.response-without-request", { event: "io.atum.device.response", pending_request: "unknown" });
reject("vector.attestation.other-device-accepted", "vector.attestation", "invariant", {
  facts: attestationFacts({ attested_device_id: OTHER_PHONE }), verdict: "accept",
});
reject("vector.attestation.same-device-called-mismatch", "vector.attestation", "invariant", {
  facts: attestationFacts(), verdict: "drop", reason: "device_mismatch",
});
reject("vector.attestation.other-phone-called-no-request", "vector.attestation", "invariant", {
  facts: attestationFacts({ event: "io.atum.device.response", attested_device_id: OTHER_PHONE, pending_request: "unknown" }),
  verdict: "drop", reason: "no_pending_request",
});
reject("vector.attestation.cleartext-accepted", "vector.attestation", "variant", { facts: attestationFacts({ olm_decrypted: false }), verdict: "accept" });

// vector.release
const release = (name, overrides) => {
  const facts = releaseFacts(overrides);
  accept(`vector.release.${name}`, "vector.release", { facts, ...releaseReference(facts) });
};
const releaseWrong = (name, overrides) => {
  const facts = releaseFacts(overrides);
  must(releaseReference(facts).verdict === "refuse", `release reject ${name} must be a refusal`);
  reject(`vector.release.${name}`, "vector.release", "variant", { facts, verdict: "proceed" });
};
release("proceed.read", {});
release("proceed.write", { holding: "save", source: "reminders" });
release("proceed.status", { source: "none", source_state: "off" });
release("proceed.contacts-limited", { source: "contacts", source_state: "limited" });
release("refuse.ai-consent-withdrawn", { ai_consent: false });
release("refuse.ai-consent-withdrawn.before-save", { holding: "save", ai_consent: false });
release("refuse.ai-consent-withdrawn.status", { ai_consent: false, source: "none" });
release("refuse.switch-turned-off", { source: "contacts", source_state: "off" });
release("refuse.switch-turned-off.before-save", { holding: "save", source: "reminders", source_state: "off" });
release("refuse.grant-revoked", { source_state: "needs_permission" });
releaseWrong("ai-consent-withdrawn-released", { ai_consent: false });
releaseWrong("switch-turned-off-released", { source: "contacts", source_state: "off" });
releaseWrong("switch-turned-off-saved", { holding: "save", source: "reminders", source_state: "off" });
releaseWrong("status-released-without-ai-consent", { ai_consent: false, source: "none" });

// vector.waiter-outcome
const outcome = (name, overrides) => {
  const facts = outcomeFacts(overrides);
  accept(`vector.waiter-outcome.${name}`, "vector.waiter-outcome", { facts, ...waiterOutcomeReference(facts) });
};
const outcomeWrong = (name, overrides, status) => {
  const facts = outcomeFacts(overrides);
  must(waiterOutcomeReference(facts).status !== status, `waiter-outcome reject ${name} states the true status`);
  reject(`vector.waiter-outcome.${name}`, "vector.waiter-outcome", "variant", { facts, status });
};
outcome("not-dispatched", { dispatched: false });
outcome("stopped-before-dispatch", { dispatched: false, stopped: true });
outcome("answered.ok", { phone_status: "ok" });
outcome("read.unanswered", { kind: "read" });
outcome("write.unanswered", {});
outcome("read.stopped", { kind: "read", stopped: true });
outcome("write.stopped-unconfirmed", { stopped: true });
outcome("write.stopped.phone-confirms-cancelled", { stopped: true, phone_status: "cancelled" });
outcome("write.stopped.phone-had-saved", { stopped: true, phone_status: "ok" });
outcomeWrong("write-stopped-called-cancelled", { stopped: true }, "cancelled");
outcomeWrong("write-unanswered-called-phone-not-open", {}, "phone_not_open");
outcomeWrong("read-unanswered-called-phone-not-open", { kind: "read" }, "phone_not_open");
outcomeWrong("saved-then-stopped-called-cancelled", { stopped: true, phone_status: "ok" }, "cancelled");

// vector.recorded-write. The sequence behind `saved.source-turned-off`: the phone saved a
// write (record `done`), its response was lost, the owner turned the source off or withdrew
// AI consent, and the retransmit then reached check 8.
const recorded = (name, overrides) => {
  const facts = recordedFacts(overrides);
  accept(`vector.recorded-write.${name}`, "vector.recorded-write", { facts, ...recordedWriteReference(facts) });
};
const recordedWrong = (name, overrides, status) => {
  const facts = recordedFacts(overrides);
  must(recordedWriteReference(facts).status !== status, `recorded-write reject ${name} states the true status`);
  reject(`vector.recorded-write.${name}`, "vector.recorded-write", "variant", { facts, status });
};
recorded("saved.source-turned-off", {});
recorded("saved.phone-in-background", { gate_status: "phone_not_open" });
recorded("saved.grant-revoked", { gate_status: "needs_permission" });
recorded("saved.twenty-first-request", { gate_status: "limit_reached" });
recorded("pending.source-turned-off", { record: "pending" });
recorded("outcome-unknown.source-turned-off", { record: "outcome_unknown" });
recorded("no-record.source-turned-off", { record: "absent", same_write: undefined });
recorded("other-write.source-turned-off", { same_write: false });
recorded("read.source-turned-off", { kind: "read", record: "absent", same_write: undefined });
recordedWrong("saved.source-turned-off.called-source-off", {}, "source_off");
recordedWrong("saved.source-turned-off.echo-released", {}, "ok");
recordedWrong("saved.phone-in-background.called-phone-not-open", { gate_status: "phone_not_open" }, "phone_not_open");
recordedWrong("pending.source-turned-off.called-source-off", { record: "pending" }, "source_off");
recordedWrong("saved.twenty-first-request.called-limit-reached", { gate_status: "limit_reached" }, "limit_reached");

// vector.stop-cancel
const stopCancel = (name, overrides) => {
  const facts = stopFacts(overrides);
  accept(`vector.stop-cancel.${name}`, "vector.stop-cancel", { facts, ...stopCancelReference(facts) });
};
stopCancel("original", {});
stopCancel("original-and-retransmit", { retransmitted: true });
stopCancel("none.not-dispatched", { dispatched: false });
stopCancel("none.already-answered", { retransmitted: true, answered: true });
reject("vector.stop-cancel.retransmit-left-running", "vector.stop-cancel", "variant", { facts: stopFacts({ retransmitted: true }), cancel: "original" });
reject("vector.stop-cancel.dispatched-not-cancelled", "vector.stop-cancel", "variant", { facts: stopFacts(), cancel: "none" });

// vector.calendar-span
const spanOf = (name, value) => accept(`vector.calendar-span.${name}`, "vector.calendar-span", { ...value, ...spanReference(value) });
spanOf("events.one-day", span("calendar.events", "2026-12-12T00:00:00+07:00", "2026-12-13T00:00:00+07:00"));
spanOf("events.thirty-one-days", span("calendar.events", "2026-12-01T00:00:00+07:00", "2027-01-01T00:00:00+07:00"));
spanOf("events.thirty-one-days-and-a-millisecond", span("calendar.events", "2026-12-01T00:00:00.000+07:00", "2027-01-01T00:00:00.001+07:00"));
spanOf("events.empty-window", span("calendar.events", "2026-12-12T00:00:00+07:00", "2026-12-11T17:00:00Z"));
spanOf("events.end-before-start", span("calendar.events", "2026-12-13T00:00:00+07:00", "2026-12-12T00:00:00+07:00"));
spanOf("create.zero-length", span("calendar.create", "2026-12-15T14:00:00+07:00", "2026-12-15T07:00:00Z"));
spanOf("create.end-before-start", span("calendar.create", "2026-12-15T14:00:00+07:00", "2026-12-15T13:59:59.999+07:00"));
spanOf("create.thirty-two-days", span("calendar.create", "2026-12-01T00:00:00+07:00", "2027-01-02T00:00:00+07:00"));
reject("vector.calendar-span.events.thirty-two-days-parsed", "vector.calendar-span", "variant", {
  ...span("calendar.events", "2026-12-01T00:00:00+07:00", "2027-01-02T00:00:00+07:00"), span_ms: 32 * 86400000, parses: true,
});

// write_effect
sequence("write-effect.saved", "write_effect", [["pending", "done", "saved"]]);
sequence("write-effect.not-saved", "write_effect", [["pending", "done", "not_saved"]]);
sequence("write-effect.save-threw", "write_effect", [["pending", "outcome_unknown", "save_threw"]]);
sequence("write-effect.found-pending-at-launch", "write_effect", [["pending", "outcome_unknown", "launch_found_pending"]]);
illegal("write-effect.retry-after-outcome-unknown", "write_effect", [
  ["pending", "outcome_unknown", "save_threw"], ["outcome_unknown", "pending", "retransmit"],
]);
illegal("write-effect.outcome-unknown-later-saved", "write_effect", [
  ["pending", "outcome_unknown", "launch_found_pending"], ["outcome_unknown", "done", "saved"],
]);
illegal("write-effect.second-save", "write_effect", [["pending", "done", "saved"], ["done", "done", "saved"]]);
illegal("write-effect.done-without-pending", "write_effect", [["done", "done", "saved"]]);

// request_waiter
sequence("request-waiter.read", "request_waiter", [
  ["awaiting_hint", "dispatched", "fresh_hint"], ["dispatched", "answered", "response"],
]);
sequence("request-waiter.consent-then-confirm", "request_waiter", [
  ["awaiting_hint", "dispatched", "fresh_hint"], ["dispatched", "prompting", "progress"], ["prompting", "prompting", "progress"],
  ["prompting", "answered", "response"],
]);
sequence("request-waiter.retransmit-recovers", "request_waiter", [
  ["awaiting_hint", "dispatched", "fresh_hint"], ["dispatched", "retransmitted", "retransmit"], ["retransmitted", "answered", "response"],
]);
sequence("request-waiter.no-hint", "request_waiter", [["awaiting_hint", "not_dispatched", "hint_wait_elapsed"]]);
sequence("request-waiter.phone-in-background", "request_waiter", [["awaiting_hint", "not_dispatched", "presence_background"]]);
sequence("request-waiter.silent", "request_waiter", [
  ["awaiting_hint", "dispatched", "fresh_hint"], ["dispatched", "unanswered", "silent_window_elapsed"],
]);
sequence("request-waiter.silent-after-retransmit", "request_waiter", [
  ["awaiting_hint", "dispatched", "fresh_hint"], ["dispatched", "retransmitted", "retransmit"],
  ["retransmitted", "unanswered", "silent_window_elapsed"],
]);
sequence("request-waiter.prompt-unanswered", "request_waiter", [
  ["awaiting_hint", "dispatched", "fresh_hint"], ["dispatched", "prompting", "progress"], ["prompting", "unanswered", "prompt_window_elapsed"],
]);
sequence("request-waiter.stop-before-dispatch", "request_waiter", [["awaiting_hint", "stopped", "stop"]]);
sequence("request-waiter.stop-read", "request_waiter", [
  ["awaiting_hint", "dispatched", "fresh_hint"], ["dispatched", "stopped", "stop_read"],
]);
sequence("request-waiter.stop-write.phone-answers", "request_waiter", [
  ["awaiting_hint", "dispatched", "fresh_hint"], ["dispatched", "prompting", "progress"], ["prompting", "cancelling", "stop_write"],
  ["cancelling", "answered", "response"],
]);
sequence("request-waiter.stop-write.unconfirmed", "request_waiter", [
  ["awaiting_hint", "dispatched", "fresh_hint"], ["dispatched", "cancelling", "stop_write"], ["cancelling", "unanswered", "cancel_wait_elapsed"],
]);
sequence("request-waiter.stop-write.after-retransmit", "request_waiter", [
  ["awaiting_hint", "dispatched", "fresh_hint"], ["dispatched", "retransmitted", "retransmit"], ["retransmitted", "cancelling", "stop_write"],
  ["cancelling", "unanswered", "cancel_wait_elapsed"],
]);
illegal("request-waiter.second-retransmit", "request_waiter", [
  ["awaiting_hint", "dispatched", "fresh_hint"], ["dispatched", "retransmitted", "retransmit"], ["retransmitted", "retransmitted", "retransmit"],
]);
illegal("request-waiter.redispatch-to-other-device", "request_waiter", [
  ["awaiting_hint", "dispatched", "fresh_hint"], ["dispatched", "unanswered", "silent_window_elapsed"],
  ["unanswered", "dispatched", "dispatch_other_device"],
]);
illegal("request-waiter.dispatch-after-background", "request_waiter", [
  ["awaiting_hint", "not_dispatched", "presence_background"], ["not_dispatched", "dispatched", "fresh_hint"],
]);
illegal("request-waiter.late-response-after-stop", "request_waiter", [
  ["awaiting_hint", "dispatched", "fresh_hint"], ["dispatched", "stopped", "stop_read"], ["stopped", "answered", "response"],
]);
illegal("request-waiter.stop-write-assumed-cancelled", "request_waiter", [
  ["awaiting_hint", "dispatched", "fresh_hint"], ["dispatched", "cancelling", "stop_write"], ["cancelling", "stopped", "assume_cancelled"],
]);
illegal("request-waiter.stop-write-ends-at-once", "request_waiter", [
  ["awaiting_hint", "dispatched", "fresh_hint"], ["dispatched", "stopped", "stop_write"],
]);
illegal("request-waiter.dispatch-without-hint", "request_waiter", [["dispatched", "answered", "response"]]);

// ------------------------------------------------------------------ authoring checks

for (const op of OPS) {
  must(requests[op].nonce === origin(SOURCES).nonce && requests[op].owner_event_id === origin(SOURCES).event_id, `request ${op} is bound to the origin hint`);
  must(encodedBytes(requests[op]) <= parameters.request_max_bytes, `request ${op} fits the request cap`);
  must(encodedBytes(response(requests[op], "ok", results[op])) <= parameters.response_max_bytes, `response ${op} fits the response cap`);
  must(WRITES.includes(op) === ("external_content_read_in_turn" in args[op]), `only a write carries the external-content flag (${op})`);
}
must(retransmit.effect_id === requests["reminders.create"].effect_id && retransmit.id !== requests["reminders.create"].id
  && canonical(retransmit.args) === canonical(requests["reminders.create"].args), "a retransmit keeps the effect and changes only the id");
const cancelIds = fixtures.filter((entry) => entry.message === "io.atum.device.cancel" && entry.expect === "accept").map((entry) => entry.body.id);
must(canonical(cancelIds) === canonical([requests["reminders.create"].id, retransmit.id]), "Stop cancels the original id and the retransmitted id of one effect");
must(encodedBytes(oversize) > parameters.response_max_bytes, "the oversize response is over the cap");
must(oversize.result.events.every((row) => [...row.notes].length === 500), "the oversize response is within every field bound");
must(encodedBytes(fixtures.find((entry) => entry.file === "fixtures/request.oversize.reject.json").body) > parameters.request_max_bytes,
  "the oversize request is over the cap");
must(new Set(fixtures.map((entry) => entry.file)).size === fixtures.length, "fixture names are unique");

// ------------------------------------------------------------------ the contract

const message = (direction, schema) => ({ direction, schema });
// Names refused at any depth, in this and every later minor version: identity the receiver
// takes from attestation, other people (an event never carries or invites them), and the
// contact fields this integration never reads.
const identity = ["sender", "sender_id", "sender_device_id", "user_id"];
const others = ["attendees", "invitees", "organizer"];
const contract = {
  contract_id: "atum.apple-device",
  version: 1,
  status: "frozen",
  requirement: "REQ-APPLE-INTEGRATIONS-01 Wave 3: iPhone Calendar, Reminders and Contacts over encrypted Matrix to-device events",
  sources: [
    "plan-apple-integrations-20261208.md Rev 2 (binding): section 7.1 P0-1, P0-2, P0-3; section 7.2 P1-3, P1-4, P1-5; section 7.4 OD-1 to OD-4",
    "audit-f4-ios-todevice-apple-20261210.md: section 0 G1 to G4; section 2.2; section 2.3; section 6 F4-0 addendum",
    "atum-mobile-client 907b9e73 (S4m-Core, Sol-approved): AppleDeviceWire.swift, AppleDeviceGate.swift, AppleWriteLedger.swift, AppleSourcesPolicy.swift",
  ],
  providers: ["Atum iOS phone bridge (S4m)", "platform Matrix adapter and apple_tools plugin (S4p)"],
  consumers: ["Atum iOS (Swift)", "platform client (Python)", "platform controller and desktop parsers (TypeScript)"],
  require_reject_per_invariant: true,
  require_illegal_transition_per_machine: true,
  parameters,
  event_types: {
    "io.atum.origin": { from: "phone", to: "every device of the assistant user (\"*\")", when: "the send queue reports sentEvent for an owner message in an assistant room" },
    "io.atum.device.request": { from: "assistant device", to: "the exact phone device named by the origin hint" },
    "io.atum.device.progress": { from: "phone", to: "the assistant device that sent the request" },
    "io.atum.device.response": { from: "phone", to: "the assistant device that sent the request" },
    "io.atum.device.presence": { from: "phone", to: "assistant devices with a turn in the last 10 minutes", when: "the app leaves the foreground, inside the 8 s grace" },
    "io.atum.device.cancel": { from: "assistant device", to: "the exact phone device the request went to", when: "Stop" },
  },
  operations,
  statuses: STATUSES,
  gate_drop_codes: GATE_DROPS,
  shield_strict: { drops: SHIELD_DROP, passes: SHIELD_PASS },
  waiter_outcomes: {
    answered: "the response's status",
    not_dispatched: "phone_not_open",
    unanswered: { read: "unavailable", write: "outcome_unknown" },
    stopped: "cancelled (reachable only before dispatch, or for a read)",
  },
  rules: {
    nonce: "Required on io.atum.origin and io.atum.device.request. Never present on io.atum.device.progress, io.atum.device.response, io.atum.device.presence or io.atum.device.cancel.",
    recorded_write: "A refusal never denies a recorded write. When gate check 7 or 8 would answer a write with limit_reached, unavailable, phone_not_open, source_off or needs_permission, and the ledger already holds a record for the request's effect_id with the same owner event, operation and arguments (pending, done or outcome_unknown), the phone answers outcome_unknown instead: it neither claims that nothing was saved nor releases the stored echo. With no such record, and for every read, the gate's status stands. Vectors: vector.recorded-write.",
    release_recheck: "The phone re-reads third-party AI consent, the source switch and the OS grant after the device work and before it sends a response, and for a write after any prompt and immediately before the save. If consent or the switch is off it discards the result (or does not save) and answers source_off; if the grant is gone it answers needs_permission. No Apple content is released on a consent that no longer holds. This recheck guards the request that is running; a repeat of a write the phone already has on record is governed by rules.recorded_write, so source_off is never the answer once a save may have happened. Vectors: vector.release.",
    contacts_selection: "At most one contact leaves the phone. The person chooses on the phone when more than one contact matches, or when the one match has more than one phone or more than one email; then exactly the one chosen value leaves the phone and picked is true. Without a choice, at most one phone and one email leave and picked is false. An unselected value never leaves the phone.",
    stop: "Stop before dispatch ends the waiter cancelled. Stop while a request is in flight sends io.atum.device.cancel for every dispatched, unanswered request id of the effect: the original id and, after a retransmit, the retransmitted id. A read then ends cancelled. A write waits up to cancel_confirm_window_ms for the phone's answer and reports that answer; with no answer it reports outcome_unknown, never cancelled. Vectors: vector.waiter-outcome, vector.stop-cancel.",
  },
  directions: {
    phone_to_assistant_user: { forbidden_fields: [...identity, "args", "result"] },
    phone_to_assistant_device: {
      forbidden_fields: [...identity, "nonce", ...others, "note", "birthday", "postal_addresses", "image_data", "thumbnail_image_data"],
    },
    assistant_device_to_phone: { forbidden_fields: [...identity, ...others] },
    runtime_to_record: {
      forbidden_fields: [
        "args", "result", "nonce", "title", "notes", "note", "location", "query", "name", "organization", "label", "value",
        "phones", "emails", "contacts", "events", "reminders", "saved", "destination", "calendar", "list", "start", "end", "due",
      ],
    },
    conformance: { forbidden_fields: [] },
  },
  types,
  messages: {
    "io.atum.origin": message("phone_to_assistant_user", ref("origin")),
    "io.atum.device.request": message("assistant_device_to_phone", { anyOf: OPS.map((op) => ref(`request.${op}`)) }),
    "io.atum.device.progress": message("phone_to_assistant_device", ref("progress")),
    "io.atum.device.response": message("phone_to_assistant_device", { anyOf: [ref("response_ok"), ref("response_refusal")] }),
    "io.atum.device.presence": message("phone_to_assistant_device", ref("presence")),
    "io.atum.device.cancel": message("assistant_device_to_phone", ref("cancel")),
    ...Object.fromEntries(OPS.map((op) => [`args.${op}`, message("assistant_device_to_phone", ref(`args.${op}`))])),
    ...Object.fromEntries(OPS.map((op) => [`result.${op}`, message("phone_to_assistant_device", ref(`result.${op}`))])),
    "receipt.metadata": message("runtime_to_record", ref("receipt_metadata")),
    "vector.gate": message("conformance", gateVector),
    "vector.cancel": message("conformance", cancelVector),
    "vector.ledger-begin": message("conformance", ledgerVector),
    "vector.od2": message("conformance", od2Vector),
    "vector.attestation": message("conformance", attestationVector),
    "vector.calendar-span": message("conformance", spanVector),
    "vector.release": message("conformance", releaseVector),
    "vector.waiter-outcome": message("conformance", waiterOutcomeVector),
    "vector.stop-cancel": message("conformance", stopCancelVector),
    "vector.recorded-write": message("conformance", recordedWriteVector),
  },
  invariants: [
    ...WRITES.map((op) => ({
      id: `od2-auto-save-needs-verified-personal/${op}`, message: `result.${op}`, op: "not_same",
      left: "confirmed", right: "destination.verified_personal", when: { path: "confirmed", equals: false }, required: true,
    })),
    {
      id: "od2-auto-save-needs-verified-personal/response", message: "io.atum.device.response", op: "not_same",
      left: "result.confirmed", right: "result.destination.verified_personal", when: { path: "result.confirmed", equals: false }, required: true,
    },
    {
      id: "attested-device-is-expected-device", message: "vector.attestation", op: "same",
      left: "facts.attested_device_id", right: "facts.expected_device_id", when: { path: "verdict", equals: "accept" }, required: true,
    },
    {
      id: "device-mismatch-means-different-devices", message: "vector.attestation", op: "not_same",
      left: "facts.attested_device_id", right: "facts.expected_device_id", when: { path: "reason", equals: "device_mismatch" }, required: true,
    },
    {
      id: "no-pending-request-is-reported-after-device-match", message: "vector.attestation", op: "same",
      left: "facts.attested_device_id", right: "facts.expected_device_id", when: { path: "reason", equals: "no_pending_request" }, required: true,
    },
  ],
  state_machines: {
    write_effect: {
      states: ["pending", "done", "outcome_unknown"],
      initial: ["pending"],
      terminal: ["done", "outcome_unknown"],
      transitions: [
        ["pending", "done", "saved"],
        ["pending", "done", "not_saved"],
        ["pending", "outcome_unknown", "save_threw"],
        ["pending", "outcome_unknown", "launch_found_pending"],
      ],
    },
    request_waiter: {
      states: ["awaiting_hint", "dispatched", "retransmitted", "prompting", "cancelling", "answered", "not_dispatched", "unanswered", "stopped"],
      initial: ["awaiting_hint"],
      terminal: ["answered", "not_dispatched", "unanswered", "stopped"],
      transitions: [
        ["awaiting_hint", "dispatched", "fresh_hint"],
        ["awaiting_hint", "not_dispatched", "hint_wait_elapsed"],
        ["awaiting_hint", "not_dispatched", "presence_background"],
        ["awaiting_hint", "stopped", "stop"],
        ["dispatched", "answered", "response"],
        ["dispatched", "prompting", "progress"],
        ["dispatched", "retransmitted", "retransmit"],
        ["dispatched", "unanswered", "silent_window_elapsed"],
        ["dispatched", "stopped", "stop_read"],
        ["dispatched", "cancelling", "stop_write"],
        ["retransmitted", "answered", "response"],
        ["retransmitted", "prompting", "progress"],
        ["retransmitted", "unanswered", "silent_window_elapsed"],
        ["retransmitted", "stopped", "stop_read"],
        ["retransmitted", "cancelling", "stop_write"],
        ["prompting", "prompting", "progress"],
        ["prompting", "answered", "response"],
        ["prompting", "unanswered", "prompt_window_elapsed"],
        ["prompting", "stopped", "stop_read"],
        ["prompting", "cancelling", "stop_write"],
        ["cancelling", "answered", "response"],
        ["cancelling", "unanswered", "cancel_wait_elapsed"],
      ],
    },
  },
  fixtures: fixtures.map(({ body, ...entry }) => entry),
};

const readme = readFileSync(join(family, "readme-1.md"), "utf8");
const generated = new Map([
  ["README.md", readme],
  ...fixtures.map((entry) => [entry.file, json(entry.body)]),
]);
contract.pack_files = ["contract.json", ...generated.keys()].sort((a, b) => Buffer.compare(Buffer.from(a), Buffer.from(b)));
generated.set("contract.json", json(contract));

const pin = () => {
  const digest = createHash("sha256");
  for (const relative of contract.pack_files) {
    const name = Buffer.from(relative, "utf8");
    const body = Buffer.from(generated.get(relative), "utf8");
    const nameLength = Buffer.alloc(4); nameLength.writeUInt32BE(name.length);
    const bodyLength = Buffer.alloc(8); bodyLength.writeBigUInt64BE(BigInt(body.length));
    digest.update(nameLength).update(name).update(bodyLength).update(body);
  }
  return `${digest.digest("hex")}\n`;
};

if (check) {
  for (const [relative, body] of generated) {
    if (!existsSync(join(root, relative)) || readFileSync(join(root, relative), "utf8") !== body) {
      throw new Error(`apple-device pack drift: ${relative}`);
    }
  }
  if (readFileSync(join(root, "PINNED-SHA256"), "utf8") !== pin()) throw new Error("apple-device pack pin drift");
  console.log(`apple-device pack is current (${fixtures.length} fixtures)`);
} else {
  rmSync(root, { recursive: true, force: true });
  for (const [relative, body] of generated) {
    const path = join(root, relative);
    mkdirSync(dirname(path), { recursive: true });
    writeFileSync(path, body);
  }
  writeFileSync(join(root, "PINNED-SHA256"), pin());
  console.log(`authored ${root} (${fixtures.length} fixtures)`);
}
