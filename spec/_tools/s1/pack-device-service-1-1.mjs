// atum.device-service/1.1 — atum.device-service/1 plus the migration snapshot: a Mac moves a
// local agent's Hermes home to the cloud (cloud program plan §4.4; S1 build plan WS-3b migration
// steps 4-5 and acceptance test 10). Additive: every v1 type, message, rule and fixture is carried
// unchanged (author-packs.mjs checks the shapes and the fixtures); 1.1 adds eight frames, one
// binary chunk header, five conformance shapes and two state machines.
import {
  arr, b64u, bool, canonicalJson, constant, damage, deviceSignedBytes, enumOf, envelope, int, kid, nullable, obj, oneOf, ref,
  sha256Hex, spkiB64u, str, utf8,
} from "./lib.mjs";
import { ID, T0 } from "./fixtures.mjs";
import { buildDeviceService, checkCaseVerdicts, verifyFrame, verifyP256 } from "./pack-device-service.mjs";
import { registerIntro } from "./readme.mjs";

const BASE_DIR = "spec/device-service/v1";

export const MIGRATION_REFUSALS = ["bad_signature", "wrong_device", "stale_connection", "stale_enrollment",
  "stale_account_epoch", "not_enrolled", "home_exists", "too_large", "not_requested", "migration_closed", "duplicate",
  "too_many_snapshots", "size_mismatch", "hash_mismatch", "chunk_invalid"];
export const MIGRATION_STATES = ["collecting", "reconciling", "reported", "committing", "committed", "failed", "abandoned"];
export const DECLINE_REASONS = ["no_local_home", "owner_declined", "busy", "export_failed", "too_large", "expired"];
export const MISSING_REASONS = ["declined", "refused", "offline", "expired"];
export const RESULT_REASONS = ["home_exists", "reconcile_failed", "commit_failed", "not_enrolled", "expired", "cancelled"];
/** Why the controller refuses a `MigrationChoose` or a `MigrationCancel` (the migration goes on). */
export const REQUEST_REFUSALS = ["bad_signature", "wrong_device", "stale_connection", "stale_enrollment", "stale_account_epoch",
  "unknown_migration", "not_initiator", "not_participant", "wrong_state", "expired", "stale_report", "invalid_choice"];
const IGNORED_REQUEST = ["unpinned_controller_key", "bad_signature", "wrong_device", "stale_connection", "stale_enrollment",
  "stale_account_epoch", "expired"];

// The archive is `hermes_cli.atum_home export`'s: one JSON header line (at most 8 MiB, then a
// newline) and the home's files (at most 512 MiB, 20,000 files) in header order.
const ARCHIVE_MAX = 536870912 + 8388608 + 1;
// The four deadlines of a migration, in order: collecting (wait), the reconcile sandbox, the
// owner's choice (decide) and the commit. A Mac's hold covers all four from the migration's
// opening, so `migration_hold_ms` is their sum (the builder checks it).
const P11 = {
  migration_archive_max_bytes: ARCHIVE_MAX, migration_files_max: 20000, migration_snapshots_max: 2,
  migration_chunk_max_bytes: 1048000, migration_wait_ms: 600000, migration_decide_ms: 3600000,
  migration_reconcile_ms: 600000, migration_commit_ms: 600000, migration_hold_ms: 5400000,
};
if (P11.migration_hold_ms !== P11.migration_wait_ms + P11.migration_reconcile_ms + P11.migration_decide_ms + P11.migration_commit_ms) {
  throw new Error("migration_hold_ms must be wait + reconcile + decide + commit");
}
const HUB_MAX_PAYLOAD = 1048576;
const SIGNERS11 = {
  MigrationOffer: "identity", MigrationDecline: "identity", MigrationChoose: "identity", MigrationCancel: "identity",
  MigrationRequest: "controller", MigrationAck: "controller", MigrationReport: "controller", MigrationResult: "controller",
};
const BODIES = {
  MigrationOffer: "migration_offer", MigrationDecline: "migration_decline", MigrationChoose: "migration_choose",
  MigrationCancel: "migration_cancel", MigrationRequest: "migration_request", MigrationAck: "migration_ack",
  MigrationReport: "migration_report", MigrationResult: "migration_result",
};

const frame = (type, body) => obj({ v: constant(1), type: constant(type), body: ref(body), kid: ref("key_id"), sig: ref("sig64") });
// Every device migration frame is bound to the device service, its connection and its epochs.
const BOUND = { deviceServiceId: ref("uuid"), enrollmentEpoch: ref("epoch"), accountEpoch: ref("epoch"), connectionId: ref("uuid") };
const REPORT_CAPS = { memories: 128, skills: 64, oneSided: 256, replaced: 16 };

const TYPES11 = {
  migration_state: enumOf(MIGRATION_STATES),
  migration_refusal: enumOf(MIGRATION_REFUSALS),
  home_path: str(1, 512, "[^\\u0000-\\u001f]+"),
  skill_name: str(1, 255, "[^/\\u0000-\\u001f]+"),
  generation: int(0, 9007199254740991),
  archive: obj({ v: constant(1), sha256: ref("sha256_hex"), bytes: int(1, 9007199254740991), files: int(0, 1000000) }),
  migration_offer: obj({
    migrationId: ref("uuid"), agentPrincipal: ref("uuid"), agentUserId: ref("user_id"), ...BOUND,
    role: enumOf(["initiator", "participant"]), archive: ref("archive"), createdAt: ref("timestamp_ms"),
  }),
  migration_request: obj({
    migrationId: ref("uuid"), agentPrincipal: ref("uuid"), agentUserId: ref("user_id"), initiatorDeviceServiceId: ref("uuid"),
    targetDeviceServiceId: ref("uuid"), enrollmentEpoch: ref("epoch"), accountEpoch: ref("epoch"), connectionId: ref("uuid"),
    issuedAt: ref("timestamp_ms"), expiresAt: ref("timestamp_ms"), holdUntil: ref("timestamp_ms"),
  }),
  migration_decline: obj({ migrationId: ref("uuid"), agentPrincipal: ref("uuid"), ...BOUND, reason: enumOf(DECLINE_REASONS) }),
  migration_ack: oneOf(
    obj({ migrationId: ref("uuid"), deviceServiceId: ref("uuid"), outcome: constant("send"), holdUntil: ref("timestamp_ms") }),
    obj({ migrationId: ref("uuid"), deviceServiceId: ref("uuid"), outcome: constant("staged"), sha256: ref("sha256_hex"),
      bytes: int(1, ARCHIVE_MAX) }),
    obj({ migrationId: ref("uuid"), deviceServiceId: ref("uuid"), outcome: constant("refused"), refusal: ref("migration_refusal") }),
  ),
  migration_chunk_header: obj({ migrationId: ref("uuid"), offset: int(0, ARCHIVE_MAX - 1), size: int(1, P11.migration_chunk_max_bytes) }),
  snapshot_summary: obj({ deviceServiceId: ref("uuid"), sha256: ref("sha256_hex"), bytes: int(1, ARCHIVE_MAX), files: int(0, 20000) }),
  missing_snapshot: obj({ deviceServiceId: ref("uuid"), reason: enumOf(MISSING_REASONS) }),
  // `hermes_cli.atum_home reconcile`'s report.json, as the controller sends it: lists, not maps,
  // with caps that keep the worst-case report frame under the hub's 1 MiB (the builder proves it);
  // whatever is past a cap is counted in `omitted` and kept.
  reconcile_report: obj({
    base: ref("uuid"), other: ref("uuid"),
    sessions: obj({ merged: bool, added: int(0, 9007199254740991), skipped: int(0, 9007199254740991) },
      { reason: enumOf(["schema_differs", "one_side"]) }),
    memories: arr(obj({ path: ref("home_path"), addedFromOther: int(0, 1000000) }), { max: REPORT_CAPS.memories }),
    skills: obj({
      bothKept: arr(obj({ name: ref("skill_name"), otherName: ref("skill_name") }), { max: REPORT_CAPS.skills }),
      onlyBase: arr(ref("skill_name"), { max: REPORT_CAPS.skills, unique: true }),
      onlyOther: arr(ref("skill_name"), { max: REPORT_CAPS.skills, unique: true }),
    }),
    oneSided: arr(obj({ path: ref("home_path"), side: enumOf(["base", "other"]), default: constant("keep") }), { max: REPORT_CAPS.oneSided }),
    // Files both Macs had, with different bytes, that the reconcile did not merge: the
    // initiator's copy is kept unless the owner takes the other Mac's (`takeOther`). Never past
    // the cap, so nothing replaced is ever only counted in `omitted`.
    replaced: arr(obj({ path: ref("home_path"), kept: constant("base") }), { max: REPORT_CAPS.replaced, unique: true }),
    omitted: int(0, 20000),
  }),
  migration_report: oneOf(
    obj({ migrationId: ref("uuid"), agentPrincipal: ref("uuid"), snapshots: arr(ref("snapshot_summary"), { min: 1, max: 1 }),
      missing: arr(ref("missing_snapshot"), { max: 8 }), report: { type: "null" }, reportSha256: { type: "null" },
      issuedAt: ref("timestamp_ms"), expiresAt: ref("timestamp_ms"), holdUntil: ref("timestamp_ms") }),
    obj({ migrationId: ref("uuid"), agentPrincipal: ref("uuid"), snapshots: arr(ref("snapshot_summary"), { min: 2, max: 2 }),
      missing: arr(ref("missing_snapshot"), { max: 8 }), report: ref("reconcile_report"), reportSha256: ref("sha256_hex"),
      issuedAt: ref("timestamp_ms"), expiresAt: ref("timestamp_ms"), holdUntil: ref("timestamp_ms") }),
  ),
  migration_choose: obj({
    migrationId: ref("uuid"), agentPrincipal: ref("uuid"), ...BOUND, reportSha256: nullable(ref("sha256_hex")),
    drop: arr(ref("home_path"), { max: 512, unique: true }),
    takeOther: arr(ref("home_path"), { max: REPORT_CAPS.replaced, unique: true }), decidedAt: ref("timestamp_ms"),
  }),
  migration_cancel: obj({ migrationId: ref("uuid"), agentPrincipal: ref("uuid"), ...BOUND,
    reason: enumOf(["owner_cancelled", "sign_out", "account_switch"]) }),
  migration_result: oneOf(
    obj({ migrationId: ref("uuid"), agentPrincipal: ref("uuid"), outcome: constant("committed"), homeGeneration: constant(1),
      manifestSha256: ref("sha256_hex") }),
    obj({ migrationId: ref("uuid"), agentPrincipal: ref("uuid"), outcome: constant("refused"), reason: enumOf(REQUEST_REFUSALS) }),
    obj({ migrationId: ref("uuid"), agentPrincipal: ref("uuid"), outcome: enumOf(["failed", "abandoned"]), reason: enumOf(RESULT_REASONS) }),
  ),
  migration_offer_frame: frame("MigrationOffer", "migration_offer"),
  migration_choose_frame: frame("MigrationChoose", "migration_choose"),
  migration_request_frame: frame("MigrationRequest", "migration_request"),
  migration_cancel_frame: frame("MigrationCancel", "migration_cancel"),
  case_connection: obj({ ownerUserId: ref("user_id"), deviceServiceId: ref("uuid"), identityKey: ref("device_key_material"),
    enrollmentEpoch: ref("epoch"), accountEpoch: ref("epoch"), connectionId: ref("uuid") }),
};

const truth = { trueValue: constant(true), falseValue: constant(false) };
const MESSAGES11 = {
  ...Object.fromEntries(Object.entries(BODIES).map(([type, body]) => [`frame.${type}`, {
    direction: SIGNERS11[type] === "controller" ? "controller_to_device" : "device_to_controller",
    schema: frame(type, body),
  }])),
  "migration_chunk.header": { direction: "device_to_controller", schema: ref("migration_chunk_header") },
  "case.migration_offer": { direction: "conformance", schema: obj({
    name: str(1, 80), connection: ref("case_connection"),
    agents: arr(obj({ agentPrincipal: ref("uuid"), agentUserId: ref("user_id"), ownerUserId: ref("user_id"),
      cloudEnrollment: enumOf(["trusted", "awaiting_trust", "revoked", "none"]), homeGeneration: ref("generation") }), { max: 16 }),
    migrations: arr(obj({ migrationId: ref("uuid"), agentPrincipal: ref("uuid"), initiator: ref("uuid"), state: ref("migration_state"),
      requested: arr(ref("uuid"), { max: 8, unique: true }), staged: arr(ref("uuid"), { max: 2, unique: true }),
      holdUntil: ref("timestamp_ms") }), { max: 8 }),
    offer: ref("migration_offer_frame"), receivedAt: ref("timestamp_ms"),
    facts: obj({ signatureValid: bool, agentEnrolled: bool, homeEmpty: bool, withinCaps: bool, ...truth }),
    expect: oneOf(obj({ outcome: constant("send"), holdUntil: ref("timestamp_ms") }),
      obj({ outcome: constant("refused"), refusal: ref("migration_refusal") })),
  }) },
  "case.migration_upload": { direction: "conformance", schema: obj({
    name: str(1, 80), offer: obj({ migrationId: ref("uuid"), archive: ref("archive") }),
    chunks: arr(obj({ header: ref("migration_chunk_header"), bytes: str(0, 1397334, "[A-Za-z0-9_-]*") }), { max: 8 }),
    facts: obj({ receivedBytes: int(0, 9007199254740991), receivedSha256: ref("sha256_hex") }),
    expect: oneOf(obj({ outcome: constant("staged") }),
      obj({ outcome: constant("refused"), refusal: enumOf(["size_mismatch", "hash_mismatch", "chunk_invalid"]) })),
  }) },
  "case.migration_request": { direction: "conformance", schema: obj({
    name: str(1, 80),
    device: obj({ deviceServiceId: ref("uuid"), enrollmentEpoch: ref("epoch"), accountEpoch: ref("epoch"), connectionId: ref("uuid"),
      pinnedControllerKeys: arr(ref("key_id"), { min: 1, max: 8, unique: true }), controllerKeys: arr(ref("controller_key_material"), { max: 8 }),
      localAgents: arr(ref("user_id"), { max: 64, unique: true }), receivedAt: ref("timestamp_ms") }),
    request: ref("migration_request_frame"),
    facts: obj({ signatureValid: bool, kidPinned: bool, hasLocalHome: bool, ...truth }),
    expect: oneOf(obj({ outcome: constant("offer") }), obj({ outcome: constant("decline"), reason: constant("no_local_home") }),
      obj({ outcome: constant("ignored"), reason: enumOf(IGNORED_REQUEST) })),
  }) },
  "case.migration_choose": { direction: "conformance", schema: obj({
    name: str(1, 80), connection: ref("case_connection"),
    migration: obj({ migrationId: ref("uuid"), agentPrincipal: ref("uuid"), initiator: ref("uuid"), state: ref("migration_state"),
      reportSha256: nullable(ref("sha256_hex")), report: nullable(ref("reconcile_report")), reportExpiresAt: ref("timestamp_ms") }),
    choose: ref("migration_choose_frame"), receivedAt: ref("timestamp_ms"),
    facts: obj({ signatureValid: bool, dropAllowed: bool, takeOtherAllowed: bool, reportedValue: constant("reported"), ...truth }),
    expect: oneOf(obj({ outcome: constant("accepted") }), obj({ outcome: constant("refused"), reason: enumOf(REQUEST_REFUSALS) })),
  }) },
  // When the controller issues the report: the earliest hold of the Macs whose snapshots it
  // staged bounds the owner's choice, so generation 1 is never committed after a Mac has put its
  // writers back. `facts.earliestHoldUntil` is that minimum (the builder derives it).
  "case.migration_report": { direction: "conformance", schema: obj({
    name: str(1, 80),
    migration: obj({ migrationId: ref("uuid"), agentPrincipal: ref("uuid"), initiator: ref("uuid"),
      state: enumOf(["collecting", "reconciling"]),
      staged: arr(obj({ deviceServiceId: ref("uuid"), holdUntil: ref("timestamp_ms") }), { min: 1, max: 2 }) }),
    issuedAt: ref("timestamp_ms"),
    facts: obj({ earliestHoldUntil: ref("timestamp_ms") }),
    expect: oneOf(obj({ outcome: constant("reported"), expiresAt: ref("timestamp_ms"), holdUntil: ref("timestamp_ms") }),
      obj({ outcome: constant("abandoned"), reason: constant("expired") })),
  }) },
  "case.migration_cancel": { direction: "conformance", schema: obj({
    name: str(1, 80), connection: ref("case_connection"),
    migration: obj({ migrationId: ref("uuid"), agentPrincipal: ref("uuid"), initiator: ref("uuid"),
      requested: arr(ref("uuid"), { max: 8, unique: true }), state: ref("migration_state") }),
    cancel: ref("migration_cancel_frame"),
    facts: obj({ signatureValid: bool, participant: bool, cancellable: bool, ...truth }),
    expect: oneOf(obj({ outcome: constant("abandoned") }), obj({ outcome: constant("refused"), reason: enumOf(REQUEST_REFUSALS) })),
  }) },
  "vectors.migration_report": { direction: "conformance", schema: obj({ vectors: arr(obj({
    name: str(1, 80), report: ref("reconcile_report"), canonical: str(2, 1048576), reportSha256: ref("sha256_hex"),
  }), { min: 1, max: 8 }) }) },
};

const inv = (id, message, op, left, right, extra = {}) => ({ id, message, op, left, right, required: true, ...extra });
const when = (outcome) => ({ when: { path: "expect.outcome", equals: outcome } });
const boundChecks = (prefix, message, framePath, outcome) => [
  [`${prefix}_signature`, "facts.signatureValid", "facts.trueValue"],
  [`${prefix}_device`, `${framePath}.body.deviceServiceId`, "connection.deviceServiceId"],
  [`${prefix}_connection`, `${framePath}.body.connectionId`, "connection.connectionId"],
  [`${prefix}_enrollment`, `${framePath}.body.enrollmentEpoch`, "connection.enrollmentEpoch"],
  [`${prefix}_account`, `${framePath}.body.accountEpoch`, "connection.accountEpoch"],
].map(([id, left, right]) => inv(id, message, "same", left, right, when(outcome)));
const INVARIANTS11 = [
  inv("migration_request.window", "frame.MigrationRequest", "le", "body.expiresAt", ["body.issuedAt"], { offset: P11.migration_wait_ms }),
  inv("migration_request.expires_after_issue", "frame.MigrationRequest", "le", "body.issuedAt", ["body.expiresAt"]),
  // A Mac's hold outlives its request and never exceeds one migration's four deadlines.
  inv("migration_request.hold_after_expiry", "frame.MigrationRequest", "le", "body.expiresAt", ["body.holdUntil"]),
  inv("migration_request.hold_window", "frame.MigrationRequest", "le", "body.holdUntil", ["body.issuedAt"], { offset: P11.migration_hold_ms }),
  inv("migration_report.window", "frame.MigrationReport", "le", "body.expiresAt", ["body.issuedAt"], { offset: P11.migration_decide_ms }),
  inv("migration_report.expires_after_issue", "frame.MigrationReport", "le", "body.issuedAt", ["body.expiresAt"]),
  // The choice closes early enough for the commit to finish before the earliest hold ends.
  inv("migration_report.within_hold", "frame.MigrationReport", "le", "body.expiresAt", ["body.holdUntil"], { offset: -P11.migration_commit_ms }),
  ...boundChecks("migration_offer.send", "case.migration_offer", "offer", "send"),
  ...[
    ["migration_offer.send_enrolled", "facts.agentEnrolled", "facts.trueValue"],
    ["migration_offer.send_home_empty", "facts.homeEmpty", "facts.trueValue"],
    ["migration_offer.send_within_caps", "facts.withinCaps", "facts.trueValue"],
  ].map(([id, left, right]) => inv(id, "case.migration_offer", "same", left, right, when("send"))),
  // The hold a `send` gives the Mac (the initiator's starts the migration's clock).
  inv("migration_offer.send_hold_window", "case.migration_offer", "le", "expect.holdUntil", ["receivedAt"], { offset: P11.migration_hold_ms, ...when("send") }),
  inv("migration_offer.send_hold_ahead", "case.migration_offer", "le", "receivedAt", ["expect.holdUntil"], when("send")),
  inv("migration_upload.staged_bytes", "case.migration_upload", "eq", "facts.receivedBytes", ["offer.archive.bytes"], when("staged")),
  inv("migration_upload.staged_sha256", "case.migration_upload", "same", "facts.receivedSha256", "offer.archive.sha256", when("staged")),
  ...[
    ["migration_request.offer_pinned", "facts.kidPinned", "facts.trueValue"],
    ["migration_request.offer_signature", "facts.signatureValid", "facts.trueValue"],
    ["migration_request.offer_target", "request.body.targetDeviceServiceId", "device.deviceServiceId"],
    ["migration_request.offer_connection", "request.body.connectionId", "device.connectionId"],
    ["migration_request.offer_enrollment", "request.body.enrollmentEpoch", "device.enrollmentEpoch"],
    ["migration_request.offer_account", "request.body.accountEpoch", "device.accountEpoch"],
    ["migration_request.offer_local_home", "facts.hasLocalHome", "facts.trueValue"],
  ].map(([id, left, right]) => inv(id, "case.migration_request", "same", left, right, when("offer"))),
  inv("migration_request.offer_unexpired", "case.migration_request", "le", "device.receivedAt", ["request.body.expiresAt"], when("offer")),
  ...boundChecks("migration_choose.accepted", "case.migration_choose", "choose", "accepted"),
  ...[
    ["migration_choose.accepted_migration", "choose.body.migrationId", "migration.migrationId"],
    ["migration_choose.accepted_agent", "choose.body.agentPrincipal", "migration.agentPrincipal"],
    ["migration_choose.accepted_initiator", "choose.body.deviceServiceId", "migration.initiator"],
    ["migration_choose.accepted_reported", "migration.state", "facts.reportedValue"],
    ["migration_choose.accepted_report", "choose.body.reportSha256", "migration.reportSha256"],
    ["migration_choose.accepted_drops", "facts.dropAllowed", "facts.trueValue"],
    ["migration_choose.accepted_take_other", "facts.takeOtherAllowed", "facts.trueValue"],
  ].map(([id, left, right]) => inv(id, "case.migration_choose", "same", left, right, when("accepted"))),
  inv("migration_choose.accepted_unexpired", "case.migration_choose", "le", "receivedAt", ["migration.reportExpiresAt"], when("accepted")),
  inv("migration_report.reported_earliest_hold", "case.migration_report", "same", "expect.holdUntil", "facts.earliestHoldUntil", when("reported")),
  inv("migration_report.reported_within_hold", "case.migration_report", "le", "expect.expiresAt", ["facts.earliestHoldUntil"],
    { offset: -P11.migration_commit_ms, ...when("reported") }),
  inv("migration_report.reported_window", "case.migration_report", "le", "expect.expiresAt", ["issuedAt"], { offset: P11.migration_decide_ms, ...when("reported") }),
  // Strictly after issue: a report that leaves the owner no time is not sent (the migration expires).
  inv("migration_report.reported_time_left", "case.migration_report", "le", "issuedAt", ["expect.expiresAt"], { offset: -1, ...when("reported") }),
  ...boundChecks("migration_cancel.abandoned", "case.migration_cancel", "cancel", "abandoned"),
  ...[
    ["migration_cancel.abandoned_migration", "cancel.body.migrationId", "migration.migrationId"],
    ["migration_cancel.abandoned_agent", "cancel.body.agentPrincipal", "migration.agentPrincipal"],
    ["migration_cancel.abandoned_participant", "facts.participant", "facts.trueValue"],
    ["migration_cancel.abandoned_cancellable", "facts.cancellable", "facts.trueValue"],
  ].map(([id, left, right]) => inv(id, "case.migration_cancel", "same", left, right, when("abandoned"))),
];

const MACHINES11 = {
  migration: {
    states: MIGRATION_STATES, initial: ["collecting"], terminal: ["committed", "failed", "abandoned"],
    transitions: [
      ["collecting", "reconciling", "initiator_and_other_staged"], ["collecting", "reported", "initiator_staged_alone"],
      ["collecting", "abandoned", "cancelled"], ["collecting", "abandoned", "expired"],
      ["reconciling", "reported", "reconciled"], ["reconciling", "failed", "reconcile_failed"],
      ["reconciling", "abandoned", "cancelled"], ["reconciling", "abandoned", "expired"],
      ["reported", "reported", "choice_refused"], ["reported", "committing", "chosen"],
      ["reported", "abandoned", "cancelled"], ["reported", "abandoned", "expired"],
      ["committing", "committed", "learned"], ["committing", "failed", "home_exists"], ["committing", "failed", "commit_failed"],
    ],
  },
  migration_snapshot: {
    states: ["offered", "receiving", "staged", "refused", "discarded"], initial: ["offered"],
    terminal: ["staged", "refused", "discarded"],
    transitions: [
      ["offered", "receiving", "send"], ["offered", "refused", "refused"], ["receiving", "staged", "verified"],
      ["receiving", "refused", "mismatch"], ["receiving", "discarded", "connection_lost"], ["receiving", "discarded", "cancelled"],
    ],
  },
};

// ------------------------------------------------------------------ reference checks
//
// The controller's (offer, upload, choose) and the device's (request) check orders, as the README
// states them. The builder re-derives every case's expected outcome from these and refuses a pack
// whose accepted case disagrees, or whose "accepted anyway" reject agrees.

/** The first four checks of every device migration frame: signature, device, connection, epochs. */
function boundFrameRefusal(conn, signed, type) {
  const b = signed.body;
  if (signed.kid !== conn.identityKey.kid || !verifyP256(conn.identityKey.publicKey, deviceSignedBytes(type, b), signed.sig)) return "bad_signature";
  if (b.deviceServiceId !== conn.deviceServiceId) return "wrong_device";
  if (b.connectionId !== conn.connectionId) return "stale_connection";
  if (b.enrollmentEpoch !== conn.enrollmentEpoch) return "stale_enrollment";
  if (b.accountEpoch !== conn.accountEpoch) return "stale_account_epoch";
  return null;
}

export function migrationOfferVerdict(c) {
  const b = c.offer.body;
  const refused = (refusal) => ({ outcome: "refused", refusal });
  const bound = boundFrameRefusal(c.connection, c.offer, "MigrationOffer");
  if (bound) return refused(bound);
  const agent = c.agents.find((a) => a.agentPrincipal === b.agentPrincipal && a.agentUserId === b.agentUserId);
  if (!agent || agent.ownerUserId !== c.connection.ownerUserId || agent.cloudEnrollment !== "trusted") return refused("not_enrolled");
  if (agent.homeGeneration !== 0) return refused("home_exists");
  if (b.archive.bytes > P11.migration_archive_max_bytes || b.archive.files > P11.migration_files_max) return refused("too_large");
  const m = c.migrations.find((x) => x.migrationId === b.migrationId);
  // An initiator's offer opens the migration and starts its one hold; every later `send` repeats it.
  if (!m) return b.role === "initiator" ? { outcome: "send", holdUntil: c.receivedAt + P11.migration_hold_ms } : refused("not_requested");
  if (m.agentPrincipal !== b.agentPrincipal || m.state !== "collecting") return refused("migration_closed");
  if (m.staged.includes(b.deviceServiceId)) return refused("duplicate");
  const isInitiator = m.initiator === b.deviceServiceId;
  if (b.role === "initiator" ? !isInitiator : isInitiator || !m.requested.includes(b.deviceServiceId)) return refused("not_requested");
  // One of the snapshot slots is always the initiator's: participants share the rest.
  const participantsStaged = m.staged.filter((d) => d !== m.initiator).length;
  if (!isInitiator && participantsStaged >= P11.migration_snapshots_max - 1) return refused("too_many_snapshots");
  return { outcome: "send", holdUntil: m.holdUntil };
}

export function migrationUploadVerdict(c) {
  const refused = (refusal) => ({ outcome: "refused", refusal });
  const parts = [];
  let next = 0;
  for (const chunk of c.chunks) {
    const h = chunk.header;
    const data = Buffer.from(chunk.bytes, "base64url");
    if (h.migrationId !== c.offer.migrationId || h.offset !== next || h.size !== data.length) return refused("chunk_invalid");
    if (next + h.size > c.offer.archive.bytes) return refused("size_mismatch");
    parts.push(data);
    next += h.size;
  }
  if (next !== c.offer.archive.bytes) return refused("size_mismatch");
  if (sha256Hex(Buffer.concat(parts)) !== c.offer.archive.sha256) return refused("hash_mismatch");
  return { outcome: "staged" };
}

export function migrationRequestVerdict(c) {
  const ignored = (reason) => ({ outcome: "ignored", reason });
  const d = c.device;
  const b = c.request.body;
  if (!d.pinnedControllerKeys.includes(c.request.kid)) return ignored("unpinned_controller_key");
  if (!verifyFrame(c.request, d.controllerKeys)) return ignored("bad_signature");
  if (b.targetDeviceServiceId !== d.deviceServiceId) return ignored("wrong_device");
  if (b.connectionId !== d.connectionId) return ignored("stale_connection");
  if (b.enrollmentEpoch !== d.enrollmentEpoch) return ignored("stale_enrollment");
  if (b.accountEpoch !== d.accountEpoch) return ignored("stale_account_epoch");
  if (d.receivedAt > b.expiresAt) return ignored("expired");
  return d.localAgents.includes(b.agentUserId) ? { outcome: "offer" } : { outcome: "decline", reason: "no_local_home" };
}

/** The paths an owner may drop: one-sided files, and `skills/<name>` for a reported skill copy. */
export function droppable(report) {
  if (!report) return new Set();
  return new Set([...report.oneSided.map((entry) => entry.path),
    ...[...report.skills.onlyBase, ...report.skills.onlyOther, ...report.skills.bothKept.map((pair) => pair.otherName)].map((name) => `skills/${name}`)]);
}

/** The paths an owner may take from the other Mac: the report's `replaced` files. */
export function takeable(report) {
  return new Set(report ? report.replaced.map((entry) => entry.path) : []);
}

export function migrationChooseVerdict(c) {
  const refused = (reason) => ({ outcome: "refused", reason });
  const b = c.choose.body;
  const m = c.migration;
  const bound = boundFrameRefusal(c.connection, c.choose, "MigrationChoose");
  if (bound) return refused(bound);
  if (b.migrationId !== m.migrationId || b.agentPrincipal !== m.agentPrincipal) return refused("unknown_migration");
  if (b.deviceServiceId !== m.initiator) return refused("not_initiator");
  if (m.state !== "reported") return refused("wrong_state");
  // The controller's own clock: a choice that arrives after the report's expiresAt is refused even
  // if the migration has not yet moved to `abandoned` (`decidedAt` is the Mac's claim, not checked).
  if (c.receivedAt > m.reportExpiresAt) return refused("expired");
  if (b.reportSha256 !== m.reportSha256) return refused("stale_report");
  const allowed = droppable(m.report);
  if (!b.drop.every((path) => allowed.has(path))) return refused("invalid_choice");
  const takeOther = takeable(m.report);
  if (!b.takeOther.every((path) => takeOther.has(path))) return refused("invalid_choice");
  return { outcome: "accepted" };
}

/**
 * The controller's report timing: the owner may choose until the earlier of `issuedAt +
 * migration_decide_ms` and the earliest staged Mac's `holdUntil - migration_commit_ms`; with no
 * time left the migration is abandoned (`expired`) and no report is sent.
 */
export function migrationReportVerdict(c) {
  const earliest = Math.min(...c.migration.staged.map((entry) => entry.holdUntil));
  const expiresAt = Math.min(c.issuedAt + P11.migration_decide_ms, earliest - P11.migration_commit_ms);
  if (expiresAt <= c.issuedAt) return { outcome: "abandoned", reason: "expired" };
  return { outcome: "reported", expiresAt, holdUntil: earliest };
}

/** A cancel abandons a migration only before the owner's choice is accepted. */
export const CANCELLABLE = ["collecting", "reconciling", "reported"];

export function migrationCancelVerdict(c) {
  const refused = (reason) => ({ outcome: "refused", reason });
  const b = c.cancel.body;
  const m = c.migration;
  const bound = boundFrameRefusal(c.connection, c.cancel, "MigrationCancel");
  if (bound) return refused(bound);
  if (b.migrationId !== m.migrationId || b.agentPrincipal !== m.agentPrincipal) return refused("unknown_migration");
  if (b.deviceServiceId !== m.initiator && !m.requested.includes(b.deviceServiceId)) return refused("not_participant");
  if (!CANCELLABLE.includes(m.state)) return refused("wrong_state");
  return { outcome: "abandoned" };
}

// ------------------------------------------------------------------ fixtures

const THIRD_MAC = "e9d8c7b6-a5f4-4e3d-9c2b-1a0f9e8d7c6b";
const MINI_CONNECTION = "f1e2d3c4-b5a6-4978-8a6b-5c4d3e2f1a0b";
const OTHER_MIGRATION = "1a2b3c4d-5e6f-4a7b-8c9d-0e1f2a3b4c5d";
const sha = (n) => n.toString(16).padStart(2, "0").repeat(32);
const archive = (n, extra = {}) => ({ v: 1, sha256: sha(n), bytes: 4194304 + n, files: 37, ...extra });
const ctrlKeys = { pinnedControllerKeys: [kid("controller.active")], controllerKeys: [{ kid: kid("controller.active"), publicKey: spkiB64u("controller.active") }] };

const macbookConnection = (extra = {}) => ({ ownerUserId: ID.owner, deviceServiceId: ID.macbook,
  identityKey: { kid: kid("macbook.identity"), publicKey: spkiB64u("macbook.identity") }, enrollmentEpoch: 3, accountEpoch: 7,
  connectionId: ID.connection, ...extra });
const miniConnection = (extra = {}) => ({ ownerUserId: ID.owner, deviceServiceId: ID.mini,
  identityKey: { kid: kid("mini.identity"), publicKey: spkiB64u("mini.identity") }, enrollmentEpoch: 2, accountEpoch: 7,
  connectionId: MINI_CONNECTION, ...extra });
const agentT = (extra = {}) => ({ agentPrincipal: ID.agentPrincipal, agentUserId: ID.agent, ownerUserId: ID.owner,
  cloudEnrollment: "trusted", homeGeneration: 0, ...extra });
const macbookBound = { deviceServiceId: ID.macbook, enrollmentEpoch: 3, accountEpoch: 7, connectionId: ID.connection };
const miniBound = { deviceServiceId: ID.mini, enrollmentEpoch: 2, accountEpoch: 7, connectionId: MINI_CONNECTION };

// The controller receives the MacBook's initiator offer (created at T0 + 120000) a second later:
// the migration opens then, and every Mac of it holds until HOLD_UNTIL.
const OPENED_AT = T0 + 121000;
const HOLD_UNTIL = OPENED_AT + P11.migration_hold_ms;

const offerBody = (extra = {}) => ({ migrationId: ID.migration, agentPrincipal: ID.agentPrincipal, agentUserId: ID.agent,
  ...macbookBound, role: "initiator", archive: archive(0xa1), createdAt: T0 + 120000, ...extra });
const miniOfferBody = (extra = {}) => offerBody({ ...miniBound, role: "participant", archive: archive(0xb2), createdAt: T0 + 150000, ...extra });
const openMigration = (extra = {}) => ({ migrationId: ID.migration, agentPrincipal: ID.agentPrincipal, initiator: ID.macbook,
  state: "collecting", requested: [ID.mini], staged: [ID.macbook], holdUntil: HOLD_UNTIL, ...extra });

function offerCase(name, { connection = macbookConnection(), agents = [agentT()], migrations = [], body = offerBody(),
  signer = "macbook.identity", tamper, receivedAt = body.createdAt + 1000, expect }) {
  let offer = envelope("MigrationOffer", body, signer);
  if (tamper) offer = tamper(offer);
  const b = offer.body;
  const agent = agents.find((a) => a.agentPrincipal === b.agentPrincipal && a.agentUserId === b.agentUserId);
  const facts = {
    signatureValid: offer.kid === connection.identityKey.kid &&
      verifyP256(connection.identityKey.publicKey, deviceSignedBytes("MigrationOffer", b), offer.sig),
    agentEnrolled: agent?.cloudEnrollment === "trusted" && agent?.ownerUserId === connection.ownerUserId,
    homeEmpty: agent?.homeGeneration === 0,
    withinCaps: b.archive.bytes <= P11.migration_archive_max_bytes && b.archive.files <= P11.migration_files_max,
    trueValue: true, falseValue: false,
  };
  return { name, connection, agents, migrations, offer, receivedAt, facts, expect };
}

// A tiny archive in `hermes_cli.atum_home export`'s format: one JSON header line, then the bytes.
const SOUL = utf8("I am T, the owner's assistant.\n");
const TINY_ARCHIVE = Buffer.concat([utf8(`${JSON.stringify({ files: [{ kind: "file", mode: 384, path: "SOUL.md", sha256: sha256Hex(SOUL),
  size: SOUL.length }], hermes: { stateDbUserVersion: 12, version: "0.11.0" }, schedules: [], skipped: [], v: 1 })}\n`), SOUL]);
function uploadCase(name, { offer = { migrationId: ID.migration, archive: { v: 1, sha256: sha256Hex(TINY_ARCHIVE), bytes: TINY_ARCHIVE.length, files: 1 } },
  chunks, expect }) {
  const received = Buffer.concat(chunks.map((chunk) => Buffer.from(chunk.bytes, "base64url")));
  return { name, offer, chunks, facts: { receivedBytes: received.length, receivedSha256: sha256Hex(received) }, expect };
}
const chunkOf = (bytes, offset, extra = {}) => ({ header: { migrationId: ID.migration, offset, size: bytes.length, ...extra.header }, bytes: b64u(bytes) });

function requestCase(name, { device = {}, body = {}, signer = "controller.active", tamper, expect }) {
  const deviceState = { ...miniBound, ...ctrlKeys, localAgents: [ID.agent], receivedAt: T0 + 126000, ...device };
  let request = envelope("MigrationRequest", { migrationId: ID.migration, agentPrincipal: ID.agentPrincipal, agentUserId: ID.agent,
    initiatorDeviceServiceId: ID.macbook, targetDeviceServiceId: ID.mini, enrollmentEpoch: 2, accountEpoch: 7, connectionId: MINI_CONNECTION,
    issuedAt: T0 + 125000, expiresAt: T0 + 125000 + P11.migration_wait_ms, holdUntil: HOLD_UNTIL, ...body }, signer);
  if (tamper) request = tamper(request);
  const facts = { signatureValid: verifyFrame(request, deviceState.controllerKeys), kidPinned: deviceState.pinnedControllerKeys.includes(request.kid),
    hasLocalHome: deviceState.localAgents.includes(request.body.agentUserId), trueValue: true, falseValue: false };
  return { name, device: deviceState, request, facts, expect };
}

export const RECONCILE_REPORT = {
  base: ID.macbook, other: ID.mini,
  sessions: { merged: true, added: 14, skipped: 2 },
  memories: [{ path: "memories/MEMORY.md", addedFromOther: 3 }, { path: "memories/USER.md", addedFromOther: 1 }],
  skills: { bothKept: [{ name: "notes", otherName: "notes.mini" }], onlyBase: ["morning-brief"], onlyOther: ["receipts"] },
  oneSided: [{ path: "memories/projects/atum.md", side: "other", default: "keep" }, { path: "kanban.db", side: "base", default: "keep" }],
  replaced: [{ path: "SOUL.md", kept: "base" }, { path: "projects.db", kept: "base" }],
  omitted: 0,
};
export const reportSha256 = (report) => sha256Hex(utf8(canonicalJson(report)));
// The two-Mac report of migration-report.frame.json is issued at T0 + 300000.
const REPORT_EXPIRES_AT = T0 + 300000 + P11.migration_decide_ms;

function chooseCase(name, { connection = macbookConnection(), migration = {}, body = {}, signer = "macbook.identity", receivedAt = T0 + 361000,
  tamper, expect }) {
  const m = { migrationId: ID.migration, agentPrincipal: ID.agentPrincipal, initiator: ID.macbook, state: "reported",
    reportSha256: reportSha256(RECONCILE_REPORT), report: RECONCILE_REPORT, reportExpiresAt: REPORT_EXPIRES_AT, ...migration };
  let choose = envelope("MigrationChoose", { migrationId: ID.migration, agentPrincipal: ID.agentPrincipal, ...macbookBound,
    reportSha256: reportSha256(RECONCILE_REPORT), drop: ["skills/receipts"], takeOther: [], decidedAt: T0 + 360000, ...body }, signer);
  if (tamper) choose = tamper(choose);
  const facts = {
    signatureValid: choose.kid === connection.identityKey.kid &&
      verifyP256(connection.identityKey.publicKey, deviceSignedBytes("MigrationChoose", choose.body), choose.sig),
    dropAllowed: choose.body.drop.every((path) => droppable(m.report).has(path)),
    takeOtherAllowed: choose.body.takeOther.every((path) => takeable(m.report).has(path)),
    reportedValue: "reported", trueValue: true, falseValue: false,
  };
  return { name, connection, migration: m, choose, receivedAt, facts, expect };
}

function reportCase(name, { staged = [{ deviceServiceId: ID.macbook, holdUntil: HOLD_UNTIL }, { deviceServiceId: ID.mini, holdUntil: HOLD_UNTIL }],
  issuedAt = T0 + 300000, expect }) {
  return { name, migration: { migrationId: ID.migration, agentPrincipal: ID.agentPrincipal, initiator: ID.macbook,
    state: staged.length === 2 ? "reconciling" : "collecting", staged }, issuedAt,
    facts: { earliestHoldUntil: Math.min(...staged.map((entry) => entry.holdUntil)) }, expect };
}

function cancelCase(name, { connection = macbookConnection(), migration = {}, body = {}, signer = "macbook.identity", tamper, expect }) {
  const m = { migrationId: ID.migration, agentPrincipal: ID.agentPrincipal, initiator: ID.macbook, requested: [ID.mini], state: "reported",
    ...migration };
  let cancel = envelope("MigrationCancel", { migrationId: ID.migration, agentPrincipal: ID.agentPrincipal, ...macbookBound,
    reason: "owner_cancelled", ...body }, signer);
  if (tamper) cancel = tamper(cancel);
  const b = cancel.body;
  const facts = {
    signatureValid: cancel.kid === connection.identityKey.kid &&
      verifyP256(connection.identityKey.publicKey, deviceSignedBytes("MigrationCancel", b), cancel.sig),
    participant: b.deviceServiceId === m.initiator || m.requested.includes(b.deviceServiceId),
    cancellable: CANCELLABLE.includes(m.state), trueValue: true, falseValue: false,
  };
  return { name, connection, migration: m, cancel, facts, expect };
}

/** The largest report frame the caps allow, with every string at its byte limit and every byte escaped. */
function assertWorstCaseReportFits() {
  const path = "\\".repeat(512); // 512 bytes (agent-home's path cap), each escaped to two in JSON
  const skill = "\\".repeat(255);
  const report = { base: ID.macbook, other: ID.mini,
    sessions: { merged: false, added: 9007199254740991, skipped: 9007199254740991, reason: "schema_differs" },
    memories: Array.from({ length: REPORT_CAPS.memories }, () => ({ path, addedFromOther: 1000000 })),
    skills: { bothKept: Array.from({ length: REPORT_CAPS.skills }, () => ({ name: skill, otherName: skill })),
      onlyBase: Array.from({ length: REPORT_CAPS.skills }, (_, i) => `${skill.slice(3)}${String(i).padStart(3, "0")}`),
      onlyOther: Array.from({ length: REPORT_CAPS.skills }, (_, i) => `${skill.slice(3)}${String(i).padStart(3, "0")}`) },
    oneSided: Array.from({ length: REPORT_CAPS.oneSided }, () => ({ path, side: "other", default: "keep" })),
    replaced: Array.from({ length: REPORT_CAPS.replaced }, (_, i) => ({ path: `${path.slice(3)}${String(i).padStart(3, "0")}`, kept: "base" })),
    omitted: 20000 };
  const body = { migrationId: ID.migration, agentPrincipal: ID.agentPrincipal,
    snapshots: [{ deviceServiceId: ID.macbook, sha256: sha(1), bytes: ARCHIVE_MAX, files: 20000 }, { deviceServiceId: ID.mini, sha256: sha(2), bytes: ARCHIVE_MAX, files: 20000 }],
    missing: Array.from({ length: 8 }, () => ({ deviceServiceId: THIRD_MAC, reason: "expired" })),
    report, reportSha256: sha(3), issuedAt: 9007199254740991, expiresAt: 9007199254740991, holdUntil: 9007199254740991 };
  const bytes = Buffer.byteLength(JSON.stringify({ v: 1, type: "MigrationReport", body, kid: "k".repeat(43), sig: "s".repeat(86) }), "utf8");
  if (bytes > HUB_MAX_PAYLOAD) throw new Error(`the worst-case MigrationReport is ${bytes} bytes, over the hub's ${HUB_MAX_PAYLOAD}`);
  return bytes;
}

export function buildDeviceService11({ base }) {
  const v1 = buildDeviceService();
  const c1 = v1.contract;
  for (const key of Object.keys(TYPES11)) if (c1.types[key]) throw new Error(`type ${key} already exists in ${BASE_DIR}`);
  for (const key of Object.keys(MESSAGES11)) if (c1.messages[key]) throw new Error(`message ${key} already exists in ${BASE_DIR}`);
  const worstReportBytes = assertWorstCaseReportFits();
  const fx = { ...v1.fixtures };
  const add = (file, message, value, expect = "accept", violation) => {
    if (fx[`fixtures/${file}`]) throw new Error(`fixture ${file} already exists in ${BASE_DIR}`);
    fx[`fixtures/${file}`] = { message, value, expect, ...(violation ? { violation } : {}) };
  };
  const machine = (file, name, steps, expect = "accept") => {
    if (fx[`fixtures/${file}`]) throw new Error(`fixture ${file} already exists in ${BASE_DIR}`);
    fx[`fixtures/${file}`] = { machine: name, value: { steps }, expect, ...(expect === "reject" ? { violation: "transition" } : {}) };
  };
  const send = (holdUntil = HOLD_UNTIL) => ({ outcome: "send", holdUntil });
  const refused = (refusal) => ({ outcome: "refused", refusal });
  const refusedFor = (reason) => ({ outcome: "refused", reason });

  // Frames, one accepted example each (and both report variants).
  const offer = offerBody();
  add("migration-offer.frame.json", "frame.MigrationOffer", envelope("MigrationOffer", offer, "macbook.identity"));
  const request = { migrationId: ID.migration, agentPrincipal: ID.agentPrincipal, agentUserId: ID.agent,
    initiatorDeviceServiceId: ID.macbook, targetDeviceServiceId: ID.mini, enrollmentEpoch: 2, accountEpoch: 7,
    connectionId: MINI_CONNECTION, issuedAt: T0 + 125000, expiresAt: T0 + 125000 + P11.migration_wait_ms, holdUntil: HOLD_UNTIL };
  add("migration-request.frame.json", "frame.MigrationRequest", envelope("MigrationRequest", request, "controller.active"));
  add("migration-offer-participant.frame.json", "frame.MigrationOffer", envelope("MigrationOffer", miniOfferBody(), "mini.identity"));
  add("migration-decline.frame.json", "frame.MigrationDecline", envelope("MigrationDecline",
    { migrationId: ID.migration, agentPrincipal: ID.agentPrincipal, ...miniBound, reason: "no_local_home" }, "mini.identity"));
  add("migration-ack-send.frame.json", "frame.MigrationAck", envelope("MigrationAck",
    { migrationId: ID.migration, deviceServiceId: ID.macbook, outcome: "send", holdUntil: HOLD_UNTIL }, "controller.active"));
  add("migration-ack-staged.frame.json", "frame.MigrationAck", envelope("MigrationAck",
    { migrationId: ID.migration, deviceServiceId: ID.macbook, outcome: "staged", sha256: offer.archive.sha256, bytes: offer.archive.bytes }, "controller.active"));
  add("migration-ack-refused.frame.json", "frame.MigrationAck", envelope("MigrationAck",
    { migrationId: ID.migration, deviceServiceId: ID.macbook, outcome: "refused", refusal: "hash_mismatch" }, "controller.active"));
  add("migration-chunk.header.json", "migration_chunk.header", { migrationId: ID.migration, offset: 1048000, size: 1048000 });
  const snapshots = [
    { deviceServiceId: ID.macbook, sha256: offer.archive.sha256, bytes: offer.archive.bytes, files: offer.archive.files },
    { deviceServiceId: ID.mini, sha256: sha(0xb2), bytes: 4194304 + 0xb2, files: 37 },
  ];
  const twoMacReport = { migrationId: ID.migration, agentPrincipal: ID.agentPrincipal, snapshots, missing: [],
    report: RECONCILE_REPORT, reportSha256: reportSha256(RECONCILE_REPORT), issuedAt: T0 + 300000, expiresAt: T0 + 300000 + P11.migration_decide_ms,
    holdUntil: HOLD_UNTIL };
  add("migration-report.frame.json", "frame.MigrationReport", envelope("MigrationReport", twoMacReport, "controller.active"));
  const oneMacReport = { migrationId: ID.migration, agentPrincipal: ID.agentPrincipal, snapshots: [snapshots[0]],
    missing: [{ deviceServiceId: ID.mini, reason: "offline" }], report: null, reportSha256: null,
    issuedAt: T0 + 730000, expiresAt: T0 + 730000 + P11.migration_decide_ms, holdUntil: HOLD_UNTIL };
  add("migration-report-one-mac.frame.json", "frame.MigrationReport", envelope("MigrationReport", oneMacReport, "controller.active"));
  const choose = { migrationId: ID.migration, agentPrincipal: ID.agentPrincipal, ...macbookBound,
    reportSha256: reportSha256(RECONCILE_REPORT), drop: ["skills/receipts"], takeOther: ["SOUL.md"], decidedAt: T0 + 360000 };
  add("migration-choose.frame.json", "frame.MigrationChoose", envelope("MigrationChoose", choose, "macbook.identity"));
  add("migration-cancel.frame.json", "frame.MigrationCancel", envelope("MigrationCancel",
    { migrationId: ID.migration, agentPrincipal: ID.agentPrincipal, ...macbookBound, reason: "owner_cancelled" }, "macbook.identity"));
  add("migration-result-committed.frame.json", "frame.MigrationResult", envelope("MigrationResult",
    { migrationId: ID.migration, agentPrincipal: ID.agentPrincipal, outcome: "committed", homeGeneration: 1, manifestSha256: sha(0x21) }, "controller.active"));
  add("migration-result-refused.frame.json", "frame.MigrationResult", envelope("MigrationResult",
    { migrationId: ID.migration, agentPrincipal: ID.agentPrincipal, outcome: "refused", reason: "stale_report" }, "controller.active"));
  add("migration-result-failed.frame.json", "frame.MigrationResult", envelope("MigrationResult",
    { migrationId: ID.migration, agentPrincipal: ID.agentPrincipal, outcome: "failed", reason: "home_exists" }, "controller.active"));

  // Structural rejects.
  add("migration-offer-archive-v2.frame.json", "frame.MigrationOffer",
    envelope("MigrationOffer", offerBody({ archive: archive(0xa1, { v: 2 }) }), "macbook.identity"), "reject", "const");
  add("migration-request-too-long.frame.json", "frame.MigrationRequest",
    envelope("MigrationRequest", { ...request, expiresAt: request.issuedAt + P11.migration_wait_ms + 1 }, "controller.active"), "reject", "invariant");
  add("migration-request-hold-too-long.frame.json", "frame.MigrationRequest",
    envelope("MigrationRequest", { ...request, holdUntil: request.issuedAt + P11.migration_hold_ms + 1 }, "controller.active"), "reject", "invariant");
  add("migration-request-hold-before-expiry.frame.json", "frame.MigrationRequest",
    envelope("MigrationRequest", { ...request, holdUntil: request.expiresAt - 1 }, "controller.active"), "reject", "invariant");
  add("migration-report-two-macs-no-report.frame.json", "frame.MigrationReport",
    envelope("MigrationReport", { ...twoMacReport, report: null, reportSha256: null }, "controller.active"), "reject", "variant");
  add("migration-report-too-long.frame.json", "frame.MigrationReport",
    envelope("MigrationReport", { ...twoMacReport, expiresAt: twoMacReport.issuedAt + P11.migration_decide_ms + 1 }, "controller.active"), "reject", "invariant");
  add("migration-report-past-hold.frame.json", "frame.MigrationReport",
    envelope("MigrationReport", { ...twoMacReport, holdUntil: twoMacReport.expiresAt + P11.migration_commit_ms - 1 }, "controller.active"), "reject", "invariant");
  add("migration-report-replaced-twice.frame.json", "frame.MigrationReport", envelope("MigrationReport", { ...twoMacReport,
    report: { ...RECONCILE_REPORT, replaced: [{ path: "SOUL.md", kept: "base" }, { path: "SOUL.md", kept: "base" }] } }, "controller.active"), "reject", "variant");
  add("migration-choose-drop-twice.frame.json", "frame.MigrationChoose",
    envelope("MigrationChoose", { ...choose, drop: ["skills/receipts", "skills/receipts"] }, "macbook.identity"), "reject", "unique");
  add("migration-choose-take-other-twice.frame.json", "frame.MigrationChoose",
    envelope("MigrationChoose", { ...choose, takeOther: ["SOUL.md", "SOUL.md"] }, "macbook.identity"), "reject", "unique");
  add("migration-cancel-unbound.frame.json", "frame.MigrationCancel", envelope("MigrationCancel",
    { migrationId: ID.migration, agentPrincipal: ID.agentPrincipal, deviceServiceId: ID.macbook, reason: "owner_cancelled" }, "macbook.identity"), "reject", "missing");
  add("migration-chunk-too-big.header.json", "migration_chunk.header",
    { migrationId: ID.migration, offset: 0, size: P11.migration_chunk_max_bytes + 1 }, "reject", "bound");
  add("migration-offer-names-credential.frame.json", "frame.MigrationOffer",
    (() => { const f = envelope("MigrationOffer", offer, "macbook.identity"); return { ...f, body: { ...f.body, credential: "x" } }; })(),
    "reject", "forbidden_field");

  // The controller's offer check (README "Admitting an offer").
  add("migration-offer-initiator.case.json", "case.migration_offer", offerCase("migration-offer-initiator", { expect: send() }));
  add("migration-offer-participant.case.json", "case.migration_offer", offerCase("migration-offer-participant", {
    connection: miniConnection(), migrations: [openMigration()], body: miniOfferBody(), signer: "mini.identity", expect: send() }));
  add("migration-offer-reoffer-after-drop.case.json", "case.migration_offer", offerCase("migration-offer-reoffer-after-drop", {
    migrations: [openMigration({ staged: [] })], body: offerBody({ createdAt: T0 + 180000 }), expect: send() }));
  add("migration-offer-initiator-after-participant.case.json", "case.migration_offer", offerCase("migration-offer-initiator-after-participant", {
    migrations: [openMigration({ staged: [ID.mini] })], body: offerBody({ createdAt: T0 + 180000 }), expect: send() }));
  add("migration-offer-bad-signature.case.json", "case.migration_offer", offerCase("migration-offer-bad-signature", {
    tamper: (f) => ({ ...f, sig: damage(f.sig) }), expect: refused("bad_signature") }));
  add("migration-offer-other-key.case.json", "case.migration_offer", offerCase("migration-offer-other-key", {
    signer: "macbook.approval", expect: refused("bad_signature") }));
  add("migration-offer-wrong-device.case.json", "case.migration_offer", offerCase("migration-offer-wrong-device", {
    body: offerBody({ deviceServiceId: ID.mini }), expect: refused("wrong_device") }));
  add("migration-offer-stale-connection.case.json", "case.migration_offer", offerCase("migration-offer-stale-connection", {
    body: offerBody({ connectionId: ID.oldConnection }), expect: refused("stale_connection") }));
  add("migration-offer-stale-enrollment.case.json", "case.migration_offer", offerCase("migration-offer-stale-enrollment", {
    body: offerBody({ enrollmentEpoch: 2 }), expect: refused("stale_enrollment") }));
  add("migration-offer-stale-account-epoch.case.json", "case.migration_offer", offerCase("migration-offer-stale-account-epoch", {
    connection: macbookConnection({ accountEpoch: 8 }), expect: refused("stale_account_epoch") }));
  add("migration-offer-not-enrolled.case.json", "case.migration_offer", offerCase("migration-offer-not-enrolled", {
    agents: [agentT({ cloudEnrollment: "awaiting_trust" })], expect: refused("not_enrolled") }));
  add("migration-offer-unknown-agent.case.json", "case.migration_offer", offerCase("migration-offer-unknown-agent", {
    body: offerBody({ agentPrincipal: ID.otherAgentPrincipal, agentUserId: ID.otherAgent }), expect: refused("not_enrolled") }));
  add("migration-offer-other-owners-agent.case.json", "case.migration_offer", offerCase("migration-offer-other-owners-agent", {
    agents: [agentT({ ownerUserId: ID.otherOwner })], expect: refused("not_enrolled") }));
  add("migration-offer-home-exists.case.json", "case.migration_offer", offerCase("migration-offer-home-exists", {
    agents: [agentT({ homeGeneration: 3 })], expect: refused("home_exists") }));
  add("migration-offer-too-large.case.json", "case.migration_offer", offerCase("migration-offer-too-large", {
    body: offerBody({ archive: archive(0xa1, { bytes: P11.migration_archive_max_bytes + 1 }) }), expect: refused("too_large") }));
  add("migration-offer-not-requested.case.json", "case.migration_offer", offerCase("migration-offer-not-requested", {
    connection: miniConnection(), body: miniOfferBody(), signer: "mini.identity", expect: refused("not_requested") }));
  add("migration-offer-closed.case.json", "case.migration_offer", offerCase("migration-offer-closed", {
    connection: miniConnection(), migrations: [openMigration({ state: "reported" })], body: miniOfferBody(), signer: "mini.identity",
    expect: refused("migration_closed") }));
  add("migration-offer-duplicate.case.json", "case.migration_offer", offerCase("migration-offer-duplicate", {
    migrations: [openMigration()], body: offerBody({ createdAt: T0 + 180000 }), expect: refused("duplicate") }));
  add("migration-offer-too-many.case.json", "case.migration_offer", offerCase("migration-offer-too-many", {
    connection: miniConnection({ deviceServiceId: THIRD_MAC }), migrations: [openMigration({ requested: [ID.mini, THIRD_MAC], staged: [ID.macbook, ID.mini] })],
    body: miniOfferBody({ deviceServiceId: THIRD_MAC }), signer: "mini.identity", expect: refused("too_many_snapshots") }));
  add("migration-offer-initiator-slot-reserved.case.json", "case.migration_offer", offerCase("migration-offer-initiator-slot-reserved", {
    connection: miniConnection({ deviceServiceId: THIRD_MAC }), migrations: [openMigration({ requested: [ID.mini, THIRD_MAC], staged: [ID.mini] })],
    body: miniOfferBody({ deviceServiceId: THIRD_MAC }), signer: "mini.identity", expect: refused("too_many_snapshots") }));
  add("migration-offer-home-accepted.case.json", "case.migration_offer", offerCase("an offer accepted for an agent that has a home", {
    agents: [agentT({ homeGeneration: 3 })], expect: send() }), "reject", "invariant");
  add("migration-offer-hold-too-long.case.json", "case.migration_offer", offerCase("an initiator held past one migration's deadlines", {
    expect: send(HOLD_UNTIL + 1) }), "reject", "invariant");
  add("migration-offer-hold-ended.case.json", "case.migration_offer", offerCase("a send whose hold ended before the offer arrived", {
    expect: send(OPENED_AT - 1) }), "reject", "invariant");

  // The controller's byte check (README "Chunks").
  const [head, tail] = [TINY_ARCHIVE.subarray(0, 64), TINY_ARCHIVE.subarray(64)];
  add("migration-upload-staged.case.json", "case.migration_upload", uploadCase("migration-upload-staged", {
    chunks: [chunkOf(head, 0), chunkOf(tail, 64)], expect: { outcome: "staged" } }));
  add("migration-upload-short.case.json", "case.migration_upload", uploadCase("migration-upload-short", {
    chunks: [chunkOf(head, 0)], expect: refused("size_mismatch") }));
  add("migration-upload-over.case.json", "case.migration_upload", uploadCase("migration-upload-over", {
    chunks: [chunkOf(head, 0), chunkOf(tail, 64), chunkOf(utf8("!"), TINY_ARCHIVE.length)], expect: refused("size_mismatch") }));
  const altered = Buffer.from(tail); altered[altered.length - 2] ^= 0x01;
  add("migration-upload-hash-mismatch.case.json", "case.migration_upload", uploadCase("migration-upload-hash-mismatch", {
    chunks: [chunkOf(head, 0), chunkOf(altered, 64)], expect: refused("hash_mismatch") }));
  add("migration-upload-out-of-order.case.json", "case.migration_upload", uploadCase("migration-upload-out-of-order", {
    chunks: [chunkOf(tail, 64), chunkOf(head, 0)], expect: refused("chunk_invalid") }));
  add("migration-upload-other-migration.case.json", "case.migration_upload", uploadCase("migration-upload-other-migration", {
    chunks: [chunkOf(head, 0), chunkOf(tail, 64, { header: { migrationId: OTHER_MIGRATION } })], expect: refused("chunk_invalid") }));
  add("migration-upload-size-lies.case.json", "case.migration_upload", uploadCase("migration-upload-size-lies", {
    chunks: [chunkOf(head, 0), chunkOf(tail, 64, { header: { size: tail.length + 1 } })], expect: refused("chunk_invalid") }));
  add("migration-upload-altered-staged.case.json", "case.migration_upload", uploadCase("bytes that do not match the offer staged", {
    chunks: [chunkOf(head, 0), chunkOf(altered, 64)], expect: { outcome: "staged" } }), "reject", "invariant");

  // The device's request check (README "Other Macs").
  add("migration-request-offer.case.json", "case.migration_request", requestCase("migration-request-offer", { expect: { outcome: "offer" } }));
  add("migration-request-no-local-home.case.json", "case.migration_request", requestCase("migration-request-no-local-home", {
    device: { localAgents: [ID.otherAgent] }, expect: { outcome: "decline", reason: "no_local_home" } }));
  const ignored = (reason) => ({ outcome: "ignored", reason });
  add("migration-request-unpinned-key.case.json", "case.migration_request", requestCase("migration-request-unpinned-key", {
    signer: "foreign.ed25519", expect: ignored("unpinned_controller_key") }));
  add("migration-request-bad-signature.case.json", "case.migration_request", requestCase("migration-request-bad-signature", {
    tamper: (f) => ({ ...f, sig: damage(f.sig) }), expect: ignored("bad_signature") }));
  add("migration-request-other-target.case.json", "case.migration_request", requestCase("migration-request-other-target", {
    body: { targetDeviceServiceId: THIRD_MAC }, expect: ignored("wrong_device") }));
  add("migration-request-stale-connection.case.json", "case.migration_request", requestCase("migration-request-stale-connection", {
    body: { connectionId: ID.oldConnection }, expect: ignored("stale_connection") }));
  add("migration-request-expired.case.json", "case.migration_request", requestCase("migration-request-expired", {
    device: { receivedAt: T0 + 125000 + P11.migration_wait_ms + 1 }, expect: ignored("expired") }));
  add("migration-request-expired-offered.case.json", "case.migration_request", requestCase("an expired request answered with an offer", {
    device: { receivedAt: T0 + 125000 + P11.migration_wait_ms + 1 }, expect: { outcome: "offer" } }), "reject", "invariant");

  // The controller's choice check (README "Choices").
  const accepted = { outcome: "accepted" };
  add("migration-choose-accepted.case.json", "case.migration_choose", chooseCase("migration-choose-accepted", { expect: accepted }));
  add("migration-choose-keep-everything.case.json", "case.migration_choose", chooseCase("migration-choose-keep-everything", {
    body: { drop: [] }, expect: accepted }));
  add("migration-choose-one-mac.case.json", "case.migration_choose", chooseCase("migration-choose-one-mac", {
    migration: { reportSha256: null, report: null }, body: { reportSha256: null, drop: [] }, expect: accepted }));
  add("migration-choose-drop-without-report.case.json", "case.migration_choose", chooseCase("migration-choose-drop-without-report", {
    migration: { reportSha256: null, report: null }, body: { reportSha256: null, drop: ["skills/receipts"] }, expect: refusedFor("invalid_choice") }));
  add("migration-choose-unreported-path.case.json", "case.migration_choose", chooseCase("migration-choose-unreported-path", {
    body: { drop: ["memories/MEMORY.md"] }, expect: refusedFor("invalid_choice") }));
  add("migration-choose-stale-report.case.json", "case.migration_choose", chooseCase("migration-choose-stale-report", {
    body: { reportSha256: sha(0x77) }, expect: refusedFor("stale_report") }));
  add("migration-choose-not-initiator.case.json", "case.migration_choose", chooseCase("migration-choose-not-initiator", {
    connection: miniConnection(), body: { ...miniBound }, signer: "mini.identity", expect: refusedFor("not_initiator") }));
  add("migration-choose-wrong-state.case.json", "case.migration_choose", chooseCase("migration-choose-wrong-state", {
    migration: { state: "committing" }, expect: refusedFor("wrong_state") }));
  add("migration-choose-unknown-migration.case.json", "case.migration_choose", chooseCase("migration-choose-unknown-migration", {
    body: { migrationId: OTHER_MIGRATION }, expect: refusedFor("unknown_migration") }));
  add("migration-choose-bad-signature.case.json", "case.migration_choose", chooseCase("migration-choose-bad-signature", {
    tamper: (f) => ({ ...f, sig: damage(f.sig) }), expect: refusedFor("bad_signature") }));
  add("migration-choose-stale-connection.case.json", "case.migration_choose", chooseCase("migration-choose-stale-connection", {
    body: { connectionId: ID.oldConnection }, expect: refusedFor("stale_connection") }));
  add("migration-choose-expired.case.json", "case.migration_choose", chooseCase("migration-choose-expired", {
    receivedAt: REPORT_EXPIRES_AT + 1, expect: refusedFor("expired") }));
  add("migration-choose-unreported-accepted.case.json", "case.migration_choose", chooseCase("a choice that drops an unreported path accepted", {
    body: { drop: ["memories/MEMORY.md"] }, expect: accepted }), "reject", "invariant");
  add("migration-choose-expired-accepted.case.json", "case.migration_choose", chooseCase("a choice received after the report expired accepted", {
    receivedAt: REPORT_EXPIRES_AT + 1, expect: accepted }), "reject", "invariant");
  add("migration-choose-take-other.case.json", "case.migration_choose", chooseCase("migration-choose-take-other", {
    body: { takeOther: ["SOUL.md"] }, expect: accepted }));
  add("migration-choose-take-other-unreplaced.case.json", "case.migration_choose", chooseCase("migration-choose-take-other-unreplaced", {
    body: { takeOther: ["kanban.db"] }, expect: refusedFor("invalid_choice") }));
  add("migration-choose-take-other-without-report.case.json", "case.migration_choose", chooseCase("migration-choose-take-other-without-report", {
    migration: { reportSha256: null, report: null }, body: { reportSha256: null, drop: [], takeOther: ["SOUL.md"] },
    expect: refusedFor("invalid_choice") }));
  add("migration-choose-take-other-unreplaced-accepted.case.json", "case.migration_choose", chooseCase(
    "a choice that takes the other copy of an unreplaced path accepted", { body: { takeOther: ["kanban.db"] }, expect: accepted }),
  "reject", "invariant");

  // The controller's report timing (README "The hold").
  const reported = (expiresAt, holdUntil = HOLD_UNTIL) => ({ outcome: "reported", expiresAt, holdUntil });
  const LATEST_CHOICE = HOLD_UNTIL - P11.migration_commit_ms;
  const earlierMini = [{ deviceServiceId: ID.macbook, holdUntil: HOLD_UNTIL }, { deviceServiceId: ID.mini, holdUntil: HOLD_UNTIL - 1800000 }];
  add("migration-report-decide-window.case.json", "case.migration_report", reportCase("migration-report-decide-window", {
    expect: reported(T0 + 300000 + P11.migration_decide_ms) }));
  add("migration-report-one-mac.case.json", "case.migration_report", reportCase("migration-report-one-mac", {
    staged: [{ deviceServiceId: ID.macbook, holdUntil: HOLD_UNTIL }], issuedAt: T0 + 730000, expect: reported(T0 + 730000 + P11.migration_decide_ms) }));
  add("migration-report-hold-bound.case.json", "case.migration_report", reportCase("migration-report-hold-bound", {
    issuedAt: OPENED_AT + 1500000, expect: reported(LATEST_CHOICE) }));
  add("migration-report-earliest-hold.case.json", "case.migration_report", reportCase("migration-report-earliest-hold", {
    staged: earlierMini, expect: reported(LATEST_CHOICE - 1800000, HOLD_UNTIL - 1800000) }));
  add("migration-report-no-time.case.json", "case.migration_report", reportCase("migration-report-no-time", {
    issuedAt: LATEST_CHOICE, expect: { outcome: "abandoned", reason: "expired" } }));
  add("migration-report-outlives-hold.case.json", "case.migration_report", reportCase("a report that outlives the earliest hold", {
    staged: earlierMini, expect: reported(T0 + 300000 + P11.migration_decide_ms, HOLD_UNTIL - 1800000) }), "reject", "invariant");
  add("migration-report-later-hold.case.json", "case.migration_report", reportCase("a report that names the later hold", {
    staged: earlierMini, expect: reported(LATEST_CHOICE - 1800000) }), "reject", "invariant");
  add("migration-report-no-time-reported.case.json", "case.migration_report", reportCase("a report sent with no time left to choose", {
    issuedAt: LATEST_CHOICE, expect: reported(LATEST_CHOICE) }), "reject", "invariant");
  add("migration-report-past-decide.case.json", "case.migration_report", reportCase("a report open past the decide window", {
    expect: reported(T0 + 300000 + P11.migration_decide_ms + 1) }), "reject", "invariant");

  // The controller's cancel check (README "Other frames").
  const abandoned = { outcome: "abandoned" };
  add("migration-cancel-initiator.case.json", "case.migration_cancel", cancelCase("migration-cancel-initiator", { expect: abandoned }));
  add("migration-cancel-participant.case.json", "case.migration_cancel", cancelCase("migration-cancel-participant", {
    connection: miniConnection(), migration: { state: "collecting" }, body: { ...miniBound, reason: "sign_out" }, signer: "mini.identity",
    expect: abandoned }));
  add("migration-cancel-reconciling.case.json", "case.migration_cancel", cancelCase("migration-cancel-reconciling", {
    migration: { state: "reconciling" }, expect: abandoned }));
  add("migration-cancel-committing.case.json", "case.migration_cancel", cancelCase("migration-cancel-committing", {
    migration: { state: "committing" }, expect: refusedFor("wrong_state") }));
  add("migration-cancel-not-participant.case.json", "case.migration_cancel", cancelCase("migration-cancel-not-participant", {
    connection: miniConnection({ deviceServiceId: THIRD_MAC }), body: { ...miniBound, deviceServiceId: THIRD_MAC }, signer: "mini.identity",
    expect: refusedFor("not_participant") }));
  add("migration-cancel-unknown-migration.case.json", "case.migration_cancel", cancelCase("migration-cancel-unknown-migration", {
    body: { migrationId: OTHER_MIGRATION }, expect: refusedFor("unknown_migration") }));
  add("migration-cancel-bad-signature.case.json", "case.migration_cancel", cancelCase("migration-cancel-bad-signature", {
    tamper: (f) => ({ ...f, sig: damage(f.sig) }), expect: refusedFor("bad_signature") }));
  add("migration-cancel-stale-enrollment.case.json", "case.migration_cancel", cancelCase("migration-cancel-stale-enrollment", {
    body: { enrollmentEpoch: 2 }, expect: refusedFor("stale_enrollment") }));
  add("migration-cancel-committing-accepted.case.json", "case.migration_cancel", cancelCase("a cancel after the choice abandoned", {
    migration: { state: "committing" }, expect: abandoned }), "reject", "invariant");

  checkCaseVerdicts(fx, { "case.migration_offer": migrationOfferVerdict, "case.migration_upload": migrationUploadVerdict,
    "case.migration_request": migrationRequestVerdict, "case.migration_choose": migrationChooseVerdict,
    "case.migration_cancel": migrationCancelVerdict, "case.migration_report": migrationReportVerdict });

  add("migration-report.vectors.json", "vectors.migration_report", { vectors: [
    { name: "the two-Mac report of migration-report.frame.json", report: RECONCILE_REPORT, canonical: canonicalJson(RECONCILE_REPORT),
      reportSha256: reportSha256(RECONCILE_REPORT) },
  ] });

  // Machines.
  machine("migration-two-macs.sequence.json", "migration", [{ from: "collecting", to: "reconciling", event: "initiator_and_other_staged" },
    { from: "reconciling", to: "reported", event: "reconciled" }, { from: "reported", to: "committing", event: "chosen" },
    { from: "committing", to: "committed", event: "learned" }]);
  machine("migration-one-mac.sequence.json", "migration", [{ from: "collecting", to: "reported", event: "initiator_staged_alone" },
    { from: "reported", to: "reported", event: "choice_refused" }, { from: "reported", to: "committing", event: "chosen" },
    { from: "committing", to: "committed", event: "learned" }]);
  machine("migration-cancelled.sequence.json", "migration", [{ from: "collecting", to: "abandoned", event: "cancelled" }]);
  machine("migration-no-time-left.sequence.json", "migration", [{ from: "collecting", to: "reconciling", event: "initiator_and_other_staged" },
    { from: "reconciling", to: "abandoned", event: "expired" }]);
  machine("migration-home-exists.sequence.json", "migration", [{ from: "collecting", to: "reported", event: "initiator_staged_alone" },
    { from: "reported", to: "committing", event: "chosen" }, { from: "committing", to: "failed", event: "home_exists" }]);
  machine("migration-commit-before-report.sequence.json", "migration", [{ from: "collecting", to: "committing", event: "chosen" }], "reject");
  machine("migration-cancel-while-committing.sequence.json", "migration", [{ from: "collecting", to: "reported", event: "initiator_staged_alone" },
    { from: "reported", to: "committing", event: "chosen" }, { from: "committing", to: "abandoned", event: "cancelled" }], "reject");
  machine("migration-snapshot-staged.sequence.json", "migration_snapshot", [{ from: "offered", to: "receiving", event: "send" },
    { from: "receiving", to: "staged", event: "verified" }]);
  machine("migration-snapshot-dropped.sequence.json", "migration_snapshot", [{ from: "offered", to: "receiving", event: "send" },
    { from: "receiving", to: "discarded", event: "connection_lost" }]);
  machine("migration-snapshot-restaged.sequence.json", "migration_snapshot", [{ from: "offered", to: "receiving", event: "send" },
    { from: "receiving", to: "staged", event: "verified" }, { from: "staged", to: "receiving", event: "send" }], "reject");

  const contract = {
    contract_id: c1.contract_id, version: "1.1", status: "frozen",
    base: { contract: "atum.device-service/1", path: BASE_DIR, sha256: base(BASE_DIR).digest,
      rule: "additive: every v1 type, message, invariant, machine and fixture is carried unchanged; 1.1 only adds" },
    row: "Cloud program P-1 (cloud program plan §4.4): device-service/1.1, the migration snapshot (S1 test 10)",
    providers: [...c1.providers, "CX controller (WS-2): staging writer, reconcile sandbox, generation 1"],
    consumers: [...c1.consumers, "Desktop migration (WS-3b `AgentMigration.stage()`)"],
    routes: c1.routes,
    signing: { ...c1.signing, signers: { ...c1.signing.signers, ...SIGNERS11 } },
    parameters: { ...c1.parameters, ...P11 },
    migrations: c1.migrations,
    migration_chunks: {
      frame: "a binary frame, the artifact chunk's layout: u16 headerLength || utf8(canonicalJson(migration_chunk.header)) || bytes, big-endian",
      order: "in order from offset 0, contiguous, each at most migration_chunk_max_bytes and each whole frame within the hub's 1 MiB",
      integrity: "unsigned; the identity-signed offer's archive.bytes and archive.sha256 are the check (case.migration_upload)",
    },
    staging: {
      key: "v1/<owner>/<agent>/staging/<migrationId>/<deviceServiceId>/home.archive (atum.agent-home/1 s3.layout.staging, <path> = home.archive)",
      sealing: "atum.agent-home/1 s3.sealing with object kind 'staging' and the archive's SHA-256 (hex)",
      retention: "never deleted by the controller (the executor role has no s3:DeleteObject); expiry of staging/ is an S3 lifecycle rule owned by hosting (HO); a staged archive is never hydrated as a home",
    },
    reconcile: {
      command: "python -m hermes_cli.atum_home reconcile <base home> <other home> --out <dir> --label-b <label>",
      where: "a task sandbox with no model grant, no egress grant and no network, ended at migration_reconcile_ms from entering reconciling (reconcile_failed); each archive is hydrated into its own scratch home first",
      base: "the initiator's snapshot",
      label: "[A-Za-z0-9-]{1,24} (the tool refuses anything else): a short name for the other Mac that the owner can recognise; it ends every skills.bothKept[].otherName as <name>.<label>",
      report_mapping: {
        "sessions {} (state.db not on both)": "sessions {merged:false, added:0, skipped:0, reason:\"one_side\"}",
        "sessions {merged, added, skipped, reason?}": "sessions, unchanged",
        "memories {<path>: {addedFromB}}": "memories [{path, addedFromOther}], sorted by path",
        "skills.bothKept [{a, b}]": "skills.bothKept [{name, otherName}]",
        "skills.onlyA / skills.onlyB": "skills.onlyBase / skills.onlyOther",
        "oneSided [{path, side: a|b, default}]": "oneSided [{path, side: base|other, default}]",
        "replaced [{path, kept: a}]": "replaced [{path, kept: base}]",
        "entries past a list's cap": "omitted (a count); replaced lists every such file; more than 16 fails reconciliation (reconcile_failed), never truncates or counts a replaced file in omitted",
      },
      worst_case_report_frame_bytes: worstReportBytes,
    },
    hold: {
      mac: "a Mac keeps the agent's writers quiesced from its export until a MigrationResult failed or abandoned, or until its clock passes its holdUntil plus skew_ms; it puts them back at once when its offer is refused or after its own MigrationDecline; on committed it leaves them quiesced until that same time (the switch to cloud fences them); absolute-clock expiry assumes its clock stays within skew_ms of the controller; otherwise it keeps writers quiesced for at least migration_hold_ms plus skew_ms on a monotonic clock from the latest MigrationRequest or MigrationAck send receipt",
      initiator: "MigrationAck send carries holdUntil: the controller's receipt of the initiator's offer plus migration_hold_ms, set once when the migration opens",
      participant: "MigrationRequest and the participant's MigrationAck send MUST carry the same migration's holdUntil; a Mac never shortens its stored hold on another frame and keeps the later value if they differ (a controller defect)",
      controller: "never commits after the earliest holdUntil of the Macs whose snapshots it staged: MigrationReport.expiresAt <= that holdUntil - migration_commit_ms (abandoned, expired, when no time is left), a choice is accepted only up to expiresAt, and learn is sent only within migration_commit_ms of accepting it (commit_failed after)",
      lease: "the controller holds the agent's answering lease only while committing: it takes it after accepting the choice and releases it right after learn or on failed; a lease it cannot take (held: false) fails the migration commit_failed",
    },
    types: { ...c1.types, message_type: enumOf([...c1.types.message_type.enum, ...Object.keys(BODIES)]), ...TYPES11 },
    directions: c1.directions,
    messages: { ...c1.messages, ...MESSAGES11 },
    invariants: [...c1.invariants, ...INVARIANTS11],
    state_machines: { ...c1.state_machines, ...MACHINES11 },
  };
  return { dir: "spec/device-service/v1.1", carriesBase: BASE_DIR, contract, fixtures: fx };
}

// ------------------------------------------------------------------ README

registerIntro("atum.device-service/1.1", {
  title: "`atum.device-service/1.1`: `atum.device-service/1` plus the migration snapshot",
  meta: (c) => [
    `- **Row:** ${c.row}. Authored by the launch coordinator on 2026-10-05 in the cloud program's contracts PR (P-1).`,
    `- **Base:** \`${c.base.contract}\` at \`${c.base.path}\`, pinned \`${c.base.sha256}\`. **Additive:** every v1 type, message, invariant, state machine and fixture is carried unchanged (the authoring harness checks that each base schema is kept or only widened, and that each base fixture is carried byte for byte). A v1 frame means the same in 1.1.`,
    `- **Provider(s):** ${c.providers.join("; ")}.`,
    `- **Consumer(s):** ${c.consumers.join("; ")}.`,
    "- **Status:** unmerged 1.1 candidate; frozen when merged, and never edited after (an amendment is a new version directory). It defines wire shapes, states and rules; it builds no route, migration, service or host and changes nothing in production.",
    "- **Canonical JSON** is the one platform function, `packages/protocol/src/host-fs.ts` `canonicalJson`. atum-app vendors this pack in place of v1 (it is a superset) under `packages/device-protocol/fixtures/`. `version` is the string `\"1.1\"`.",
    "- **Checked by** `pnpm verify:s1-contracts` (both `spec/_tools/contract_pack.*` checkers). Authored and re-checked by `spec/_tools/s1/author-packs.mjs`.",
  ],
  summary: [
    "Moving an agent that runs on the owner's Macs to the cloud must not lose its memory. In v1 no message carries a Mac's Hermes home to the controller, so the S1 build plan's migration steps 4–5 and acceptance test 10 could not be met, and WS-3b kept the snapshot on the Mac (`AgentMigration.stage()` is the hook). 1.1 adds that wire: each Mac that ran the agent uploads one snapshot of its home; the controller stages them in S3, reconciles them in a sandbox, sends the owner the report, applies the owner's choices and commits the result as the agent's generation 1 in `atum.agent-home/1` — before the owner switches the agent to `cloud` (`atum.cloud-answering/1`).",
    "A snapshot is the archive `python -m hermes_cli.atum_home export` writes: one JSON header line, then the home's files, already filtered by `atum.agent-home/1`'s hydration allowlist. It travels as binary chunks on the device connection, like a Receipt artifact; the identity-signed offer carries its size and SHA-256, which are the integrity check.",
  ],
  sections: [
    ["The flow", [
      "1. **Initiator.** The owner chooses \"Move to the cloud\" on one Mac. It inventories and quiesces the agent's writers on that Mac, exports the home, and sends `MigrationOffer` with `role: \"initiator\"` and a fresh `migrationId`. The agent must be the owner's, have a live, trusted cloud enrollment on this controller and have no cloud home yet (pointer generation 0).",
      "2. **Upload.** The controller answers `MigrationAck` `send`, which carries the Mac's `holdUntil` (\"The hold\", below). A Mac that gets no `MigrationAck` within `admission_ms`, 15 s, treats the offer as refused and sends nothing. The Mac sends the archive as migration chunks; the controller checks them as `case.migration_upload` does, seals the archive into S3 staging and answers `MigrationAck` `staged` with the size and SHA-256 it stored (a Mac treats a `staged` that differs from its offer as refused). Any mismatch is `refused` (`size_mismatch`, `hash_mismatch`, `chunk_invalid`) and nothing is staged. A connection lost mid-upload discards the partial snapshot (`migration_snapshot`: `receiving` → `discarded`); the Mac offers again with the same `migrationId` on its next connection.",
      "3. **Other Macs.** For every other active device service of the owner, the controller sends `MigrationRequest` on its connection — at once, or when it connects within `migration_wait_ms` (10 minutes) of the initiator's offer. A Mac checks a request as `case.migration_request` does (pinned controller key and signature; this Mac as the target; current connection and epochs; not expired) and ignores one that fails. A request carries the migration's `holdUntil`. The owner's confirmation on the initiator covers every Mac's snapshot: a participant shows that the move is under way, quiesces the agent's writers, exports and offers with `role: \"participant\"`. A Mac with no local home for the agent answers `MigrationDecline` `no_local_home`, and an owner at that Mac may decline (`owner_declined`). A Mac that stays offline for the window, declines, is refused or lets its request expire is listed in the report's `missing` and never waited for past the window. At most `migration_snapshots_max` = 2 snapshots, and one slot is always the initiator's: a participant is refused `too_many_snapshots` once another participant is staged (the reconcile tool is pairwise; a third Mac is a later version).",
      "4. **Report.** The controller reports once the initiator's snapshot is staged and every requested Mac has staged, declined or been refused, or the window has ended; a migration whose initiator has not staged within `migration_wait_ms` of opening is abandoned (`expired`). The reconcile always uses the initiator's snapshot as its base (`initiator_and_other_staged`). With two snapshots it sends the initiator `MigrationReport` with the `reconcile_report` and its `reportSha256` (SHA-256 hex of the report's canonical JSON; `vectors.migration_report` is a worked example). With only the initiator's (`initiator_staged_alone`) there is nothing to reconcile: `report` and `reportSha256` are `null`. A reconcile that fails, or has not finished `migration_reconcile_ms` (10 minutes) after the migration entered `reconciling`, fails the migration (`reconcile_failed`). The report carries the earliest `holdUntil` of the Macs whose snapshots are staged, and its `expiresAt` is the earlier of `issuedAt + migration_decide_ms` (1 hour) and that `holdUntil - migration_commit_ms`; a report that would leave the owner no time is not sent and the migration is abandoned (`expired`), as `case.migration_report` pins. After `expiresAt` the migration is abandoned (`expired`).",
      "5. **Choices.** The owner reviews the report on the initiator and the Mac sends `MigrationChoose` naming the `reportSha256` it showed, the paths to `drop` and the paths to `takeOther`. By default every one-sided file and both copies of a skill that differs are kept; a file in `replaced` — both Macs had it, with different bytes, and the reconcile could not merge it — keeps only the initiator's copy unless the owner takes the other Mac's with `takeOther`, so the report must show the owner every `replaced` path before the choice. The controller checks it as `case.migration_choose` does: the frame's signature, device, connection and epochs; a known migration of this agent (`unknown_migration`); sent by the initiator (`not_initiator`); the migration `reported` (`wrong_state`); received, by the controller's clock, no later than the report's `expiresAt` (`expired`; `decidedAt` is the Mac's claim and is not checked); the same `reportSha256` (`stale_report`); and every dropped path a `oneSided[].path`, or `skills/<name>` for a skill in `onlyBase`, `onlyOther` or a `bothKept[].otherName`; and every `takeOther` path a `replaced[].path` (`invalid_choice` for either; with no report, both lists must be empty). A refusal is `MigrationResult` `refused` and the migration stays `reported`, so the owner can choose again.",
      "6. **Generation 1.** The controller applies the drops and the `takeOther` copies (the other Mac's file in place of the initiator's), exports the merged home and commits it with `atum.agent-home/1` `learn` from `expectedGeneration: 0` under its lease term for the agent. It holds the agent's answering lease only for the commit: it takes the lease after accepting the choice (`committing`; in `local` mode the lease is free once the Macs have quiesced) and releases it right after `learn`, or as soon as the migration fails; a lease it cannot take (`held: false`) fails the migration with `commit_failed`. So a failed migration never leaves the cloud holding the lease that the Macs' restored writers need. It sends `learn` only before `migration_commit_ms` (10 minutes) has passed since it accepted the choice, by its clock; a commit not done by then fails with `commit_failed`. A pointer that is no longer 0 fails the migration with `home_exists`: a migration never overwrites a cloud home.",
      "7. **Result and switch.** The controller sends `MigrationResult` (`committed` with `homeGeneration: 1`, or `failed` / `abandoned` with a reason) to every Mac that offered or was requested, at once or on its next connection. Only after `committed` does the owner's Mac call the answering switch to `cloud`. A Mac puts its quiesced writers back as \"The hold\" says. `MigrationCancel` from any participating Mac (the owner cancelled, signed out or switched account) abandons a migration that is `collecting`, `reconciling` or `reported` (checked as `case.migration_cancel` does, below); once the owner has chosen, a cancel is refused `wrong_state` and the commit runs to `committed` or `failed`.",
    ]],
    ["The hold", [
      "A Mac's snapshot is its home at export, so anything the agent writes on that Mac afterwards is not in generation 1. The hold keeps those writers quiesced for as long as the controller may still commit, and the controller never commits after a Mac could have put them back.",
      "**One deadline per migration.** When the controller admits the initiator's offer, the migration opens and its `holdUntil` is that moment, by the controller's clock, plus `migration_hold_ms` (90 minutes: `migration_wait_ms` + `migration_reconcile_ms` + `migration_decide_ms` + `migration_commit_ms`, the four deadlines in order). The initiator gets it in `MigrationAck` `send`; a participant gets the same value in its `MigrationRequest` and again in its own `send`. A request's `holdUntil` is no earlier than its `expiresAt` and no later than its `issuedAt + migration_hold_ms` (the frame's invariants), and every `send` stays within `migration_hold_ms` of the offer's receipt (`case.migration_offer`).",
      "**The Mac.** It keeps the agent's writers quiesced from its export until a `MigrationResult` `failed` or `abandoned`, or until its own clock passes `holdUntil + skew_ms` (30 s), whichever comes first. It puts them back at once when its offer is refused (a `MigrationAck` `refused`, or a case step 2 treats as refused: the migration will not use that snapshot) and after its own `MigrationDecline`. On `committed` it leaves them quiesced until that same time; the initiator switches the agent to `cloud` meanwhile, and putting the writers back after the switch is harmless (`cloud-answering/1` fences the local entry points). The initiator keeps the hold it was given even if it re-offers on a new connection.",
      "**The controller.** It never commits generation 1 after the earliest `holdUntil` of the Macs whose snapshots it staged: the report expires no later than that `holdUntil - migration_commit_ms` (and is not sent when that leaves the owner no time: the migration is abandoned, `expired`); it accepts a choice only up to the report's `expiresAt` (`case.migration_choose`); and it sends `learn` only within `migration_commit_ms` of accepting the choice (`commit_failed` after). `case.migration_report` pins the report's `expiresAt` and `holdUntil`, including a second Mac whose hold ends first, and a frame invariant holds every `MigrationReport` to `expiresAt <= holdUntil - migration_commit_ms`.",
      "**What the hold does not cover.** A Mac that was offline when the result was sent and puts its writers back at `holdUntil` keeps anything it writes after that on that Mac only; if the result it then hears is `committed`, that is not in generation 1.",
      "**Clock safety.** Absolute `holdUntil + skew_ms` expiry assumes the Mac keeps its clock within `skew_ms` of the controller. If it cannot ensure that, it MUST keep writers quiesced for at least `migration_hold_ms + skew_ms` measured on a monotonic clock from the latest `MigrationRequest` or `MigrationAck` `send` receipt, unless a refused offer, its own decline, or a failed/abandoned result ends the hold. A later frame never shortens the stored hold.",
    ]],
    ["Admitting an offer (the controller)", [
      "Every device migration frame (offer, decline, choose, cancel) is first checked the same way: the identity key of the connection's device service signed it (`bad_signature`); `deviceServiceId` is the connection's (`wrong_device`); `connectionId`, `enrollmentEpoch` and `accountEpoch` are current (`stale_connection`, `stale_enrollment`, `stale_account_epoch`). An offer then needs: an agent of this owner with a live, trusted cloud enrollment on this controller (`not_enrolled`); its home pointer at generation 0 (`home_exists`); the archive within `migration_archive_max_bytes` and `migration_files_max` (`too_large`); an unknown `migrationId` opens a migration only for an `initiator` (else `not_requested`); a known one must be this agent's and `collecting` (`migration_closed`), must not already hold this Mac's snapshot (`duplicate`), must match the Mac's role (the initiator, or a Mac it requested: `not_requested`), and a participant needs a free participant slot (`too_many_snapshots`). Otherwise `send`, with the migration's `holdUntil` (the initiator's offer that opens the migration sets it to the offer's receipt plus `migration_hold_ms`). The first failure is the answer. The `case.migration_offer` fixtures pin every step, and the authoring harness re-derives each expected outcome from this order, as it does for `case.migration_upload`, `case.migration_request`, `case.migration_choose`, `case.migration_cancel` and `case.migration_report`.",
    ]],
    ["Other frames", [
      "**Cancel (the controller).** After the four checks above, a `MigrationCancel` needs a known migration of this agent (`unknown_migration`), sent by its initiator or by a Mac it requested (`not_participant`), while the migration is `collecting`, `reconciling` or `reported` (`wrong_state`). Otherwise the migration is abandoned (`cancelled`) and every participating Mac gets `MigrationResult` `abandoned`; a refusal is `MigrationResult` `refused` and changes nothing. The `case.migration_cancel` fixtures pin every step.",
      "**Decline (the controller).** A `MigrationDecline` passes the same four checks and counts only from a Mac the migration requested, while it is `collecting`; the controller ignores any other decline (a decline has no answer frame). A counted decline only lists that Mac in the report's `missing` with `declined`, which the owner sees before choosing, so it is pinned by its frame fixture rather than a case.",
      "**Report (the controller).** The controller issues `MigrationReport` once collecting ends (one snapshot) or the reconcile finishes (two), as `case.migration_report` does: `holdUntil` is the earliest hold of the staged Macs, and `expiresAt` the earlier of `issuedAt + migration_decide_ms` and `holdUntil - migration_commit_ms`; when that is not after `issuedAt` the migration is abandoned (`expired`) instead, and every participating Mac gets `MigrationResult` `abandoned`.",
      "**Controller frames (the Mac).** `MigrationAck`, `MigrationReport` and `MigrationResult` are signed by a controller key the Mac has pinned and arrive only on the Mac's current device connection; they carry no epochs. A Mac acts on one only for a migration it offered in or was requested for, and on a `MigrationAck` only when its `deviceServiceId` is the Mac's own; anything else is ignored. A `MigrationAck` `send` never shortens the stored hold: when its deadline differs from the request, the Mac keeps the later value and treats the mismatch as a controller defect. A `MigrationReport` is ignored if its `holdUntil` is later than the Mac's stored hold or its `expiresAt` is later than `holdUntil - migration_commit_ms`; an earlier report hold is allowed because another staged Mac can have an earlier deadline, and never shortens this Mac's writer hold. A repeat moves nothing, because the state it names is already reached. `MigrationRequest`, the one controller frame that starts work on a Mac, carries its target, connection and epochs and is checked as `case.migration_request` does. A Mac ignores a controller frame whose `type` it does not know, so a v1 Mac ignores `MigrationRequest`: the request expires and the report lists that Mac in `missing` as `expired`.",
    ]],
    ["Chunks", [
      "A migration chunk is a binary frame with the artifact chunk's layout: `u16 headerLength || utf8(canonicalJson(header)) || bytes`, big-endian, with a `migration_chunk.header` (`migrationId`, `offset`, `size`) and exactly `size` bytes. Chunks are sent in order from offset 0, contiguous, each at most `migration_chunk_max_bytes` and each whole frame within the hub's 1 MiB payload. They are unsigned: they ride the authenticated connection, and the signed offer's `bytes` and `sha256` are the integrity check. The controller refuses a chunk for another migration, out of order, or whose header size differs from its bytes (`chunk_invalid`), a total other than the offer's (`size_mismatch`) and a digest other than the offer's (`hash_mismatch`). A hub that accepts only v1 never sees one, because it never answers `send`.",
    ]],
    ["Staging and the reconcile sandbox", [
      "A staged archive is sealed at `v1/<owner>/<agent>/staging/<migrationId>/<deviceServiceId>/home.archive` under `atum.agent-home/1`'s per-agent key, object kind `staging`. The controller never deletes staging (the executor role has no `s3:DeleteObject`), including an abandoned migration's; its expiry is an S3 lifecycle rule that hosting owns. A staged archive is never hydrated as a home: the reconcile sandbox hydrates each archive into its own scratch home through the same allowlist, then runs `hermes_cli.atum_home reconcile` with the initiator's home as the base. The sandbox has no model grant, no egress grant and no network, and is stopped at `migration_reconcile_ms` (\"The flow\", step 4). Its `report.json` becomes the `reconcile_report` as `reconcile.report_mapping` sets out (maps become lists, `a`/`b` become `base`/`other`), and past the caps (128 memories, 64 per skill list, 256 one-sided paths) entries are counted in `omitted` and kept. `replaced` has no overflow: it lists every file the reconcile kept only the initiator's copy of (at most 16; the hydration allowlist has five such files today: `SOUL.md`, `cron/jobs.json`, `kanban.db`, `projects.db`, and `state.db` when its sessions are not merged). If more than 16 files would be `replaced`, reconciliation fails `reconcile_failed`; it never truncates the list or counts a replaced file in `omitted`. A file merged entry by entry is not listed (memory files, `cron/jobs.json` when merged by job id, `state.db` when its sessions merged), and neither is a file both Macs had with the same bytes. `--label-b` is a short name for the other Mac that the owner can recognise, `[A-Za-z0-9-]{1,24}` (the tool refuses anything else); it ends every `bothKept[].otherName`.",
      "| Tool `report.json` | `reconcile_report` |\n|---|---|\n| `sessions` `{}` (no `state.db` on both) | `{merged: false, added: 0, skipped: 0, reason: \"one_side\"}` |\n| `sessions` `{merged, added, skipped, reason?}` | the same |\n| `memories` `{<path>: {addedFromB}}` | `[{path, addedFromOther}]`, sorted by path |\n| `skills.bothKept` `[{a, b}]` | `[{name, otherName}]` |\n| `skills.onlyA` / `skills.onlyB` | `skills.onlyBase` / `skills.onlyOther` |\n| `oneSided` `[{path, side: a\\|b, default}]` | `[{path, side: base\\|other, default}]` |\n| `replaced` `[{path, kept: a}]` | `[{path, kept: base}]` |",
      "At those caps (and 16 `replaced` paths), with every path at agent-home's 512-byte limit and every byte escaped, the report frame is at most `reconcile.worst_case_report_frame_bytes`, under the hub's 1 MiB (the builder checks it). The report names the owner's own paths and skills and goes only to the owner's Mac, on the owner's device connection.",
    ]],
    ["Rollout", [
      "Nothing here changes a v1 frame, and 1.1 adds no negotiation. A v1 Mac never offers and ignores the controller frames it does not know (\"Other frames\"), so it works with a 1.1 hub unchanged; it is only listed in a report's `missing`. A Mac that offers needs a 1.1 hub, so the executor host runs a 1.1 controller before any desktop that offers is released (A-2 ships that desktop as 0.19.0). Because a Mac sends no bytes before `MigrationAck` `send`, an offer that reaches an older hub moves nothing. No SQL: the migration lives in the controller's state and in S3 staging, and generation 1 uses agent-home's existing `learn`.",
    ]],
  ],
  migrationsNote: "1.1 adds no SQL and reserves no number: the migration is controller state plus S3 staging, and generation 1 is written through `atum.agent-home/1` `learn`.",
});
