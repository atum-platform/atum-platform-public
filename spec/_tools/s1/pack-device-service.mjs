// atum.device-service/1 — enrollment registry, controller keys, envelopes, messages, timings
// and ledger states (S1 build plan §3.3). Fixture builder for spec/device-service/v1.
import {
  COMMON_TYPES, KEYS, argsHash, arr, b64u, bool, canonicalJson, constant, damage, deviceSignedBytes, enumOf, envelope,
  int, kid, leaseTokenHash, messageHash, nullable, obj, oneOf, publicKey, ref, sha256Hex, signWith, spkiB64u, str, utf8,
} from "./lib.mjs";
import { ID, T0, nonce16, rand32 } from "./fixtures.mjs";
import { verify } from "node:crypto";

export { verify };

export const CAPABILITIES = ["terminal", "files", "computer", "send_file"];
export const PROTECTED = ["ssh_agent", "keychain", "browser_store", "cloud_cli", "persistence", "network_new_host",
  "sudo", "other_agent_write", "exec_downloaded", "bulk_destructive", "gui_upload"];
export const LEDGER = ["not_started", "started", "completed", "failed_no_effect", "unknown", "refused"];
export const REFUSALS = ["wrong_owner", "wrong_agent", "wrong_device", "stale_enrollment", "stale_account_epoch",
  "stale_connection", "bad_signature", "unpinned_controller_key", "expired", "replayed", "seq_gap",
  "args_hash_mismatch", "origin_not_mine", "scope", "protected_needs_approval", "approval_denied",
  "approval_timeout", "stopped", "signed_out", "rate_limited", "paused"];
export const MESSAGE_TYPES = ["Hello", "Challenge", "Proof", "Ready", "TurnGrant", "GrantAck", "Execute", "Renew",
  "Receipt", "StatusQuery", "Status", "Cancel", "Revoke", "Stop", "OriginReceipt"];
export const SIGNED_TYPES = [...MESSAGE_TYPES, "EnrollDevice", "Approve", "StandingGrant"];
export const TOOLS = ["terminal", "read_file", "write_file", "patch", "search_files", "computer_use", "send_file"];
export const TOOL_CAPABILITY = { terminal: "terminal", read_file: "files", write_file: "files", patch: "files",
  search_files: "files", computer_use: "computer", send_file: "send_file" };
export const DEVICE_SERVICE_REASONS = ["invalid", "bad_signature", "wrong_owner", "rotation_unauthorized",
  "enrollment_conflict", "key_conflict", "unknown_controller_key", "revoked"];

const SIGNERS = {
  Hello: "identity", Proof: "identity", GrantAck: "identity", Receipt: "identity", Status: "identity",
  Stop: "identity", OriginReceipt: "identity", Challenge: "controller", Ready: "controller",
  TurnGrant: "controller", Execute: "controller", Renew: "controller", StatusQuery: "controller",
  Cancel: "controller", Revoke: "controller", Approve: "approval",
};

const P = {
  admission_ms: 15000, approval_ms: 60000, heartbeat_ms: 5000, authority_window_ms: 15000, skew_ms: 30000,
  dedupe_days: 7, grant_max_ms: 1800000, preauth_ms: 10000, connections_per_ip_per_minute: 10,
  max_payload_bytes: 1048576, execute_per_second: 10, execute_per_turn: 600, protected_prompts_per_minute: 3,
  denials_before_auto_refuse: 3, status_max_commands: 256, output_max_code_points: 65536,
  artifact_max_bytes: 8388608, artifacts_max: 16, reconnect_backoff_min_ms: 1000, reconnect_backoff_max_ms: 30000,
};

// ------------------------------------------------------------------ types

const T = {
  ...COMMON_TYPES,
  key_id: str(undefined, undefined, "[A-Za-z0-9_-]{43}"),
  sig64: str(undefined, undefined, "[A-Za-z0-9_-]{86}"),
  nonce16: str(undefined, undefined, "[A-Za-z0-9_-]{22}"),
  rand32: str(undefined, undefined, "[A-Za-z0-9_-]{43}"),
  spki_p256: str(undefined, undefined, "[A-Za-z0-9_-]{122}"),
  spki_ed25519: str(undefined, undefined, "[A-Za-z0-9_-]{59}"),
  fingerprint: str(undefined, undefined, "[A-Za-z0-9+/]{43}"),
  boot_id: str(undefined, undefined, "[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}"),
  epoch: int(1, 9007199254740991),
  seq: int(1, 9007199254740991),
  capability: enumOf(CAPABILITIES),
  capabilities: arr(ref("capability"), { min: 1, max: 4, unique: true }),
  protected_cap: enumOf(PROTECTED),
  ledger_state: enumOf(LEDGER),
  refusal: enumOf(REFUSALS),
  message_type: enumOf(MESSAGE_TYPES),
  tool: enumOf(TOOLS),
  hello: obj({
    deviceServiceId: ref("uuid"), enrollmentEpoch: ref("epoch"), accountEpoch: ref("epoch"), bootId: ref("boot_id"),
    connectionNonce: ref("rand32"), policyVersion: int(1, 1000000), appVersion: str(1, 64, "[0-9A-Za-z.+-]+"),
    matrixDeviceId: ref("device_id"),
    capabilities: obj({ terminal: bool, files: bool, computer: obj({ available: bool }, { reason: str(1, 200) }) }),
    sentAt: ref("timestamp_ms"),
  }),
  challenge: obj({ connectionId: ref("uuid"), challenge: ref("rand32"), helloHash: ref("b64u_sha256"), issuedAt: ref("timestamp_ms") }),
  proof: obj({ connectionId: ref("uuid"), challenge: ref("rand32"), helloHash: ref("b64u_sha256") }),
  ready: obj({ connectionId: ref("uuid"), connectionEpoch: ref("epoch"), heartbeatMs: constant(5000), serverTime: ref("timestamp_ms") }),
  turn_grant: obj({
    grantId: ref("uuid"), ownerUserId: ref("user_id"), agentPrincipal: ref("uuid"), agentUserId: ref("user_id"),
    originKind: enumOf(["device", "other", "schedule"]), originAssertionHash: nullable(ref("b64u_sha256")),
    writerEpoch: obj({ leaseGeneration: ref("epoch"), leaseTokenHash: ref("b64u_sha256") }),
    targetDeviceServiceId: ref("uuid"), enrollmentEpoch: ref("epoch"), accountEpoch: ref("epoch"),
    scopes: ref("capabilities"), connectionId: ref("uuid"), issuedAt: ref("timestamp_ms"), expiresAt: ref("timestamp_ms"),
  }, { invocationId: ref("uuid"), occurrenceId: ref("uuid"), roomId: ref("room_id"), eventId: ref("event_id") }),
  grant_ack: obj({ grantId: ref("uuid"), accepted: bool, effectiveScopes: arr(ref("capability"), { max: 4, unique: true }) },
    { refusal: ref("refusal") }),
  execute: obj({
    commandId: ref("uuid"), grantId: ref("uuid"), seq: ref("seq"), connectionId: ref("uuid"), connectionEpoch: ref("epoch"),
    deviceServiceId: ref("uuid"), enrollmentEpoch: ref("epoch"), accountEpoch: ref("epoch"), tool: ref("tool"),
    toolVersion: constant(1), args: { type: "object", additional: true }, argsHash: ref("b64u_sha256"),
    inputManifestHash: nullable(ref("b64u_sha256")), needs: arr(ref("protected_cap"), { max: 11, unique: true }),
    proposedEffect: oneOf(constant("ordinary"), ref("protected_cap")), admitBy: ref("timestamp_ms"),
    timeoutMs: int(1000, 900000), issuedAt: ref("timestamp_ms"),
  }),
  renew: obj({ grantId: ref("uuid"), until: ref("timestamp_ms") }),
  artifact: obj({ name: str(1, 255, "[^/\\\\\\u0000-\\u001f]+"), size: int(0, 8388608), sha256: ref("b64u_sha256") }),
  receipt: obj({
    commandId: ref("uuid"), commandHash: ref("b64u_sha256"), seq: ref("seq"), state: ref("ledger_state"),
    artifacts: arr(ref("artifact"), { max: 16 }),
  }, {
    refusal: ref("refusal"),
    result: obj({}, { exitCode: int(-1000, 1000), output: str(0, 65536), data: ref("json_value") }),
    approvalHash: ref("b64u_sha256"), startedAt: ref("timestamp_ms"), endedAt: ref("timestamp_ms"),
  }),
  status_query: obj({ commandIds: arr(ref("uuid"), { max: 256, unique: true }) }),
  status: obj({ receipts: arr(ref("receipt"), { max: 256 }) }),
  cancel: obj({ grantId: ref("uuid"), reason: enumOf(["turn_stopped", "lease_lost", "superseded"]) }, { commandId: ref("uuid") }),
  revoke: obj({ deviceServiceId: ref("uuid"), enrollmentEpoch: ref("epoch"), revokeSeq: ref("seq") }),
  stop: obj({ reason: enumOf(["local_stop", "sign_out", "account_switch", "sleep"]), accountEpoch: ref("epoch"),
    grantIds: arr(ref("uuid"), { max: 64, unique: true }) }),
  origin_receipt: obj({ assertionHash: ref("b64u_sha256"), roomId: ref("room_id"), eventId: ref("event_id") }),
  approve_record: obj({
    deviceServiceId: ref("uuid"), accountEpoch: ref("epoch"), commandHash: ref("b64u_sha256"), capability: ref("protected_cap"),
    target: str(1, 1024), createdAt: ref("timestamp_ms"), expiresAt: ref("timestamp_ms"), nonce: ref("nonce16"),
  }, { destination: str(1, 1024) }),
  enroll_body: obj({
    deviceServiceId: ref("uuid"), displayName: str(1, 64), platform: constant("macos"), osVersion: str(1, 32, "[0-9]+(?:[.][0-9]+)*"),
    identityKey: ref("spki_p256"), approvalKey: ref("spki_p256"),
    matrix: obj({ userId: ref("user_id"), deviceId: ref("device_id"), fingerprint: ref("fingerprint") }),
    enrollmentEpoch: ref("epoch"), scopes: ref("capabilities"),
    controllerKeys: arr(ref("key_id"), { min: 1, max: 8, unique: true }), issuedAt: ref("timestamp_ms"),
  }, { previousApprovalKid: ref("key_id") }),
  enroll_device: obj({ body: ref("enroll_body"), sigs: obj({ identity: ref("sig64"), approval: ref("sig64") }, { previousApproval: ref("sig64") }) }),
  device_service_record: obj({
    deviceServiceId: ref("uuid"), displayName: str(1, 64), platform: constant("macos"), identityKeyId: ref("key_id"),
    approvalKeyId: ref("key_id"), matrix: obj({ deviceId: ref("device_id"), fingerprint: ref("fingerprint") }),
    enrollmentEpoch: ref("epoch"), scopes: ref("capabilities"), pinnedControllerKeys: arr(ref("key_id"), { min: 1, max: 8, unique: true }),
    state: enumOf(["active", "revoked"]), revokeSeq: int(0, 9007199254740991), createdAt: ref("timestamp_ms"),
    rotatedAt: nullable(ref("timestamp_ms")), revokedAt: nullable(ref("timestamp_ms")),
  }),
  controller_device_service: obj({
    deviceServiceId: ref("uuid"), displayName: str(1, 64), identityKey: ref("spki_p256"), identityKeyId: ref("key_id"),
    approvalKeyId: ref("key_id"), matrixDeviceId: ref("device_id"), matrixFingerprint: ref("fingerprint"),
    enrollmentEpoch: ref("epoch"), scopes: ref("capabilities"), pinnedControllerKeys: arr(ref("key_id"), { min: 1, max: 8, unique: true }),
    state: enumOf(["active", "revoked"]), revokeSeq: int(0, 9007199254740991),
  }),
  controller_key: obj({ kid: ref("key_id"), alg: constant("Ed25519"), publicKey: ref("spki_ed25519"),
    state: enumOf(["active", "retired"]), createdAt: ref("timestamp_ms") }),
  controller_key_material: obj({ kid: ref("key_id"), publicKey: ref("spki_ed25519") }),
  device_key_material: obj({ kid: ref("key_id"), publicKey: ref("spki_p256") }),
};
const frame = (type, body) => obj({ v: constant(1), type: constant(type), body: ref(body), kid: ref("key_id"), sig: ref("sig64") });
Object.assign(T, {
  hello_frame: frame("Hello", "hello"), turn_grant_frame: frame("TurnGrant", "turn_grant"),
  execute_frame: frame("Execute", "execute"), renew_frame: frame("Renew", "renew"), revoke_frame: frame("Revoke", "revoke"),
  approve_frame: frame("Approve", "approve_record"),
});

// ------------------------------------------------------------------ messages

const FRAME_BODIES = { Hello: "hello", Challenge: "challenge", Proof: "proof", Ready: "ready", TurnGrant: "turn_grant",
  GrantAck: "grant_ack", Execute: "execute", Renew: "renew", Receipt: "receipt", StatusQuery: "status_query",
  Status: "status", Cancel: "cancel", Revoke: "revoke", Stop: "stop", OriginReceipt: "origin_receipt" };

const deviceStateSchema = obj({
  ownerUserId: ref("user_id"), deviceServiceId: ref("uuid"), enrollmentEpoch: ref("epoch"), accountEpoch: ref("epoch"),
  connectionId: ref("uuid"), connectionEpoch: ref("epoch"), signedIn: bool, paused: bool, localScopes: ref("capabilities"),
  cloudAgents: arr(ref("user_id"), { max: 64, unique: true }),
  pinnedControllerKeys: arr(ref("key_id"), { min: 1, max: 8, unique: true }),
  controllerKeys: arr(ref("controller_key_material"), { max: 8 }), receivedAt: ref("timestamp_ms"),
});
const originLogSchema = arr(obj({ assertionHash: ref("b64u_sha256"), roomId: ref("room_id"), eventId: ref("event_id") }), { max: 64 });
const truth = { trueValue: constant(true), falseValue: constant(false) };

const MESSAGES = {
  ...Object.fromEntries(Object.entries(FRAME_BODIES).map(([type, body]) => [`frame.${type}`, {
    direction: SIGNERS[type] === "controller" ? "controller_to_device" : "device_to_controller",
    schema: frame(type, body),
  }])),
  "frame.Approve": { direction: "device_local", schema: frame("Approve", "approve_record") },
  "artifact_chunk.header": { direction: "device_to_controller", schema: obj({ commandId: ref("uuid"), name: str(1, 255),
    offset: int(0, 8388608), size: int(1, 1048000) }) },
  "enroll.request": { direction: "owner_to_platform", schema: ref("enroll_device") },
  "device_service.response": { direction: "platform_to_owner", schema: ref("device_service_record") },
  "device_services.list.response": { direction: "platform_to_owner", schema: obj({ deviceServices: arr(ref("device_service_record"), { max: 64 }) }) },
  "controller_keys.response": { direction: "public", schema: obj({ keys: arr(ref("controller_key"), { min: 1, max: 8 }) }) },
  "devices.list.request": { direction: "controller_to_platform", schema: obj({ executorId: ref("uuid"), operation: constant("list") }) },
  "devices.list.response": { direction: "platform_to_controller", schema: obj({ deviceServices: arr(ref("controller_device_service"), { max: 64 }) }) },
  "error.response": { direction: "platform_to_client", schema: obj({ error: enumOf(["matrix_400", "matrix_403", "matrix_404", "matrix_409", "matrix_503"]) },
    { details: obj({ reason: enumOf(DEVICE_SERVICE_REASONS) }) }) },
  "case.grant": { direction: "conformance", schema: obj({
    name: str(1, 80), device: deviceStateSchema, originLog: originLogSchema, grant: ref("turn_grant_frame"),
    facts: obj({ signatureValid: bool, kidPinned: bool, agentServed: bool, originMatches: bool,
      effectiveScopes: arr(ref("capability"), { max: 4, unique: true }), ...truth }),
    expect: oneOf(obj({ outcome: constant("accepted"), effectiveScopes: ref("capabilities") }),
      obj({ outcome: constant("refused"), refusal: ref("refusal") })),
  }) },
  "case.execute": { direction: "conformance", schema: obj({
    name: str(1, 80), device: deviceStateSchema,
    grant: obj({ body: ref("turn_grant"), status: enumOf(["live", "stopped", "revoked"]), lastSeq: int(0, 9007199254740991),
      effectiveScopes: ref("capabilities"), authorityUntil: ref("timestamp_ms") }),
    seen: arr(obj({ commandId: ref("uuid"), commandHash: ref("b64u_sha256") }), { max: 64 }),
    originLog: originLogSchema,
    standingGrants: arr(obj({ capability: ref("protected_cap"), target: str(1, 1024) }), { max: 32 }),
    execute: ref("execute_frame"),
    facts: obj({ signatureValid: bool, kidPinned: bool, argsHash: ref("b64u_sha256"), commandHash: ref("b64u_sha256"),
      commandIdSeen: bool, originMatches: bool, liveValue: constant("live"), ...truth }),
    expect: oneOf(obj({ outcome: constant("admitted") }), obj({ outcome: constant("duplicate") }),
      obj({ outcome: constant("needs_approval"), capabilities: arr(ref("protected_cap"), { min: 1, max: 11, unique: true }) }),
      obj({ outcome: constant("refused"), refusal: ref("refusal") })),
  }) },
  "case.renew": { direction: "conformance", schema: obj({
    name: str(1, 80), device: deviceStateSchema,
    grant: obj({ body: ref("turn_grant"), status: enumOf(["live", "stopped", "revoked"]) }),
    renew: ref("renew_frame"), facts: obj({ signatureValid: bool, kidPinned: bool, liveValue: constant("live"), ...truth }),
    expect: oneOf(obj({ outcome: constant("extended"), authorityUntil: ref("timestamp_ms") }),
      obj({ outcome: constant("ignored"), reason: enumOf(["bad_signature", "unpinned_controller_key", "stopped", "past_grant", "window", "unknown_grant"]) })),
  }) },
  "case.revoke": { direction: "conformance", schema: obj({
    name: str(1, 80), device: deviceStateSchema, lastRevokeSeq: int(0, 9007199254740991), revoke: ref("revoke_frame"),
    facts: obj({ signatureValid: bool, kidPinned: bool, ...truth }),
    expect: oneOf(obj({ outcome: constant("applied") }),
      obj({ outcome: constant("ignored"), reason: enumOf(["bad_signature", "unpinned_controller_key", "wrong_device", "other_epoch", "older_revoke"]) })),
  }) },
  "case.approval": { direction: "conformance", schema: obj({
    name: str(1, 80), device: obj({ deviceServiceId: ref("uuid"), accountEpoch: ref("epoch"), approvalKey: ref("device_key_material"),
      usedNonces: arr(ref("nonce16"), { max: 64, unique: true }), now: ref("timestamp_ms") }),
    commandHash: ref("b64u_sha256"), capability: ref("protected_cap"), approve: ref("approve_frame"),
    facts: obj({ signatureValid: bool, approvalHash: ref("b64u_sha256"), ...truth }),
    expect: oneOf(obj({ outcome: constant("valid"), approvalHash: ref("b64u_sha256") }),
      obj({ outcome: constant("invalid"), reason: enumOf(["bad_signature", "wrong_key", "wrong_device", "stale_account_epoch", "wrong_command", "wrong_capability", "expired", "used", "window"]) })),
  }) },
  "case.enroll": { direction: "conformance", schema: obj({
    name: str(1, 80), ownerUserId: ref("user_id"), activeControllerKeys: arr(ref("key_id"), { min: 1, max: 8, unique: true }),
    stored: nullable(obj({ ownerUserId: ref("user_id"), deviceServiceId: ref("uuid"), enrollmentEpoch: ref("epoch"),
      approvalKeyId: ref("key_id"), approvalKey: ref("spki_p256"), state: enumOf(["active", "revoked"]) })),
    otherActive: arr(obj({ deviceServiceId: ref("uuid"), matrixDeviceId: ref("device_id"), identityKeyId: ref("key_id"), approvalKeyId: ref("key_id") }), { max: 8 }),
    request: ref("enroll_device"),
    facts: obj({ identityValid: bool, approvalValid: bool, previousApprovalValid: bool, one: constant(1), ...truth }),
    expect: oneOf(obj({ outcome: enumOf(["enrolled", "rotated"]), status: enumOf([200, 201].map(String)) }),
      obj({ outcome: constant("refused"), status: enumOf(["400", "403", "409"]), reason: enumOf(DEVICE_SERVICE_REASONS) })),
  }) },
  "vectors.canonical": { direction: "conformance", schema: obj({ vectors: arr(oneOf(
    obj({ name: str(1, 80), inputJson: str(1, 4096), result: constant("ok"), canonical: str(0, 4096), sha256: ref("sha256_hex") }),
    obj({ name: str(1, 80), inputJson: str(1, 4096), result: constant("error"), error: enumOf(["unsafe_number", "not_scalar_value", "nfc_key_collision"]) }),
  ), { min: 1, max: 64 }) }) },
  "vectors.hashes": { direction: "conformance", schema: obj({ vectors: arr(oneOf(
    obj({ name: str(1, 80), kind: constant("message"), type: enumOf(SIGNED_TYPES), body: { type: "object", additional: true },
      signedBytesUtf8: str(1, 8192), hash: ref("b64u_sha256") }),
    obj({ name: str(1, 80), kind: constant("kid"), publicKey: oneOf(ref("spki_p256"), ref("spki_ed25519")), kid: ref("key_id") }),
    obj({ name: str(1, 80), kind: constant("lease_token"), leaseToken: ref("uuid"), leaseTokenHash: ref("b64u_sha256") }),
    obj({ name: str(1, 80), kind: constant("args"), args: { type: "object", additional: true }, argsHash: ref("b64u_sha256") }),
  ), { min: 1, max: 64 }) }) },
  "vectors.signatures": { direction: "conformance", schema: obj({ vectors: arr(obj({
    name: str(1, 80), signer: enumOf(["identity", "approval", "controller"]),
    publicKey: oneOf(ref("spki_p256"), ref("spki_ed25519")), frame: { type: "object", additional: true }, valid: bool,
  }), { min: 1, max: 64 }) }) },
  "vectors.public_keys": { direction: "conformance", schema: obj({ note: str(1, 400), keys: arr(obj({
    name: str(1, 64), alg: enumOf(["ES256", "Ed25519"]), kid: ref("key_id"), publicKey: oneOf(ref("spki_p256"), ref("spki_ed25519")),
  }), { min: 1, max: 16 }) }) },
};

// ------------------------------------------------------------------ invariants

const inv = (id, message, op, left, right, extra = {}) => ({ id, message, op, left, right, required: true, ...extra });
const whenOutcome = (outcome) => ({ when: { path: "expect.outcome", equals: outcome } });
const INVARIANTS = [
  inv("execute.admission_window", "frame.Execute", "le", "body.admitBy", ["body.issuedAt"], { offset: P.admission_ms }),
  inv("execute.admit_after_issue", "frame.Execute", "le", "body.issuedAt", ["body.admitBy"]),
  inv("grant.lifetime", "frame.TurnGrant", "le", "body.expiresAt", ["body.issuedAt"], { offset: P.grant_max_ms }),
  inv("grant.expires_after_issue", "frame.TurnGrant", "le", "body.issuedAt", ["body.expiresAt"]),
  inv("approve.window", "frame.Approve", "le", "body.expiresAt", ["body.createdAt"], { offset: P.approval_ms }),
  inv("approve.after_create", "frame.Approve", "le", "body.createdAt", ["body.expiresAt"]),
  // Admitted Executes satisfy every equality of the admission order (README §6).
  ...[
    ["execute.admitted_device", "execute.body.deviceServiceId", "device.deviceServiceId"],
    ["execute.admitted_enrollment", "execute.body.enrollmentEpoch", "device.enrollmentEpoch"],
    ["execute.admitted_account", "execute.body.accountEpoch", "device.accountEpoch"],
    ["execute.admitted_connection", "execute.body.connectionId", "device.connectionId"],
    ["execute.admitted_connection_epoch", "execute.body.connectionEpoch", "device.connectionEpoch"],
    ["execute.admitted_grant", "execute.body.grantId", "grant.body.grantId"],
    ["execute.admitted_live", "grant.status", "facts.liveValue"],
    ["execute.admitted_args", "execute.body.argsHash", "facts.argsHash"],
    ["execute.admitted_signature", "facts.signatureValid", "facts.trueValue"],
    ["execute.admitted_pinned", "facts.kidPinned", "facts.trueValue"],
    ["execute.admitted_unseen", "facts.commandIdSeen", "facts.falseValue"],
    ["execute.admitted_origin", "facts.originMatches", "facts.trueValue"],
    ["execute.admitted_signed_in", "device.signedIn", "facts.trueValue"],
  ].map(([id, left, right]) => inv(id, "case.execute", "same", left, right, whenOutcome("admitted"))),
  inv("execute.admitted_next_seq", "case.execute", "eq", "execute.body.seq", ["grant.lastSeq"], { offset: 1, ...whenOutcome("admitted") }),
  inv("execute.admitted_in_time", "case.execute", "le", "device.receivedAt", ["execute.body.admitBy"], { offset: P.skew_ms, ...whenOutcome("admitted") }),
  inv("execute.admitted_authority", "case.execute", "le", "device.receivedAt", ["grant.authorityUntil"], whenOutcome("admitted")),
  ...[
    ["grant.accepted_owner", "grant.body.ownerUserId", "device.ownerUserId"],
    ["grant.accepted_device", "grant.body.targetDeviceServiceId", "device.deviceServiceId"],
    ["grant.accepted_enrollment", "grant.body.enrollmentEpoch", "device.enrollmentEpoch"],
    ["grant.accepted_account", "grant.body.accountEpoch", "device.accountEpoch"],
    ["grant.accepted_connection", "grant.body.connectionId", "device.connectionId"],
    ["grant.accepted_agent", "facts.agentServed", "facts.trueValue"],
    ["grant.accepted_signature", "facts.signatureValid", "facts.trueValue"],
    ["grant.accepted_pinned", "facts.kidPinned", "facts.trueValue"],
    ["grant.accepted_origin", "facts.originMatches", "facts.trueValue"],
    ["grant.accepted_scopes", "expect.effectiveScopes", "facts.effectiveScopes"],
  ].map(([id, left, right]) => inv(id, "case.grant", "same", left, right, whenOutcome("accepted"))),
  inv("grant.accepted_in_time", "case.grant", "le", "device.receivedAt", ["grant.body.expiresAt"], { offset: P.skew_ms, ...whenOutcome("accepted") }),
  inv("renew.extended_signature", "case.renew", "same", "facts.signatureValid", "facts.trueValue", whenOutcome("extended")),
  inv("renew.extended_pinned", "case.renew", "same", "facts.kidPinned", "facts.trueValue", whenOutcome("extended")),
  inv("renew.extended_live", "case.renew", "same", "grant.status", "facts.liveValue", whenOutcome("extended")),
  inv("renew.within_grant", "case.renew", "le", "renew.body.until", ["grant.body.expiresAt"], whenOutcome("extended")),
  inv("renew.authority_within_grant", "case.renew", "le", "expect.authorityUntil", ["grant.body.expiresAt"], whenOutcome("extended")),
  inv("renew.authority_window", "case.renew", "le", "expect.authorityUntil", ["device.receivedAt"], { offset: P.authority_window_ms, ...whenOutcome("extended") }),
  inv("revoke.applied_signature", "case.revoke", "same", "facts.signatureValid", "facts.trueValue", whenOutcome("applied")),
  inv("revoke.applied_pinned", "case.revoke", "same", "facts.kidPinned", "facts.trueValue", whenOutcome("applied")),
  inv("revoke.applied_device", "case.revoke", "same", "revoke.body.deviceServiceId", "device.deviceServiceId", whenOutcome("applied")),
  inv("revoke.applied_epoch", "case.revoke", "same", "revoke.body.enrollmentEpoch", "device.enrollmentEpoch", whenOutcome("applied")),
  inv("revoke.applied_newer", "case.revoke", "le", "lastRevokeSeq", ["revoke.body.revokeSeq"], { offset: -1, ...whenOutcome("applied") }),
  inv("approval.valid_signature", "case.approval", "same", "facts.signatureValid", "facts.trueValue", whenOutcome("valid")),
  inv("approval.valid_command", "case.approval", "same", "approve.body.commandHash", "commandHash", whenOutcome("valid")),
  inv("approval.valid_capability", "case.approval", "same", "approve.body.capability", "capability", whenOutcome("valid")),
  inv("approval.valid_device", "case.approval", "same", "approve.body.deviceServiceId", "device.deviceServiceId", whenOutcome("valid")),
  inv("approval.valid_account", "case.approval", "same", "approve.body.accountEpoch", "device.accountEpoch", whenOutcome("valid")),
  inv("approval.valid_key", "case.approval", "same", "approve.kid", "device.approvalKey.kid", whenOutcome("valid")),
  inv("approval.valid_unexpired", "case.approval", "le", "device.now", ["approve.body.expiresAt"], whenOutcome("valid")),
  inv("approval.valid_hash", "case.approval", "same", "expect.approvalHash", "facts.approvalHash", whenOutcome("valid")),
  inv("enroll.identity_signed", "case.enroll", "same", "facts.identityValid", "facts.trueValue", whenOutcome("enrolled")),
  inv("enroll.approval_signed", "case.enroll", "same", "facts.approvalValid", "facts.trueValue", whenOutcome("enrolled")),
  inv("enroll.first_epoch", "case.enroll", "eq", "request.body.enrollmentEpoch", ["facts.one"], whenOutcome("enrolled")),
  inv("enroll.owner", "case.enroll", "same", "request.body.matrix.userId", "ownerUserId", whenOutcome("enrolled")),
  inv("rotate.identity_signed", "case.enroll", "same", "facts.identityValid", "facts.trueValue", whenOutcome("rotated")),
  inv("rotate.approval_signed", "case.enroll", "same", "facts.approvalValid", "facts.trueValue", whenOutcome("rotated")),
  inv("rotate.previous_approval_signed", "case.enroll", "same", "facts.previousApprovalValid", "facts.trueValue", whenOutcome("rotated")),
  inv("rotate.previous_kid", "case.enroll", "same", "request.body.previousApprovalKid", "stored.approvalKeyId", whenOutcome("rotated")),
  inv("rotate.next_epoch", "case.enroll", "eq", "request.body.enrollmentEpoch", ["stored.enrollmentEpoch"], { offset: 1, ...whenOutcome("rotated") }),
  inv("rotate.same_service", "case.enroll", "same", "request.body.deviceServiceId", "stored.deviceServiceId", whenOutcome("rotated")),
  inv("rotate.owner", "case.enroll", "same", "request.body.matrix.userId", "ownerUserId", whenOutcome("rotated")),
];

const MACHINES = {
  ledger: {
    states: LEDGER, initial: ["not_started"], terminal: ["completed", "failed_no_effect", "unknown", "refused"],
    transitions: [
      ["not_started", "refused", "admission_refused"], ["not_started", "started", "admitted_before_spawn"],
      ["not_started", "failed_no_effect", "restart_before_spawn"], ["started", "completed", "exited"],
      ["started", "failed_no_effect", "failed_before_effect"], ["started", "unknown", "restart_or_stop_mid_effect"],
    ],
  },
  connection: {
    states: ["closed", "hello_sent", "challenged", "ready", "status_exchanged"], initial: ["closed"], terminal: [],
    transitions: [
      ["closed", "hello_sent", "connect"], ["hello_sent", "challenged", "challenge"], ["challenged", "ready", "proof_accepted"],
      ["ready", "status_exchanged", "status"], ["hello_sent", "closed", "refused"], ["challenged", "closed", "refused"],
      ["ready", "closed", "drop"], ["status_exchanged", "closed", "drop"], ["status_exchanged", "closed", "sleep"],
      ["status_exchanged", "closed", "stop"], ["ready", "closed", "sleep"],
    ],
  },
  enrollment: {
    states: ["absent", "active", "revoked"], initial: ["absent"], terminal: ["revoked"],
    transitions: [["absent", "active", "enroll"], ["active", "active", "rotate"], ["active", "revoked", "revoke"]],
  },
};

// ------------------------------------------------------------------ fixtures

const SIGNER_KEYS = { macbookIdentity: "macbook.identity", macbookApproval: "macbook.approval", controller: "controller.active" };
const ctrlKid = kid("controller.active");
const controllerKeys = [{ kid: ctrlKid, publicKey: spkiB64u("controller.active") }];

export const baseDevice = (extra = {}) => ({
  ownerUserId: ID.owner, deviceServiceId: ID.macbook, enrollmentEpoch: 3, accountEpoch: 7, connectionId: ID.connection,
  connectionEpoch: 12, signedIn: true, paused: false, localScopes: [...CAPABILITIES], cloudAgents: [ID.agent],
  pinnedControllerKeys: [ctrlKid], controllerKeys, receivedAt: T0 + 2000, ...extra,
});

const ORIGIN_HASH = "o4n7hY3cB0kT2xW9vR5mL8qJ1fD6sA3zE0pU7iK4gN2";

export const baseGrant = (extra = {}) => ({
  grantId: ID.grant, ownerUserId: ID.owner, agentPrincipal: ID.agentPrincipal, agentUserId: ID.agent,
  invocationId: ID.invocation, roomId: ID.room, eventId: ID.event, originKind: "device", originAssertionHash: ORIGIN_HASH,
  writerEpoch: { leaseGeneration: 41, leaseTokenHash: leaseTokenHash(ID.leaseToken) },
  targetDeviceServiceId: ID.macbook, enrollmentEpoch: 3, accountEpoch: 7, scopes: ["terminal", "files", "computer"],
  connectionId: ID.connection, issuedAt: T0, expiresAt: T0 + 1800000, ...extra,
});

const ORIGIN_LOG = [{ assertionHash: ORIGIN_HASH, roomId: ID.room, eventId: ID.event }];

export function baseExecute(extra = {}) {
  const args = extra.args ?? { command: "mkdir -p ~/Desktop/s1-demo && date +%F > ~/Desktop/s1-demo/hello.txt", timeout: 60 };
  return {
    commandId: ID.commands[0], grantId: ID.grant, seq: 5, connectionId: ID.connection, connectionEpoch: 12,
    deviceServiceId: ID.macbook, enrollmentEpoch: 3, accountEpoch: 7, tool: "terminal", toolVersion: 1, args,
    argsHash: argsHash(args), inputManifestHash: null, needs: [], proposedEffect: "ordinary",
    admitBy: T0 + 1000 + P.admission_ms, timeoutMs: 120000, issuedAt: T0 + 1000, ...extra,
  };
}

export function verifyFrame(frameValue, keyMaterial) {
  const material = keyMaterial.find((key) => key.kid === frameValue.kid);
  if (!material) return false;
  const key = { key: Buffer.from(material.publicKey, "base64url"), format: "der", type: "spki" };
  const signature = Buffer.from(frameValue.sig, "base64url");
  const bytes = deviceSignedBytes(frameValue.type, frameValue.body);
  try {
    return material.publicKey.length === 59
      ? verify(null, bytes, key, signature)
      : verify("sha256", bytes, { ...key, dsaEncoding: "ieee-p1363" }, signature);
  } catch { return false; }
}

function executeCase(name, { device = baseDevice(), grant = {}, execute, signer = SIGNER_KEYS.controller, tamper, seen = [],
  originLog = ORIGIN_LOG, standingGrants = [], expect }) {
  const g = { body: baseGrant(), status: "live", lastSeq: 4, effectiveScopes: ["terminal", "files", "computer"],
    authorityUntil: T0 + 15000, ...grant };
  let frameValue = envelope("Execute", execute ?? baseExecute(), signer);
  if (tamper) frameValue = tamper(frameValue);
  const body = frameValue.body;
  const commandHash = messageHash("Execute", body);
  const facts = {
    signatureValid: verifyFrame(frameValue, device.controllerKeys), kidPinned: device.pinnedControllerKeys.includes(frameValue.kid),
    argsHash: argsHash(body.args), commandHash, commandIdSeen: seen.some((entry) => entry.commandId === body.commandId),
    originMatches: g.body.originKind !== "device" || g.body.targetDeviceServiceId !== device.deviceServiceId ||
      originLog.some((entry) => entry.assertionHash === g.body.originAssertionHash && entry.roomId === g.body.roomId && entry.eventId === g.body.eventId),
    liveValue: "live", trueValue: true, falseValue: false,
  };
  return { name, device, grant: g, seen, originLog, standingGrants, execute: frameValue, facts, expect };
}

function grantCase(name, { device = baseDevice(), body = {}, signer = SIGNER_KEYS.controller, tamper, originLog = ORIGIN_LOG, expect }) {
  let frameValue = envelope("TurnGrant", baseGrant(body), signer);
  if (tamper) frameValue = tamper(frameValue);
  const g = frameValue.body;
  const effectiveScopes = g.scopes.filter((scope) => device.localScopes.includes(scope));
  const facts = {
    signatureValid: verifyFrame(frameValue, device.controllerKeys), kidPinned: device.pinnedControllerKeys.includes(frameValue.kid),
    agentServed: device.cloudAgents.includes(g.agentUserId),
    originMatches: g.originKind !== "device" || g.targetDeviceServiceId !== device.deviceServiceId ||
      originLog.some((entry) => entry.assertionHash === g.originAssertionHash && entry.roomId === g.roomId && entry.eventId === g.eventId),
    effectiveScopes, trueValue: true, falseValue: false,
  };
  return { name, device, originLog, grant: frameValue, facts, expect };
}

function enrollBody(extra = {}) {
  return {
    deviceServiceId: ID.macbook, displayName: "MacBook Pro", platform: "macos", osVersion: "26.6.2",
    identityKey: spkiB64u("macbook.identity"), approvalKey: spkiB64u("macbook.approval"),
    matrix: { userId: ID.owner, deviceId: ID.macbookMatrixDevice, fingerprint: ID.macbookFingerprint },
    enrollmentEpoch: 1, scopes: [...CAPABILITIES], controllerKeys: [ctrlKid], issuedAt: T0 - 86400000, ...extra,
  };
}
function enrollRequest(body, { identity = "macbook.identity", approval = "macbook.approval", previous } = {}) {
  const bytes = deviceSignedBytes("EnrollDevice", body);
  return { body, sigs: { identity: signWith(identity, bytes), approval: signWith(approval, bytes),
    ...(previous ? { previousApproval: signWith(previous, bytes) } : {}) } };
}
export function verifyP256(spkiB64, bytes, signature) {
  try {
    return verify("sha256", bytes, { key: Buffer.from(spkiB64, "base64url"), format: "der", type: "spki", dsaEncoding: "ieee-p1363" },
      Buffer.from(signature, "base64url"));
  } catch { return false; }
}
function enrollCase(name, { stored = null, otherActive = [], request, activeControllerKeys = [ctrlKid], expect }) {
  const bytes = deviceSignedBytes("EnrollDevice", request.body);
  const facts = {
    identityValid: verifyP256(request.body.identityKey, bytes, request.sigs.identity),
    approvalValid: verifyP256(request.body.approvalKey, bytes, request.sigs.approval),
    previousApprovalValid: Boolean(stored && request.sigs.previousApproval && verifyP256(stored.approvalKey, bytes, request.sigs.previousApproval)),
    one: 1, trueValue: true, falseValue: false,
  };
  return { name, ownerUserId: ID.owner, activeControllerKeys, stored, otherActive, request, facts, expect };
}
const storedMacbook = (extra = {}) => ({ ownerUserId: ID.owner, deviceServiceId: ID.macbook, enrollmentEpoch: 3,
  approvalKeyId: kid("macbook.approval"), approvalKey: spkiB64u("macbook.approval"), state: "active", ...extra });

// `commandHash` and `capability` are what the case PRESENTS for checking; the signed record always
// approves the github command for `ssh_agent` (override the record only through `body`). An
// override must never reach the record, or a "wrong_command" case would approve its own command.
function approvalCase(name, { body = {}, signer = "macbook.approval", device = {}, commandHash, capability = "ssh_agent", expect }) {
  if ("commandHash" in body || "capability" in body) throw new Error(`${name}: override the presented commandHash or capability, never the signed record's`);
  const approved = messageHash("Execute", baseExecute({ commandId: ID.commands[2], args: { command: "ssh -T git@github.com" }, needs: ["ssh_agent"], proposedEffect: "ssh_agent" }));
  const command = commandHash ?? approved;
  const record = { deviceServiceId: ID.macbook, accountEpoch: 7, commandHash: approved, capability: "ssh_agent",
    target: "ssh -T git@github.com", destination: "github.com:22", createdAt: T0 + 3000, expiresAt: T0 + 3000 + P.approval_ms,
    nonce: nonce16(`approval ${name}`), ...body };
  const frameValue = envelope("Approve", record, signer);
  const d = { deviceServiceId: ID.macbook, accountEpoch: 7, approvalKey: { kid: kid("macbook.approval"), publicKey: spkiB64u("macbook.approval") },
    usedNonces: [], now: T0 + 4000, ...device };
  const facts = { signatureValid: verifyP256(d.approvalKey.publicKey, deviceSignedBytes("Approve", record), frameValue.sig) && frameValue.kid === d.approvalKey.kid,
    approvalHash: messageHash("Approve", record), trueValue: true, falseValue: false };
  return { name, device: d, commandHash: command, capability, approve: frameValue, facts, expect };
}

// ------------------------------------------------------------------ reference verdicts
//
// The device's own check order for approvals, renewals and revokes (README; WS-3a's admission
// module implements the same order). The builder runs every `case.approval`, `case.renew` and
// `case.revoke` fixture through these and refuses to write a pack whose accepted case expects
// anything else, so a case can never expect an outcome its inputs cannot produce.

export function approvalVerdict(c) {
  const r = c.approve.body;
  const invalid = (reason) => ({ outcome: "invalid", reason });
  if (c.approve.kid !== c.device.approvalKey.kid) return invalid("wrong_key");
  if (!verifyP256(c.device.approvalKey.publicKey, deviceSignedBytes("Approve", r), c.approve.sig)) return invalid("bad_signature");
  if (r.deviceServiceId !== c.device.deviceServiceId) return invalid("wrong_device");
  if (r.accountEpoch !== c.device.accountEpoch) return invalid("stale_account_epoch");
  if (r.commandHash !== c.commandHash) return invalid("wrong_command");
  if (r.capability !== c.capability) return invalid("wrong_capability");
  if (r.expiresAt - r.createdAt > P.approval_ms || r.expiresAt < r.createdAt) return invalid("window");
  if (c.device.now > r.expiresAt) return invalid("expired");
  if (c.device.usedNonces.includes(r.nonce)) return invalid("used");
  return { outcome: "valid", approvalHash: messageHash("Approve", r) };
}

export function renewVerdict(c) {
  const ignored = (reason) => ({ outcome: "ignored", reason });
  if (!c.device.pinnedControllerKeys.includes(c.renew.kid)) return ignored("unpinned_controller_key");
  if (!verifyFrame(c.renew, c.device.controllerKeys)) return ignored("bad_signature");
  if (c.grant.body.grantId !== c.renew.body.grantId) return ignored("unknown_grant");
  if (c.grant.status !== "live") return ignored("stopped");
  if (c.renew.body.until > c.grant.body.expiresAt) return ignored("past_grant");
  if (c.renew.body.until > c.device.receivedAt + P.authority_window_ms) return ignored("window");
  return { outcome: "extended", authorityUntil: c.renew.body.until };
}

export function revokeVerdict(c) {
  const ignored = (reason) => ({ outcome: "ignored", reason });
  if (!c.device.pinnedControllerKeys.includes(c.revoke.kid)) return ignored("unpinned_controller_key");
  if (!verifyFrame(c.revoke, c.device.controllerKeys)) return ignored("bad_signature");
  if (c.revoke.body.deviceServiceId !== c.device.deviceServiceId) return ignored("wrong_device");
  if (c.revoke.body.enrollmentEpoch !== c.device.enrollmentEpoch) return ignored("other_epoch");
  if (c.revoke.body.revokeSeq <= c.lastRevokeSeq) return ignored("older_revoke");
  return { outcome: "applied" };
}

/** Throw unless every accepted case expects its reference verdict and every reject case does not. */
export function checkCaseVerdicts(fixtures, verdicts) {
  for (const [file, entry] of Object.entries(fixtures)) {
    const verdict = verdicts[entry.message];
    if (!verdict) continue;
    const reference = verdict(entry.value);
    const agrees = canonicalJson(reference) === canonicalJson(entry.value.expect);
    if (agrees !== (entry.expect === "accept")) {
      throw new Error(`${file}: expects ${JSON.stringify(entry.value.expect)}, the reference verdict is ${JSON.stringify(reference)}`);
    }
  }
}

function renewCase(name, { until, status = "live", signer = SIGNER_KEYS.controller, tamper, device = baseDevice({ receivedAt: T0 + 60000 }), grantBody = {}, expect }) {
  let frameValue = envelope("Renew", { grantId: ID.grant, until }, signer);
  if (tamper) frameValue = tamper(frameValue);
  const facts = { signatureValid: verifyFrame(frameValue, device.controllerKeys), kidPinned: device.pinnedControllerKeys.includes(frameValue.kid),
    liveValue: "live", trueValue: true, falseValue: false };
  return { name, device, grant: { body: baseGrant(grantBody), status }, renew: frameValue, facts, expect };
}

function revokeCase(name, { body = {}, last = 4, signer = SIGNER_KEYS.controller, tamper, expect }) {
  let frameValue = envelope("Revoke", { deviceServiceId: ID.macbook, enrollmentEpoch: 3, revokeSeq: 5, ...body }, signer);
  if (tamper) frameValue = tamper(frameValue);
  const device = baseDevice();
  const facts = { signatureValid: verifyFrame(frameValue, device.controllerKeys), kidPinned: device.pinnedControllerKeys.includes(frameValue.kid),
    trueValue: true, falseValue: false };
  return { name, device, lastRevokeSeq: last, revoke: frameValue, facts, expect };
}

const canonicalVectors = () => {
  const ok = (name, inputJson) => {
    const canonical = canonicalJson(JSON.parse(inputJson));
    return { name, inputJson, result: "ok", canonical, sha256: sha256Hex(utf8(canonical)) };
  };
  const err = (name, inputJson, error) => {
    let threw = false;
    try { canonicalJson(JSON.parse(inputJson)); } catch { threw = true; }
    if (!threw) throw new Error(`canonical vector ${name} was expected to fail`);
    return { name, inputJson, result: "error", error };
  };
  return { vectors: [
    ok("scalars", "[null,true,false,0,-1,9007199254740991,-9007199254740991,\"\"]"),
    ok("sorted keys, nested", "{\"b\":{\"z\":1,\"a\":[3,2,1]},\"a\":{},\"c\":[]}"),
    ok("no whitespace survives", " { \"k\" : [ 1 , 2 ] , \"j\" : \"v\" } "),
    ok("string escapes as JSON.stringify", "{\"s\":\"quote\\\" backslash\\\\ slash/ nl\\n tab\\t cr\\r bs\\b ff\\f nul\\u0000 us\\u001f del\\u007f ls\\u2028 ps\\u2029\"}"),
    ok("non-ASCII stays raw UTF-8", "{\"vi\":\"Tiếng Việt\",\"zh\":\"中文\",\"emoji\":\"\\ud83d\\ude00\"}"),
    ok("strings are NFC-normalized", "{\"decomposed\":\"Vie\\u0323\\u0302t\",\"composed\":\"Việt\"}"),
    ok("keys are NFC-normalized", "{\"cafe\\u0301\":1}"),
    ok("keys sort by UTF-16 code unit, not code point", "{\"\\uff61\":1,\"\\ud83d\\ude00\":2,\"z\":3,\"Z\":4,\"\\u00e9\":5}"),
    ok("integer-valued number tokens are integers", "{\"a\":1.0,\"b\":1e3,\"c\":-0,\"d\":0.5e1}"),
    ok("digest-v2 content example", "{\"msgtype\":\"m.text\",\"body\":\"Make hello.txt\",\"m.mentions\":{\"user_ids\":[\"@agent-5e6f7a8b9c0d1e2f3a4b:atumplatform.com\"]}}"),
    err("fraction", "{\"a\":1.5}", "unsafe_number"),
    err("beyond safe integer", "{\"a\":9007199254740992}", "unsafe_number"),
    err("lone surrogate in a string", "{\"a\":\"\\ud800\"}", "not_scalar_value"),
    err("lone surrogate in a key", "{\"\\udc00\":1}", "not_scalar_value"),
    err("keys collide after NFC", "{\"e\\u0301\":1,\"\\u00e9\":2}", "nfc_key_collision"),
  ] };
};

export function publicKeys() {
  return {
    note: "Public halves of the throwaway test keys that sign these vectors. Their private halves are not published; production code must never trust these keys.",
    keys: Object.entries(KEYS).map(([name, entry]) => ({ name, alg: entry.alg, kid: kid(name), publicKey: spkiB64u(name) })),
  };
}

export function buildDeviceService() {
  const fx = {};
  const add = (file, message, value, expect = "accept", violation) => {
    fx[`fixtures/${file}`] = { message, value, expect, ...(violation ? { violation } : {}) };
  };
  const machine = (file, name, steps, expect = "accept") => {
    fx[`fixtures/${file}`] = { machine: name, value: { steps }, expect, ...(expect === "reject" ? { violation: "transition" } : {}) };
  };

  // Frames, one accepted example each.
  const hello = { deviceServiceId: ID.macbook, enrollmentEpoch: 3, accountEpoch: 7, bootId: ID.bootId,
    connectionNonce: rand32("connection nonce 1"), policyVersion: 1, appVersion: "0.18.0", matrixDeviceId: ID.macbookMatrixDevice,
    capabilities: { terminal: true, files: true, computer: { available: true } }, sentAt: T0 - 5000 };
  const helloFrame = envelope("Hello", hello, "macbook.identity");
  const helloHash = messageHash("Hello", hello);
  add("hello.frame.json", "frame.Hello", helloFrame);
  add("challenge.frame.json", "frame.Challenge", envelope("Challenge", { connectionId: ID.connection, challenge: rand32("challenge 1"), helloHash, issuedAt: T0 - 4900 }, "controller.active"));
  add("proof.frame.json", "frame.Proof", envelope("Proof", { connectionId: ID.connection, challenge: rand32("challenge 1"), helloHash }, "macbook.identity"));
  add("ready.frame.json", "frame.Ready", envelope("Ready", { connectionId: ID.connection, connectionEpoch: 12, heartbeatMs: 5000, serverTime: T0 - 4800 }, "controller.active"));
  add("turn-grant.frame.json", "frame.TurnGrant", envelope("TurnGrant", baseGrant(), "controller.active"));
  add("turn-grant-schedule.frame.json", "frame.TurnGrant", envelope("TurnGrant", (() => { const { invocationId: _i, roomId: _r, eventId: _e, ...g } = baseGrant({ originKind: "schedule", originAssertionHash: null, occurrenceId: ID.occurrence, targetDeviceServiceId: ID.mini }); return g; })(), "controller.active"));
  add("grant-ack-accepted.frame.json", "frame.GrantAck", envelope("GrantAck", { grantId: ID.grant, accepted: true, effectiveScopes: ["terminal", "files", "computer"] }, "macbook.identity"));
  add("grant-ack-refused.frame.json", "frame.GrantAck", envelope("GrantAck", { grantId: ID.grant, accepted: false, refusal: "origin_not_mine", effectiveScopes: [] }, "macbook.identity"));
  const execute = baseExecute();
  add("execute.frame.json", "frame.Execute", envelope("Execute", execute, "controller.active"));
  add("execute-send-file.frame.json", "frame.Execute", envelope("Execute", baseExecute({ commandId: ID.commands[3], seq: 6, tool: "send_file", args: { path: "~/Desktop/s1-demo/hello.txt" }, inputManifestHash: null }), "controller.active"));
  add("renew.frame.json", "frame.Renew", envelope("Renew", { grantId: ID.grant, until: T0 + 15000 }, "controller.active"));
  const commandHash = messageHash("Execute", execute);
  const receipt = { commandId: execute.commandId, commandHash, seq: 5, state: "completed",
    result: { exitCode: 0, output: "" }, artifacts: [], startedAt: T0 + 2100, endedAt: T0 + 2400 };
  add("receipt-completed.frame.json", "frame.Receipt", envelope("Receipt", receipt, "macbook.identity"));
  add("receipt-refused.frame.json", "frame.Receipt", envelope("Receipt", { commandId: ID.commands[1], commandHash: messageHash("Execute", baseExecute({ commandId: ID.commands[1], seq: 6 })), seq: 6, state: "refused", refusal: "args_hash_mismatch", artifacts: [] }, "macbook.identity"));
  const fileBytes = utf8("2026-10-04\n");
  add("receipt-send-file.frame.json", "frame.Receipt", envelope("Receipt", { commandId: ID.commands[3], commandHash: messageHash("Execute", baseExecute({ commandId: ID.commands[3], seq: 6, tool: "send_file", args: { path: "~/Desktop/s1-demo/hello.txt" } })), seq: 6, state: "completed", result: { data: { name: "hello.txt" } }, artifacts: [{ name: "hello.txt", size: fileBytes.length, sha256: b64u(Buffer.from(sha256Hex(fileBytes), "hex")) }], startedAt: T0 + 5000, endedAt: T0 + 5050 }, "macbook.identity"));
  add("status-query.frame.json", "frame.StatusQuery", envelope("StatusQuery", { commandIds: [ID.commands[0], ID.commands[1]] }, "controller.active"));
  add("status.frame.json", "frame.Status", envelope("Status", { receipts: [receipt] }, "macbook.identity"));
  add("cancel.frame.json", "frame.Cancel", envelope("Cancel", { grantId: ID.grant, commandId: ID.commands[0], reason: "turn_stopped" }, "controller.active"));
  add("revoke.frame.json", "frame.Revoke", envelope("Revoke", { deviceServiceId: ID.macbook, enrollmentEpoch: 3, revokeSeq: 5 }, "controller.active"));
  add("stop.frame.json", "frame.Stop", envelope("Stop", { reason: "local_stop", accountEpoch: 7, grantIds: [ID.grant] }, "macbook.identity"));
  add("origin-receipt.frame.json", "frame.OriginReceipt", envelope("OriginReceipt", { assertionHash: ORIGIN_HASH, roomId: ID.room, eventId: ID.event }, "macbook.identity"));
  add("approve.frame.json", "frame.Approve", envelope("Approve", { deviceServiceId: ID.macbook, accountEpoch: 7, commandHash, capability: "ssh_agent", target: "ssh -T git@github.com", destination: "github.com:22", createdAt: T0 + 3000, expiresAt: T0 + 63000, nonce: nonce16("approve frame") }, "macbook.approval"));
  add("artifact-chunk.header.json", "artifact_chunk.header", { commandId: ID.commands[3], name: "hello.txt", offset: 0, size: fileBytes.length });

  // Structural rejects.
  add("execute-missing-args-hash.frame.json", "frame.Execute", (() => { const f = envelope("Execute", execute, "controller.active"); const { argsHash: _a, ...body } = f.body; return { ...f, body }; })(), "reject", "missing");
  add("execute-admission-too-long.frame.json", "frame.Execute", envelope("Execute", baseExecute({ admitBy: T0 + 1000 + P.admission_ms + 1 }), "controller.active"), "reject", "invariant");
  add("execute-unknown-field.frame.json", "frame.Execute", envelope("Execute", { ...execute, priority: 1 }, "controller.active"), "reject", "unknown_field");
  add("turn-grant-too-long.frame.json", "frame.TurnGrant", envelope("TurnGrant", baseGrant({ expiresAt: T0 + P.grant_max_ms + 1 }), "controller.active"), "reject", "invariant");
  add("turn-grant-carries-lease-token.frame.json", "frame.TurnGrant", envelope("TurnGrant", baseGrant({ writerEpoch: { leaseGeneration: 41, leaseTokenHash: leaseTokenHash(ID.leaseToken), leaseToken: ID.leaseToken } }), "controller.active"), "reject", "forbidden_field");
  add("ready-wrong-heartbeat.frame.json", "frame.Ready", envelope("Ready", { connectionId: ID.connection, connectionEpoch: 12, heartbeatMs: 3000, serverTime: T0 }, "controller.active"), "reject", "const");
  add("receipt-unknown-state.frame.json", "frame.Receipt", envelope("Receipt", { ...receipt, state: "partial" }, "macbook.identity"), "reject", "enum");
  add("envelope-version-2.frame.json", "frame.Hello", { ...helloFrame, v: 2 }, "reject", "const");
  add("approve-window-too-long.frame.json", "frame.Approve", envelope("Approve", { deviceServiceId: ID.macbook, accountEpoch: 7, commandHash, capability: "ssh_agent", target: "ssh -T git@github.com", createdAt: T0, expiresAt: T0 + P.approval_ms + 1, nonce: nonce16("approve long") }, "macbook.approval"), "reject", "invariant");

  // Routes.
  const first = enrollRequest(enrollBody());
  add("enroll.request.json", "enroll.request", first);
  const rotationBody = enrollBody({ enrollmentEpoch: 4, approvalKey: spkiB64u("macbook.approval.rotated"), previousApprovalKid: kid("macbook.approval"), issuedAt: T0 - 3600000 });
  const rotation = enrollRequest(rotationBody, { approval: "macbook.approval.rotated", previous: "macbook.approval" });
  add("enroll-rotation.request.json", "enroll.request", rotation);
  add("enroll-names-owner.request.json", "enroll.request", { ...first, body: { ...first.body, ownerPrincipal: ID.ownerPrincipal } }, "reject", "forbidden_field");
  const record = { deviceServiceId: ID.macbook, displayName: "MacBook Pro", platform: "macos", identityKeyId: kid("macbook.identity"),
    approvalKeyId: kid("macbook.approval"), matrix: { deviceId: ID.macbookMatrixDevice, fingerprint: ID.macbookFingerprint },
    enrollmentEpoch: 3, scopes: [...CAPABILITIES], pinnedControllerKeys: [ctrlKid], state: "active", revokeSeq: 4,
    createdAt: T0 - 864000000, rotatedAt: T0 - 86400000, revokedAt: null };
  add("device-service.response.json", "device_service.response", record);
  add("device-services.list.response.json", "device_services.list.response", { deviceServices: [record, { ...record, deviceServiceId: ID.mini, displayName: "Mac mini", identityKeyId: kid("mini.identity"), approvalKeyId: kid("mini.approval"), matrix: { deviceId: ID.miniMatrixDevice, fingerprint: ID.miniFingerprint }, enrollmentEpoch: 1, revokeSeq: 0, rotatedAt: null }] });
  add("device-service-leaks-key.response.json", "device_service.response", { ...record, identityKey: spkiB64u("macbook.identity") }, "reject", "unknown_field");
  add("controller-keys.response.json", "controller_keys.response", { keys: [
    { kid: ctrlKid, alg: "Ed25519", publicKey: spkiB64u("controller.active"), state: "active", createdAt: T0 - 864000000 },
    { kid: kid("controller.retired"), alg: "Ed25519", publicKey: spkiB64u("controller.retired"), state: "retired", createdAt: T0 - 1728000000 },
  ] });
  add("devices.list.request.json", "devices.list.request", { executorId: ID.executor, operation: "list" });
  add("devices-names-agent.list.request.json", "devices.list.request", { executorId: ID.executor, operation: "list", agentPrincipal: ID.agentPrincipal }, "reject", "forbidden_field");
  add("devices.list.response.json", "devices.list.response", { deviceServices: [{ deviceServiceId: ID.macbook, displayName: "MacBook Pro",
    identityKey: spkiB64u("macbook.identity"), identityKeyId: kid("macbook.identity"), approvalKeyId: kid("macbook.approval"),
    matrixDeviceId: ID.macbookMatrixDevice, matrixFingerprint: ID.macbookFingerprint, enrollmentEpoch: 3, scopes: [...CAPABILITIES],
    pinnedControllerKeys: [ctrlKid], state: "active", revokeSeq: 4 }] });
  add("error-rotation.response.json", "error.response", { error: "matrix_403", details: { reason: "rotation_unauthorized" } });

  // Machines.
  machine("ledger-completed.sequence.json", "ledger", [{ from: "not_started", to: "started", event: "admitted_before_spawn" }, { from: "started", to: "completed", event: "exited" }]);
  machine("ledger-refused.sequence.json", "ledger", [{ from: "not_started", to: "refused", event: "admission_refused" }]);
  machine("ledger-crash-mid-effect.sequence.json", "ledger", [{ from: "not_started", to: "started", event: "admitted_before_spawn" }, { from: "started", to: "unknown", event: "restart_or_stop_mid_effect" }]);
  machine("ledger-crash-before-spawn.sequence.json", "ledger", [{ from: "not_started", to: "failed_no_effect", event: "restart_before_spawn" }]);
  machine("ledger-rerun-after-completion.sequence.json", "ledger", [{ from: "not_started", to: "started", event: "admitted_before_spawn" }, { from: "started", to: "completed", event: "exited" }, { from: "completed", to: "started", event: "admitted_before_spawn" }], "reject");
  machine("ledger-unknown-retried.sequence.json", "ledger", [{ from: "not_started", to: "started", event: "admitted_before_spawn" }, { from: "started", to: "unknown", event: "restart_or_stop_mid_effect" }, { from: "unknown", to: "started", event: "admitted_before_spawn" }], "reject");
  machine("connection-ready.sequence.json", "connection", [{ from: "closed", to: "hello_sent", event: "connect" }, { from: "hello_sent", to: "challenged", event: "challenge" }, { from: "challenged", to: "ready", event: "proof_accepted" }, { from: "ready", to: "status_exchanged", event: "status" }, { from: "status_exchanged", to: "closed", event: "sleep" }]);
  machine("connection-command-before-proof.sequence.json", "connection", [{ from: "closed", to: "hello_sent", event: "connect" }, { from: "hello_sent", to: "status_exchanged", event: "status" }], "reject");
  machine("enrollment-rotate.sequence.json", "enrollment", [{ from: "absent", to: "active", event: "enroll" }, { from: "active", to: "active", event: "rotate" }, { from: "active", to: "revoked", event: "revoke" }]);
  machine("enrollment-revived.sequence.json", "enrollment", [{ from: "absent", to: "active", event: "enroll" }, { from: "active", to: "revoked", event: "revoke" }, { from: "revoked", to: "active", event: "rotate" }], "reject");

  // Grant admission cases (README §5).
  const grantCases = [
    ["grant-accepted", {}, { outcome: "accepted", effectiveScopes: ["terminal", "files", "computer"] }],
    ["grant-scopes-intersected", { device: baseDevice({ localScopes: ["terminal", "files"] }) }, { outcome: "accepted", effectiveScopes: ["terminal", "files"] }],
    ["grant-wrong-owner", { body: { ownerUserId: ID.otherOwner } }, { outcome: "refused", refusal: "wrong_owner" }],
    ["grant-wrong-agent", { body: { agentUserId: ID.otherAgent, agentPrincipal: ID.otherAgentPrincipal } }, { outcome: "refused", refusal: "wrong_agent" }],
    ["grant-wrong-device", { body: { targetDeviceServiceId: ID.mini } }, { outcome: "refused", refusal: "wrong_device" }],
    ["grant-stale-enrollment", { body: { enrollmentEpoch: 2 } }, { outcome: "refused", refusal: "stale_enrollment" }],
    ["grant-stale-account-epoch", { body: { accountEpoch: 6 } }, { outcome: "refused", refusal: "stale_account_epoch" }],
    ["grant-stale-connection", { body: { connectionId: ID.oldConnection } }, { outcome: "refused", refusal: "stale_connection" }],
    ["grant-expired", { device: baseDevice({ receivedAt: T0 + 1800000 + P.skew_ms + 1 }) }, { outcome: "refused", refusal: "expired" }],
    ["grant-origin-not-mine", { body: { eventId: ID.otherEvent } }, { outcome: "refused", refusal: "origin_not_mine" }],
    ["grant-no-common-scope", { device: baseDevice({ localScopes: ["send_file"] }) }, { outcome: "refused", refusal: "scope" }],
    ["grant-unpinned-key", { signer: "foreign.ed25519" }, { outcome: "refused", refusal: "unpinned_controller_key" }],
    ["grant-bad-signature", { tamper: (f) => ({ ...f, sig: damage(f.sig) }) }, { outcome: "refused", refusal: "bad_signature" }],
    ["grant-signed-out", { device: baseDevice({ signedIn: false }) }, { outcome: "refused", refusal: "signed_out" }],
  ];
  for (const [name, options, expect] of grantCases) add(`${name}.case.json`, "case.grant", grantCase(name, { ...options, expect }));
  add("grant-accepted-wrong-owner.case.json", "case.grant", grantCase("grant accepted for another owner", { body: { ownerUserId: ID.otherOwner }, expect: { outcome: "accepted", effectiveScopes: ["terminal", "files", "computer"] } }), "reject", "invariant");
  add("grant-accepted-wrong-agent.case.json", "case.grant", grantCase("grant accepted for an agent this Mac does not serve", { body: { agentUserId: ID.otherAgent }, expect: { outcome: "accepted", effectiveScopes: ["terminal", "files", "computer"] } }), "reject", "invariant");

  // Execute admission cases (README §6).
  const sshExecute = baseExecute({ commandId: ID.commands[2], args: { command: "ssh -T git@github.com" }, needs: ["ssh_agent"], proposedEffect: "ssh_agent" });
  const executeCases = [
    ["execute-admitted", {}, { outcome: "admitted" }],
    ["execute-duplicate-returns-receipt", { seen: [{ commandId: ID.commands[0], commandHash: messageHash("Execute", baseExecute()) }], grant: { lastSeq: 5 } }, { outcome: "duplicate" }],
    ["execute-replayed-different-payload", { seen: [{ commandId: ID.commands[0], commandHash: messageHash("Execute", baseExecute({ args: { command: "true" } })) }], grant: { lastSeq: 5 } }, { outcome: "refused", refusal: "replayed" }],
    ["execute-replayed-old-seq", { execute: baseExecute({ commandId: ID.commands[4], seq: 4 }) }, { outcome: "refused", refusal: "replayed" }],
    ["execute-seq-gap", { execute: baseExecute({ seq: 7 }) }, { outcome: "refused", refusal: "seq_gap" }],
    ["execute-wrong-device", { execute: baseExecute({ deviceServiceId: ID.mini }) }, { outcome: "refused", refusal: "wrong_device" }],
    ["execute-stale-enrollment", { execute: baseExecute({ enrollmentEpoch: 2 }) }, { outcome: "refused", refusal: "stale_enrollment" }],
    ["execute-stale-account-epoch", { device: baseDevice({ accountEpoch: 8 }) }, { outcome: "refused", refusal: "stale_account_epoch" }],
    ["execute-stale-connection", { execute: baseExecute({ connectionId: ID.oldConnection }) }, { outcome: "refused", refusal: "stale_connection" }],
    ["execute-replay-after-reboot", { device: baseDevice({ connectionId: ID.rebootConnection, connectionEpoch: 13, receivedAt: T0 + 3000 }) }, { outcome: "refused", refusal: "stale_connection" }],
    ["execute-unpinned-key", { signer: "foreign.ed25519" }, { outcome: "refused", refusal: "unpinned_controller_key" }],
    ["execute-retired-key", { device: baseDevice({ pinnedControllerKeys: [kid("controller.retired")] }) }, { outcome: "refused", refusal: "unpinned_controller_key" }],
    ["execute-bad-signature", { tamper: (f) => ({ ...f, sig: damage(f.sig) }) }, { outcome: "refused", refusal: "bad_signature" }],
    ["execute-altered-args", { tamper: (f) => ({ ...f, body: { ...f.body, args: { ...f.body.args, command: "date +%F > ~/Desktop/s1-demo/other.txt" } } }) }, { outcome: "refused", refusal: "bad_signature" }],
    ["execute-args-hash-mismatch", { execute: { ...baseExecute(), argsHash: argsHash({ command: "true" }) } }, { outcome: "refused", refusal: "args_hash_mismatch" }],
    ["execute-expired", { device: baseDevice({ receivedAt: T0 + 1000 + P.admission_ms + P.skew_ms + 1 }), grant: { authorityUntil: T0 + 60000 } }, { outcome: "refused", refusal: "expired" }],
    ["execute-authority-lapsed", { device: baseDevice({ receivedAt: T0 + 16000 }), grant: { authorityUntil: T0 + 15000 } }, { outcome: "refused", refusal: "expired" }],
    ["execute-grant-stopped", { grant: { status: "stopped" } }, { outcome: "refused", refusal: "stopped" }],
    ["execute-signed-out", { device: baseDevice({ signedIn: false }) }, { outcome: "refused", refusal: "signed_out" }],
    ["execute-origin-not-mine", { grant: { body: baseGrant({ eventId: ID.otherEvent }) } }, { outcome: "refused", refusal: "origin_not_mine" }],
    ["execute-out-of-scope", { execute: baseExecute({ tool: "send_file", args: { path: "~/Downloads/report.pdf" } }) }, { outcome: "refused", refusal: "scope" }],
    ["execute-gui-while-paused", { device: baseDevice({ paused: true }), execute: baseExecute({ tool: "computer_use", args: { action: "click", coordinate: [640, 400] } }) }, { outcome: "refused", refusal: "paused" }],
    ["execute-protected-needs-approval", { execute: sshExecute }, { outcome: "needs_approval", capabilities: ["ssh_agent"] }],
    ["execute-protected-standing-grant", { execute: sshExecute, standingGrants: [{ capability: "ssh_agent", target: "*" }] }, { outcome: "admitted" }],
    ["execute-protected-undeclared-effect", { execute: baseExecute({ args: { command: "crontab -l" }, proposedEffect: "persistence" }) }, { outcome: "needs_approval", capabilities: ["persistence"] }],
  ];
  for (const [name, options, expect] of executeCases) add(`${name}.case.json`, "case.execute", executeCase(name, { ...options, expect }));
  const admittedAnyway = (file, name, options) => add(file, "case.execute", executeCase(name, { ...options, expect: { outcome: "admitted" } }), "reject", "invariant");
  admittedAnyway("execute-admitted-wrong-device.case.json", "admitted for another device", { execute: baseExecute({ deviceServiceId: ID.mini }) });
  admittedAnyway("execute-admitted-stale-epoch.case.json", "admitted on a stale account epoch", { device: baseDevice({ accountEpoch: 8 }) });
  admittedAnyway("execute-admitted-seq-gap.case.json", "admitted across a sequence gap", { execute: baseExecute({ seq: 7 }) });
  admittedAnyway("execute-admitted-altered-args.case.json", "admitted with arguments that do not match argsHash", { execute: { ...baseExecute(), argsHash: argsHash({ command: "true" }) } });
  admittedAnyway("execute-admitted-expired.case.json", "admitted after its admission deadline", { device: baseDevice({ receivedAt: T0 + 1000 + P.admission_ms + P.skew_ms + 1 }), grant: { authorityUntil: T0 + 60000 } });
  admittedAnyway("execute-admitted-unpinned-key.case.json", "admitted under an unpinned controller key", { signer: "foreign.ed25519" });
  admittedAnyway("execute-admitted-bad-signature.case.json", "admitted with a broken signature", { tamper: (f) => ({ ...f, sig: damage(f.sig) }) });
  admittedAnyway("execute-admitted-replay.case.json", "admitted a command ID it had already run", { seen: [{ commandId: ID.commands[0], commandHash: messageHash("Execute", baseExecute({ args: { command: "true" } })) }], grant: { lastSeq: 4 } });

  // Renew, revoke and approval cases.
  const renewDevice = baseDevice({ receivedAt: T0 + 60000 });
  add("renew-extended.case.json", "case.renew", renewCase("renew-extended", { until: T0 + 75000, expect: { outcome: "extended", authorityUntil: T0 + 75000 } }));
  add("renew-capped-at-grant.case.json", "case.renew", renewCase("renew-capped-at-grant", { until: T0 + 1800000, device: baseDevice({ receivedAt: T0 + 1795000 }), expect: { outcome: "extended", authorityUntil: T0 + 1800000 } }));
  add("renew-past-grant.case.json", "case.renew", renewCase("renew-past-grant", { until: T0 + 1800001, device: baseDevice({ receivedAt: T0 + 1795000 }), expect: { outcome: "ignored", reason: "past_grant" } }));
  add("renew-window-too-long.case.json", "case.renew", renewCase("renew-window-too-long", { until: T0 + 60000 + P.authority_window_ms + P.skew_ms + 1, device: renewDevice, expect: { outcome: "ignored", reason: "window" } }));
  add("renew-stopped-grant.case.json", "case.renew", renewCase("renew-stopped-grant", { until: T0 + 75000, status: "stopped", expect: { outcome: "ignored", reason: "stopped" } }));
  add("renew-unpinned-key.case.json", "case.renew", renewCase("renew-unpinned-key", { until: T0 + 75000, signer: "foreign.ed25519", expect: { outcome: "ignored", reason: "unpinned_controller_key" } }));
  add("renew-extended-past-grant.case.json", "case.renew", renewCase("renew accepted past the grant", { until: T0 + 1800001, device: baseDevice({ receivedAt: T0 + 1795000 }), expect: { outcome: "extended", authorityUntil: T0 + 1800001 } }), "reject", "invariant");
  add("revoke-applied.case.json", "case.revoke", revokeCase("revoke-applied", { expect: { outcome: "applied" } }));
  add("revoke-older-ignored.case.json", "case.revoke", revokeCase("revoke-older-ignored", { body: { revokeSeq: 4 }, expect: { outcome: "ignored", reason: "older_revoke" } }));
  add("revoke-other-epoch-ignored.case.json", "case.revoke", revokeCase("revoke-other-epoch-ignored", { body: { enrollmentEpoch: 2, revokeSeq: 9 }, expect: { outcome: "ignored", reason: "other_epoch" } }));
  add("revoke-unpinned-ignored.case.json", "case.revoke", revokeCase("revoke-unpinned-ignored", { signer: "foreign.ed25519", expect: { outcome: "ignored", reason: "unpinned_controller_key" } }));
  add("revoke-older-applied.case.json", "case.revoke", revokeCase("an older revoke applied over a newer one", { body: { revokeSeq: 3 }, expect: { outcome: "applied" } }), "reject", "invariant");
  const validApproval = approvalCase("approval-valid", { expect: null });
  validApproval.expect = { outcome: "valid", approvalHash: validApproval.facts.approvalHash };
  add("approval-valid.case.json", "case.approval", validApproval);
  add("approval-other-command.case.json", "case.approval", approvalCase("approval-other-command", { commandHash: messageHash("Execute", baseExecute({ commandId: ID.commands[3], args: { command: "ssh -T git@gitlab.com" } })), expect: { outcome: "invalid", reason: "wrong_command" } }));
  add("approval-other-capability.case.json", "case.approval", approvalCase("approval-other-capability", { capability: "keychain", expect: { outcome: "invalid", reason: "wrong_capability" } }));
  add("approval-expired.case.json", "case.approval", approvalCase("approval-expired", { device: { now: T0 + 3000 + P.approval_ms + 1 }, expect: { outcome: "invalid", reason: "expired" } }));
  add("approval-stale-account-epoch.case.json", "case.approval", approvalCase("approval-stale-account-epoch", { device: { accountEpoch: 8 }, expect: { outcome: "invalid", reason: "stale_account_epoch" } }));
  add("approval-identity-key.case.json", "case.approval", approvalCase("approval-identity-key", { signer: "macbook.identity", expect: { outcome: "invalid", reason: "wrong_key" } }));
  add("approval-used-twice.case.json", "case.approval", approvalCase("approval-used-twice", { device: { usedNonces: [nonce16("approval approval-used-twice")] }, expect: { outcome: "invalid", reason: "used" } }));
  const expiredValid = approvalCase("an expired approval accepted", { device: { now: T0 + 3000 + P.approval_ms + 1 }, expect: null });
  expiredValid.expect = { outcome: "valid", approvalHash: expiredValid.facts.approvalHash };
  add("approval-expired-accepted.case.json", "case.approval", expiredValid, "reject", "invariant");

  // Enrollment and rotation (DA route code, README §4).
  const otherMacbookDevice = { deviceServiceId: ID.mini, matrixDeviceId: ID.macbookMatrixDevice, identityKeyId: kid("mini.identity"), approvalKeyId: kid("mini.approval") };
  add("enroll-first.case.json", "case.enroll", enrollCase("enroll-first", { request: first, expect: { outcome: "enrolled", status: "201" } }));
  add("enroll-rotation.case.json", "case.enroll", enrollCase("enroll-rotation", { stored: storedMacbook(), request: rotation, expect: { outcome: "rotated", status: "200" } }));
  const sameKeysBody = enrollBody({ enrollmentEpoch: 4, previousApprovalKid: kid("macbook.approval"), matrix: { userId: ID.owner, deviceId: "MACBOOKNEW2", fingerprint: ID.phoneFingerprint } });
  add("enroll-rebind-after-sign-in.case.json", "case.enroll", enrollCase("enroll-rebind-after-sign-in", { stored: storedMacbook(), request: enrollRequest(sameKeysBody, { previous: "macbook.approval" }), expect: { outcome: "rotated", status: "200" } }));
  add("enroll-rotation-without-previous.case.json", "case.enroll", enrollCase("enroll-rotation-without-previous", { stored: storedMacbook(), request: enrollRequest(rotationBody, { approval: "macbook.approval.rotated" }), expect: { outcome: "refused", status: "403", reason: "rotation_unauthorized" } }));
  add("enroll-rotation-wrong-previous-key.case.json", "case.enroll", enrollCase("enroll-rotation-wrong-previous-key", { stored: storedMacbook(), request: enrollRequest(rotationBody, { approval: "macbook.approval.rotated", previous: "foreign.p256" }), expect: { outcome: "refused", status: "403", reason: "rotation_unauthorized" } }));
  add("enroll-rotation-skips-epoch.case.json", "case.enroll", enrollCase("enroll-rotation-skips-epoch", { stored: storedMacbook(), request: enrollRequest({ ...rotationBody, enrollmentEpoch: 5 }, { approval: "macbook.approval.rotated", previous: "macbook.approval" }), expect: { outcome: "refused", status: "403", reason: "rotation_unauthorized" } }));
  add("enroll-epoch-two-without-row.case.json", "case.enroll", enrollCase("enroll-epoch-two-without-row", { request: enrollRequest(enrollBody({ enrollmentEpoch: 2 })), expect: { outcome: "refused", status: "403", reason: "rotation_unauthorized" } }));
  add("enroll-bad-identity-signature.case.json", "case.enroll", enrollCase("enroll-bad-identity-signature", { request: { ...first, sigs: { ...first.sigs, identity: damage(first.sigs.identity) } }, expect: { outcome: "refused", status: "400", reason: "bad_signature" } }));
  add("enroll-wrong-owner.case.json", "case.enroll", enrollCase("enroll-wrong-owner", { request: enrollRequest(enrollBody({ matrix: { userId: ID.otherOwner, deviceId: ID.macbookMatrixDevice, fingerprint: ID.macbookFingerprint } })), expect: { outcome: "refused", status: "403", reason: "wrong_owner" } }));
  add("enroll-unknown-controller-key.case.json", "case.enroll", enrollCase("enroll-unknown-controller-key", { request: enrollRequest(enrollBody({ controllerKeys: [kid("foreign.ed25519")] })), expect: { outcome: "refused", status: "400", reason: "unknown_controller_key" } }));
  add("enroll-revoked-service.case.json", "case.enroll", enrollCase("enroll-revoked-service", { stored: storedMacbook({ state: "revoked" }), request: rotation, expect: { outcome: "refused", status: "403", reason: "revoked" } }));
  add("enroll-matrix-device-taken.case.json", "case.enroll", enrollCase("enroll-matrix-device-taken", { otherActive: [otherMacbookDevice], request: first, expect: { outcome: "refused", status: "409", reason: "enrollment_conflict" } }));
  add("enroll-key-reused.case.json", "case.enroll", enrollCase("enroll-key-reused", { otherActive: [{ ...otherMacbookDevice, matrixDeviceId: ID.miniMatrixDevice, identityKeyId: kid("macbook.identity") }], request: first, expect: { outcome: "refused", status: "409", reason: "key_conflict" } }));
  add("enroll-rotated-without-previous.case.json", "case.enroll", enrollCase("rotation accepted without the previous approval key", { stored: storedMacbook(), request: enrollRequest(rotationBody, { approval: "macbook.approval.rotated" }), expect: { outcome: "rotated", status: "200" } }), "reject", "invariant");
  add("enroll-first-at-epoch-two.case.json", "case.enroll", enrollCase("a first enrollment accepted at epoch 2", { request: enrollRequest(enrollBody({ enrollmentEpoch: 2 })), expect: { outcome: "enrolled", status: "201" } }), "reject", "invariant");

  // Vectors.
  add("canonical.vectors.json", "vectors.canonical", canonicalVectors());
  const hashVector = (name, type, body) => ({ name, kind: "message", type, body, signedBytesUtf8: deviceSignedBytes(type, body).toString("utf8"), hash: messageHash(type, body) });
  add("hashes.vectors.json", "vectors.hashes", { vectors: [
    hashVector("helloHash", "Hello", hello),
    hashVector("commandHash", "Execute", execute),
    hashVector("approvalHash", "Approve", { deviceServiceId: ID.macbook, accountEpoch: 7, commandHash, capability: "ssh_agent", target: "ssh -T git@github.com", createdAt: T0 + 3000, expiresAt: T0 + 63000, nonce: nonce16("approve frame") }),
    { name: "identity key id", kind: "kid", publicKey: spkiB64u("macbook.identity"), kid: kid("macbook.identity") },
    { name: "controller key id", kind: "kid", publicKey: spkiB64u("controller.active"), kid: ctrlKid },
    { name: "lease token hash", kind: "lease_token", leaseToken: ID.leaseToken, leaseTokenHash: leaseTokenHash(ID.leaseToken) },
    { name: "argsHash", kind: "args", args: execute.args, argsHash: execute.argsHash },
  ] });
  const sigVector = (name, signer, publicKeyName, frameValue, valid) => ({ name, signer, publicKey: spkiB64u(publicKeyName), frame: frameValue, valid });
  const executeFrame = envelope("Execute", execute, "controller.active");
  add("signatures.vectors.json", "vectors.signatures", { vectors: [
    sigVector("controller Ed25519 over Execute", "controller", "controller.active", executeFrame, true),
    sigVector("controller signature, damaged", "controller", "controller.active", { ...executeFrame, sig: damage(executeFrame.sig) }, false),
    sigVector("controller signature, other key", "controller", "controller.retired", executeFrame, false),
    sigVector("device ES256 over Hello", "identity", "macbook.identity", helloFrame, true),
    sigVector("device ES256, altered body", "identity", "macbook.identity", { ...helloFrame, body: { ...hello, accountEpoch: 8 } }, false),
    sigVector("device ES256 under the approval key is not the identity", "identity", "macbook.approval", helloFrame, false),
  ] });
  add("public-keys.json", "vectors.public_keys", publicKeys());
  checkCaseVerdicts(fx, { "case.approval": approvalVerdict, "case.renew": renewVerdict, "case.revoke": revokeVerdict });

  return {
    dir: "spec/device-service/v1",
    contract: {
      contract_id: "atum.device-service", version: 1, status: "frozen", row: "S1 C0 (one agent everywhere)",
      providers: ["DA (WS-1): registry, controller keys, routes", "CX hub (WS-3a): controller side of the protocol"],
      consumers: ["Desktop device service (WS-3b, WS-4)", "CX controller (WS-2, WS-3a)"],
      routes: {
        owner: { native_base: "/api/matrix/v1", operations: {
          "POST /device-services": ["enroll.request", "device_service.response"],
          "GET /device-services": [null, "device_services.list.response"],
          "DELETE /device-services/{deviceServiceId}": [null, "device_service.response"],
        } },
        public: { "GET /api/matrix/v1/cloud/controller-keys": [null, "controller_keys.response"] },
        controller: { base: "/api/matrix/v1/cloud/controller", operations: { "POST /devices": ["devices.list.request", "devices.list.response"] } },
        device_hub: { url: "wss://devices.atumplatform.com/v1", dev_fallback: "ws://127.0.0.1:<port>/v1 (dev builds only, SSM port forwarding)",
          frames: "JSON text frames carrying one envelope each; binary frames only for artifact chunks (README §3.4)" },
      },
      signing: { domain: "atum.device-service.v1\\u0000", signed_bytes: "utf8(DOMAIN + type + \"\\u0000\") || utf8(canonicalJson(body))",
        canonical_json: "packages/protocol/src/host-fs.ts canonicalJson", device: "ES256 (P-256, SHA-256), IEEE P1363 r||s, 64 bytes, unpadded base64url",
        controller: "Ed25519 (pure), 64 bytes, unpadded base64url", key_id: "unpadded base64url(sha256(SPKI DER))",
        signers: SIGNERS },
      parameters: P,
      migrations: { reserved: { "0180": "WS-1: atum_private.device_services, atum_private.cloud_controller_signing_keys (reserved as 0176 in C0; renumbered because 0174-0177 were taken by other lanes)" } },
      types: T,
      directions: {
        device_to_controller: { description: "Frames a Mac's device service sends the controller hub.", forbidden_fields: ["leaseToken", "credential", "recoveryKey", "privateKey", "sudoPassword"] },
        controller_to_device: { description: "Frames the controller sends a Mac. Model and egress bearer tokens are never device authority.", forbidden_fields: ["leaseToken", "credential", "recoveryKey", "modelGrant", "grantToken"] },
        device_local: { description: "Records the device keeps in its own vault; never on the wire.", forbidden_fields: ["leaseToken", "credential", "sudoPassword"] },
        owner_to_platform: { description: "The owner's native client to DA. The owner is the introspected principal.", forbidden_fields: ["owner", "ownerPrincipal", "principal", "payer", "state", "revokeSeq", "createdAt", "accessToken", "credential", "token", "leaseToken", "privateKey"] },
        platform_to_owner: { description: "DA to the owner's client.", forbidden_fields: ["accessToken", "credential", "token", "leaseToken", "privateKey"] },
        controller_to_platform: { description: "The controller to DA with its credential; DA derives owner and agent from the executor.", forbidden_fields: ["owner", "ownerPrincipal", "principal", "agentPrincipal", "payer", "accessToken", "credential", "token", "privateKey"] },
        platform_to_controller: { description: "DA to the controller.", forbidden_fields: ["credential", "recoveryKey", "privateKey"] },
        public: { description: "Unauthenticated public reads.", forbidden_fields: ["credential", "token", "privateKey", "d"] },
        platform_to_client: { description: "DA's error envelope.", forbidden_fields: ["accessToken", "credential", "token", "leaseToken"] },
        conformance: { description: "Typed test vectors and admission cases; not wire payloads.", forbidden_fields: [] },
      },
      messages: MESSAGES,
      invariants: INVARIANTS,
      state_machines: MACHINES,
    },
    fixtures: fx,
  };
}
