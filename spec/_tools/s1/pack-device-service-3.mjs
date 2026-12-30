// atum.device-service/3 — cloud/Linux computers and durable jobs.
// Version 2 is historically reserved by c457c751 for the retired N-way Mac migration design,
// so the cloud-computer major intentionally advances to 3.
import { readFileSync } from "node:fs";
import {
  CLOUD_COMMON_TYPES, DIRECTIONS, T, arr, binding, bool, constant, enumOf, epochs, fixture, int,
  machineFixture, meta, nullable, obj, oneOf, readme, ref, str,
} from "./cloud-computer-common.mjs";

const DIR = "spec/device-service/v3";
const PRESENCE = ["asleep_wakeable", "waking", "awake", "busy", "owner_controlling", "draining", "unavailable"];
const JOB_STATES = ["running", "waiting_authority", "interrupted", "recovering", "completed", "stopped", "uncertain"];
const OPERATIONS = ["terminal", "files", "browser", "computer_use", "durable_jobs", "owner_watch", "owner_control"];
const MAX_SIGNED_LIFETIME_MS = 7_200_000;
const CANONICAL_VECTORS = JSON.parse(readFileSync(new URL("../../device-service/v1.1/fixtures/canonical.vectors.json", import.meta.url), "utf8"));

const signedMeta = (signer) => obj({
  requestId: ref("uuid"), commandId: ref("uuid"), signer, signerKeyId: ref("key_id"), sequence: ref("sequence"),
  issuedAt: ref("timestamp_ms"), expiresAt: ref("timestamp_ms"), nonce: ref("b64u_sha256"), signature: ref("sig64"),
});

const TYPES = {
  ...CLOUD_COMMON_TYPES,
  platform_meta: signedMeta(constant("platform_controller")),
  workload_meta: signedMeta(constant("cloud_workload")),
  owner_or_platform_meta: signedMeta(enumOf(["owner_client", "platform_controller"])),
  presence_state: enumOf(PRESENCE),
  job_state: enumOf(JOB_STATES),
  operation: enumOf(OPERATIONS),
  session_mode: enumOf(["watch", "control"]),
  enrollment_request: obj({
    meta: ref("workload_meta"), computerId: ref("uuid"), agentPrincipal: ref("uuid"), platform: constant("linux"),
    hosting: constant("cloud"),
    workloadIdentity: obj({ issuer: str(8, 512), subject: str(8, 512), audience: constant("atum.device-service.enroll") }),
    workloadKey: obj({ keyId: ref("key_id"), algorithm: enumOf(["Ed25519", "ECDSA_P256"]), custody: constant("platform_workload_identity") }),
  }),
  rotation_request: obj({
    meta: ref("workload_meta"), binding: ref("owner_binding"), previous_epoch: ref("epoch"), next_epoch: ref("epoch"), previous_kid: ref("key_id"),
    workloadIdentity: obj({ issuer: str(8, 512), subject: str(8, 512), audience: constant("atum.device-service.rotate") }),
    nextKey: obj({ keyId: ref("key_id"), algorithm: enumOf(["Ed25519", "ECDSA_P256"]), custody: constant("platform_workload_identity") }),
  }),
  capability_offer: obj({
    meta: ref("workload_meta"), binding: ref("owner_binding"), epochs: ref("runtime_epochs"),
    protocol: obj({ minimum: int(3, 3), maximum: int(3, 3) }), executorVersion: ref("semver"),
    operations: arr(ref("operation"), { min: 1, max: 7, unique: true }),
    browser: obj({ engine: constant("chromium"), retainedSession: bool, routesThroughTargetResolver: constant(true) }),
  }),
  capability_accept: obj({
    requestId: ref("uuid"), binding: ref("owner_binding"), protocol: constant(3), minimumExecutorVersion: ref("semver"),
    operations: arr(ref("operation"), { min: 1, max: 7, unique: true }),
    browserRouting: enumOf(["cloud_default", "explicit_device"]), capabilityRevision: ref("epoch"),
  }),
  presence_update: obj({
    meta: ref("workload_meta"), binding: ref("owner_binding"), epochs: ref("runtime_epochs"), state: ref("presence_state"),
    wakeable: bool, presenceRevision: ref("epoch"),
  }, { activeJobId: ref("uuid"), ownerSessionId: ref("uuid") }),
  job_start: obj({
    meta: ref("platform_meta"), binding: ref("owner_binding"), epochs: ref("runtime_epochs"), jobId: ref("uuid"),
    restartPolicy: enumOf(["never", "recover_if_checkpointable"]), checkpointable: bool, authorityGrantId: ref("uuid"),
    authorityExpiresAt: ref("timestamp_ms"), capabilityRevision: ref("epoch"),
  }),
  job_status_request: obj({ meta: ref("platform_meta"), binding: ref("owner_binding"), jobId: ref("uuid") }),
  job_status: oneOf(
    obj({ requestId: ref("uuid"), binding: ref("owner_binding"), epochs: ref("runtime_epochs"), jobId: ref("uuid"),
      state: constant("running"), statusRevision: ref("epoch"), lastCommandId: nullable(ref("uuid")), authorityPresent: constant(true), updatedAt: ref("timestamp_ms") }),
    obj({ requestId: ref("uuid"), binding: ref("owner_binding"), epochs: ref("runtime_epochs"), jobId: ref("uuid"),
      state: enumOf(["waiting_authority", "interrupted", "recovering", "completed", "stopped", "uncertain"]), statusRevision: ref("epoch"),
      lastCommandId: nullable(ref("uuid")), authorityPresent: bool, updatedAt: ref("timestamp_ms") }),
  ),
  job_stop: obj({
    meta: ref("platform_meta"), binding: ref("owner_binding"), epochs: ref("runtime_epochs"), jobId: ref("uuid"),
    reason: enumOf(["owner_requested", "lease_expired", "policy", "computer_retired"]),
  }),
  job_receipt: oneOf(
    obj({ requestId: ref("uuid"), commandId: ref("uuid"), binding: ref("owner_binding"), epochs: ref("runtime_epochs"), jobId: ref("uuid"),
      outcome: constant("completed"), state: constant("completed"), receiptRevision: ref("epoch"), resultSha256: ref("sha256_hex") }),
    obj({ requestId: ref("uuid"), commandId: ref("uuid"), binding: ref("owner_binding"), epochs: ref("runtime_epochs"), jobId: ref("uuid"),
      outcome: constant("stopped"), state: constant("stopped"), receiptRevision: ref("epoch"), resultSha256: ref("optional_sha256") }),
    obj({ requestId: ref("uuid"), commandId: ref("uuid"), binding: ref("owner_binding"), epochs: ref("runtime_epochs"), jobId: ref("uuid"),
      outcome: constant("uncertain"), state: constant("uncertain"), receiptRevision: ref("epoch"), resultSha256: constant(null) }),
    obj({ requestId: ref("uuid"), commandId: ref("uuid"), binding: ref("owner_binding"), epochs: ref("runtime_epochs"), jobId: ref("uuid"),
      outcome: constant("refused"), state: enumOf(["waiting_authority", "interrupted", "recovering", "stopped"]), receiptRevision: ref("epoch"), resultSha256: constant(null) }),
  ),
  owner_session_open: obj({
    meta: ref("owner_or_platform_meta"), binding: ref("owner_binding"), epochs: ref("runtime_epochs"), mode: ref("session_mode"),
    expectedControlRevision: ref("epoch"),
  }),
  owner_session_status: oneOf(
    obj({ requestId: ref("uuid"), commandId: ref("uuid"), binding: ref("owner_binding"), epochs: ref("runtime_epochs"), sessionId: ref("uuid"),
      mode: constant("watch"), state: enumOf(["opened", "closed", "refused"]), previousControlRevision: ref("epoch"), controlRevision: ref("epoch"),
      inputAuthority: constant("none"), attachmentTransferred: constant(false) }),
    obj({ requestId: ref("uuid"), commandId: ref("uuid"), binding: ref("owner_binding"), epochs: ref("runtime_epochs"), sessionId: ref("uuid"),
      mode: constant("control"), state: constant("opened"), previousControlRevision: ref("epoch"), controlRevision: ref("epoch"),
      inputAuthority: constant("exclusive"), attachmentTransferred: constant(false) }),
    obj({ requestId: ref("uuid"), commandId: ref("uuid"), binding: ref("owner_binding"), epochs: ref("runtime_epochs"), sessionId: ref("uuid"),
      mode: constant("control"), state: enumOf(["closed", "refused"]), previousControlRevision: ref("epoch"), controlRevision: ref("epoch"),
      inputAuthority: constant("none"), attachmentTransferred: constant(false) }),
  ),
  owner_control_command: obj({
    meta: ref("owner_or_platform_meta"), binding: ref("owner_binding"), epochs: ref("runtime_epochs"), sessionId: ref("uuid"),
    controlRevision: ref("epoch"), inputSequence: ref("sequence"), input: obj({ kind: enumOf(["key", "pointer", "text"]), payload: str(1, 4096) }),
  }),
  attachment_claim: obj({
    meta: ref("platform_meta"), binding: ref("owner_binding"), expectedAttachmentEpoch: ref("epoch"),
    expectedRuntimeEpoch: ref("epoch"), hostId: str(1, 255), leaseId: ref("uuid"),
  }),
  attachment_revoke: obj({ meta: ref("platform_meta"), binding: ref("owner_binding"), attachmentEpoch: ref("epoch"), runtimeEpoch: ref("epoch"),
    reason: enumOf(["lease_expired", "placement_changed", "owner_delete", "account_delete", "host_loss"]) }),
  attachment_status: oneOf(
    obj({ requestId: ref("uuid"), commandId: ref("uuid"), binding: ref("owner_binding"), outcome: constant("acquired"),
      attachmentEpoch: ref("epoch"), runtimeEpoch: ref("epoch"), hostLockId: ref("uuid") }),
    obj({ requestId: ref("uuid"), commandId: ref("uuid"), binding: ref("owner_binding"), outcome: enumOf(["stale", "busy", "fenced"]),
      attachmentEpoch: ref("epoch"), runtimeEpoch: ref("epoch"), hostLockId: nullable(ref("uuid")) }),
  ),
  request_admission_case: obj({
    request: obj({ meta: ref("signed_meta"), binding: ref("owner_binding") }),
    trusted: obj({ ownerUserId: ref("user_id"), agentPrincipal: ref("uuid"), computerId: ref("uuid"), lastSequence: int(0, 9_007_199_254_740_991), receivedAt: ref("timestamp_ms") }),
    facts: obj({ signatureValid: bool, keyPinned: bool, nonceSeen: bool, commandIdSeen: bool,
      trueValue: constant(true), falseValue: constant(false) }),
    expect: obj({ outcome: enumOf(["accepted", "refused"]), reason: enumOf(["ok", "bad_signature", "replayed", "wrong_owner", "wrong_agent", "wrong_computer", "stale_sequence", "expired"]) }),
  }),
  control_admission_case: obj({
    sessionMode: ref("session_mode"), sessionState: enumOf(["opened", "closed"]), requestedControlRevision: ref("epoch"),
    currentControlRevision: ref("epoch"), inputAuthority: enumOf(["none", "exclusive"]), authorityPresent: bool,
    acceptedMode: constant("control"), acceptedState: constant("opened"), acceptedInputAuthority: constant("exclusive"), acceptedAuthority: constant(true),
    expect: obj({ outcome: enumOf(["accepted", "refused"]), reason: enumOf(["ok", "watch_read_only", "stale_control_revision", "not_exclusive", "session_closed", "no_authority"]) }),
  }),
  canonical_vectors: obj({ vectors: arr(oneOf(
    obj({ name: str(1, 80), inputJson: str(1, 4096), result: constant("ok"), canonical: str(0, 4096), sha256: ref("sha256_hex") }),
    obj({ name: str(1, 80), inputJson: str(1, 4096), result: constant("error"), error: enumOf(["unsafe_number", "not_scalar_value", "nfc_key_collision"]) }),
  ), { min: 1, max: 64 }) }),
  signature_vectors: obj({ vectors: arr(obj({ name: str(1, 80), algorithm: enumOf(["Ed25519", "ECDSA_P256"]),
    publicKey: oneOf(str(59, 59, "[A-Za-z0-9_-]{59}"), str(122, 122, "[A-Za-z0-9_-]{122}")),
    message: str(1, 128), signedBytesUtf8: str(1, 16_384), signature: ref("sig64"), valid: bool }), { min: 1, max: 16 }) }),
};

const MESSAGES = {
  "enrollment.request": { direction: "cloud_workload_enrollment", schema: ref("enrollment_request") },
  "rotation.request": { direction: "cloud_workload_to_registry", schema: ref("rotation_request") },
  "capabilities.offer": { direction: "computer_to_controller", schema: ref("capability_offer") },
  "capabilities.accept": { direction: "controller_to_computer", schema: ref("capability_accept") },
  "presence.update": { direction: "computer_to_controller", schema: ref("presence_update") },
  "job.start": { direction: "controller_to_computer", schema: ref("job_start") },
  "job.status.request": { direction: "controller_to_computer", schema: ref("job_status_request") },
  "job.status": { direction: "computer_to_controller", schema: ref("job_status") },
  "job.stop": { direction: "controller_to_computer", schema: ref("job_stop") },
  "job.receipt": { direction: "computer_to_controller", schema: ref("job_receipt") },
  "owner.session.open": { direction: "owner_to_controller", schema: ref("owner_session_open") },
  "owner.session.status": { direction: "controller_to_computer", schema: ref("owner_session_status") },
  "owner.control.command": { direction: "owner_to_controller", schema: ref("owner_control_command") },
  "attachment.claim": { direction: "controller_to_computer", schema: ref("attachment_claim") },
  "attachment.revoke": { direction: "controller_to_computer", schema: ref("attachment_revoke") },
  "attachment.status": { direction: "computer_to_controller", schema: ref("attachment_status") },
  "case.request_admission": { direction: "conformance", schema: ref("request_admission_case") },
  "case.control_admission": { direction: "conformance", schema: ref("control_admission_case") },
  "vectors.canonical": { direction: "conformance", schema: ref("canonical_vectors") },
  "vectors.signatures": { direction: "conformance", schema: ref("signature_vectors") },
};

const inv = (id, message, op, left, right, extra = {}) => ({ id, message, op, left, right: Array.isArray(right) ? right : right, required: true, ...extra });
const expiry = (message, max = MAX_SIGNED_LIFETIME_MS) => inv(`${message}.expires_within_limit`, message, "le", "meta.expiresAt", ["meta.issuedAt"], { offset: max });
const INVARIANTS = [
  expiry("enrollment.request", 30_000), expiry("rotation.request", 30_000), expiry("capabilities.offer"), expiry("presence.update"),
  expiry("job.start"), expiry("job.status.request"), expiry("job.stop"), expiry("owner.session.open"), expiry("owner.control.command"),
  expiry("attachment.claim"), expiry("attachment.revoke"),
  inv("rotation.previous_key_signed", "rotation.request", "same", "meta.signerKeyId", "previous_kid"),
  inv("rotation.next_epoch", "rotation.request", "eq", "next_epoch", ["previous_epoch"], { offset: 1 }),
  inv("rotation.new_key_differs", "rotation.request", "not_same", "nextKey.keyId", "previous_kid"),
  inv("job.start.authority_covers_request", "job.start", "le", "meta.expiresAt", ["authorityExpiresAt"]),
  inv("job.start.authority_within_turn_ceiling", "job.start", "le", "authorityExpiresAt", ["meta.issuedAt"], { offset: MAX_SIGNED_LIFETIME_MS }),
  inv("owner.takeover.control_revision_advances", "owner.session.status", "eq", "controlRevision", ["previousControlRevision"], { offset: 1, when: { path: "inputAuthority", equals: "exclusive" } }),
  inv("control.accepted_revision", "case.control_admission", "same", "requestedControlRevision", "currentControlRevision", { when: { path: "expect.outcome", equals: "accepted" } }),
  inv("control.accepted_mode", "case.control_admission", "same", "sessionMode", "acceptedMode", { when: { path: "expect.outcome", equals: "accepted" } }),
  inv("control.accepted_state", "case.control_admission", "same", "sessionState", "acceptedState", { when: { path: "expect.outcome", equals: "accepted" } }),
  inv("control.accepted_input", "case.control_admission", "same", "inputAuthority", "acceptedInputAuthority", { when: { path: "expect.outcome", equals: "accepted" } }),
  inv("control.accepted_authority", "case.control_admission", "same", "authorityPresent", "acceptedAuthority", { when: { path: "expect.outcome", equals: "accepted" } }),
  inv("request.accepted_owner", "case.request_admission", "same", "request.binding.ownerUserId", "trusted.ownerUserId", { when: { path: "expect.outcome", equals: "accepted" } }),
  inv("request.accepted_agent", "case.request_admission", "same", "request.binding.agentPrincipal", "trusted.agentPrincipal", { when: { path: "expect.outcome", equals: "accepted" } }),
  inv("request.accepted_computer", "case.request_admission", "same", "request.binding.computerId", "trusted.computerId", { when: { path: "expect.outcome", equals: "accepted" } }),
  inv("request.accepted_signature", "case.request_admission", "same", "facts.signatureValid", "facts.trueValue", { when: { path: "expect.outcome", equals: "accepted" } }),
  inv("request.accepted_pinned_key", "case.request_admission", "same", "facts.keyPinned", "facts.trueValue", { when: { path: "expect.outcome", equals: "accepted" } }),
  inv("request.accepted_nonce_unseen", "case.request_admission", "same", "facts.nonceSeen", "facts.falseValue", { when: { path: "expect.outcome", equals: "accepted" } }),
  inv("request.accepted_command_unseen", "case.request_admission", "same", "facts.commandIdSeen", "facts.falseValue", { when: { path: "expect.outcome", equals: "accepted" } }),
  inv("request.accepted_new_sequence", "case.request_admission", "le", "trusted.lastSequence", ["request.meta.sequence"], { offset: -1, when: { path: "expect.outcome", equals: "accepted" } }),
  inv("request.accepted_not_expired", "case.request_admission", "le", "trusted.receivedAt", ["request.meta.expiresAt"], { offset: 30_000, when: { path: "expect.outcome", equals: "accepted" } }),
  inv("request.accepted_not_future_issued", "case.request_admission", "le", "request.meta.issuedAt", ["trusted.receivedAt"], { offset: 30_000, when: { path: "expect.outcome", equals: "accepted" } }),
];

const MACHINES = {
  job: {
    states: JOB_STATES, initial: ["running", "waiting_authority"], terminal: ["completed", "stopped"],
    transitions: [
      ["running", "waiting_authority", "grant_expired"], ["waiting_authority", "running", "fresh_grant"],
      ["running", "interrupted", "runtime_lost"], ["waiting_authority", "interrupted", "runtime_lost"],
      ["interrupted", "recovering", "restart_allowed"], ["interrupted", "uncertain", "effect_unknown"],
      ["recovering", "waiting_authority", "checkpoint_restored"], ["recovering", "uncertain", "recovery_ambiguous"],
      ["uncertain", "waiting_authority", "reconciled_no_effect"], ["uncertain", "completed", "reconciled_completed"], ["uncertain", "stopped", "reconciled_stopped"],
      ["running", "completed", "completed"], ["running", "stopped", "stopped"], ["waiting_authority", "stopped", "stopped"],
    ],
  },
  presence: {
    states: PRESENCE, initial: ["asleep_wakeable", "unavailable"], terminal: [],
    transitions: [
      ["asleep_wakeable", "waking", "wake_requested"], ["waking", "awake", "runtime_ready"], ["waking", "unavailable", "wake_failed"],
      ["awake", "busy", "job_started"], ["busy", "awake", "job_quiet"], ["awake", "owner_controlling", "owner_takeover"],
      ["busy", "owner_controlling", "owner_takeover"], ["owner_controlling", "awake", "owner_released"],
      ["awake", "draining", "idle_stop"], ["awake", "draining", "lease_expired"], ["busy", "draining", "lease_expired"],
      ["owner_controlling", "draining", "lease_expired"], ["draining", "asleep_wakeable", "runtime_stopped"],
      ["awake", "unavailable", "host_lost"], ["busy", "unavailable", "host_lost"], ["owner_controlling", "unavailable", "host_lost"],
      ["draining", "unavailable", "host_lost"],
      ["unavailable", "asleep_wakeable", "placement_repaired"],
    ],
  },
  owner_session: {
    states: ["closed", "watching", "controlling"], initial: ["closed"], terminal: [],
    transitions: [
      ["closed", "watching", "watch_opened"], ["watching", "closed", "watch_closed"],
      ["closed", "controlling", "control_opened"], ["watching", "controlling", "takeover"],
      ["controlling", "watching", "control_released"], ["controlling", "closed", "session_closed"],
    ],
  },
};

const fx = {
  "fixtures/enrollment.request.json": fixture("enrollment.request", {
    meta: meta({ signer: "cloud_workload" }), computerId: T.computerId, agentPrincipal: T.agentPrincipal, platform: "linux", hosting: "cloud",
    workloadIdentity: { issuer: "https://identity.atum.example", subject: "placement/22222222", audience: "atum.device-service.enroll" },
    workloadKey: { keyId: T.keyId, algorithm: "Ed25519", custody: "platform_workload_identity" },
  }),
  "fixtures/rotation.request.json": fixture("rotation.request", {
    meta: meta({ signer: "cloud_workload" }), binding: binding(), previous_epoch: 2, next_epoch: 3, previous_kid: T.keyId,
    workloadIdentity: { issuer: "https://identity.atum.example", subject: "placement/22222222", audience: "atum.device-service.rotate" },
    nextKey: { keyId: "E".repeat(43), algorithm: "Ed25519", custody: "platform_workload_identity" },
  }),
  "fixtures/capabilities.offer.json": fixture("capabilities.offer", {
    meta: meta({ signer: "cloud_workload" }), binding: binding(), epochs: epochs(), protocol: { minimum: 3, maximum: 3 },
    executorVersion: "2.0.0", operations: OPERATIONS,
    browser: { engine: "chromium", retainedSession: true, routesThroughTargetResolver: true },
  }),
  "fixtures/capabilities.accept.json": fixture("capabilities.accept", {
    requestId: T.requestId, binding: binding(), protocol: 3, minimumExecutorVersion: "2.0.0", operations: OPERATIONS,
    browserRouting: "cloud_default", capabilityRevision: 5,
  }),
  "fixtures/presence.update.json": fixture("presence.update", {
    meta: meta({ signer: "cloud_workload" }), binding: binding(), epochs: epochs(), state: "awake", wakeable: true, presenceRevision: 8,
  }),
  "fixtures/job.start.json": fixture("job.start", {
    meta: meta(), binding: binding(), epochs: epochs(), jobId: T.jobId, restartPolicy: "recover_if_checkpointable", checkpointable: true,
    authorityGrantId: "12121212-1212-4212-8212-121212121212", authorityExpiresAt: T.now + 20_000, capabilityRevision: 5,
  }),
  "fixtures/job.status.request.json": fixture("job.status.request", { meta: meta(), binding: binding(), jobId: T.jobId }),
  "fixtures/job.status.waiting-authority.json": fixture("job.status", {
    requestId: T.requestId, binding: binding(), epochs: epochs(), jobId: T.jobId, state: "waiting_authority", statusRevision: 9,
    lastCommandId: T.commandId, authorityPresent: false, updatedAt: T.now,
  }),
  "fixtures/job.status.running.json": fixture("job.status", {
    requestId: T.requestId, binding: binding(), epochs: epochs(), jobId: T.jobId, state: "running", statusRevision: 8,
    lastCommandId: T.commandId, authorityPresent: true, updatedAt: T.now,
  }),
  "fixtures/job.status.uncertain.json": fixture("job.status", {
    requestId: T.requestId, binding: binding(), epochs: epochs(), jobId: T.jobId, state: "uncertain", statusRevision: 10,
    lastCommandId: T.commandId, authorityPresent: false, updatedAt: T.now,
  }),
  "fixtures/job.stop.json": fixture("job.stop", {
    meta: meta(), binding: binding(), epochs: epochs(), jobId: T.jobId, reason: "owner_requested",
  }),
  "fixtures/job.receipt.uncertain.json": fixture("job.receipt", {
    requestId: T.requestId, commandId: T.commandId, binding: binding(), epochs: epochs(), jobId: T.jobId,
    outcome: "uncertain", state: "uncertain", receiptRevision: 11, resultSha256: null,
  }),
  "fixtures/job.receipt.completed.json": fixture("job.receipt", {
    requestId: T.requestId, commandId: T.commandId, binding: binding(), epochs: epochs(), jobId: T.jobId,
    outcome: "completed", state: "completed", receiptRevision: 10, resultSha256: T.sha256,
  }),
  "fixtures/owner-session.open-watch.json": fixture("owner.session.open", {
    meta: meta({ signer: "owner_client" }), binding: binding(), epochs: epochs(), mode: "watch", expectedControlRevision: 3,
  }),
  "fixtures/owner-session.status-control.json": fixture("owner.session.status", {
    requestId: T.requestId, commandId: T.commandId, binding: binding(), epochs: epochs(), sessionId: T.sessionId,
    mode: "control", state: "opened", previousControlRevision: 3, controlRevision: 4, inputAuthority: "exclusive", attachmentTransferred: false,
  }),
  "fixtures/owner-session.status-closed.json": fixture("owner.session.status", {
    requestId: T.requestId, commandId: T.commandId, binding: binding(), epochs: epochs(), sessionId: T.sessionId,
    mode: "control", state: "closed", previousControlRevision: 4, controlRevision: 4, inputAuthority: "none", attachmentTransferred: false,
  }),
  "fixtures/owner-session.status-refused.json": fixture("owner.session.status", {
    requestId: T.requestId, commandId: T.commandId, binding: binding(), epochs: epochs(), sessionId: T.sessionId,
    mode: "control", state: "refused", previousControlRevision: 4, controlRevision: 4, inputAuthority: "none", attachmentTransferred: false,
  }),
  "fixtures/owner-control.command.json": fixture("owner.control.command", {
    meta: meta({ signer: "owner_client" }), binding: binding(), epochs: epochs(), sessionId: T.sessionId,
    controlRevision: 4, inputSequence: 1, input: { kind: "text", payload: "hello" },
  }),
  "fixtures/attachment.claim.json": fixture("attachment.claim", {
    meta: meta(), binding: binding(), expectedAttachmentEpoch: 7, expectedRuntimeEpoch: 4, hostId: "host-a", leaseId: T.leaseId,
  }),
  "fixtures/attachment.revoke.json": fixture("attachment.revoke", {
    meta: meta(), binding: binding(), attachmentEpoch: 7, runtimeEpoch: 4, reason: "lease_expired",
  }),
  "fixtures/attachment.status-acquired.json": fixture("attachment.status", {
    requestId: T.requestId, commandId: T.commandId, binding: binding(), outcome: "acquired", attachmentEpoch: 7, runtimeEpoch: 4,
    hostLockId: "abababab-abab-4bab-8bab-abababababab",
  }),
  "fixtures/attachment.status-stale.json": fixture("attachment.status", {
    requestId: T.requestId, commandId: T.commandId, binding: binding(), outcome: "stale", attachmentEpoch: 8, runtimeEpoch: 4, hostLockId: null,
  }),
  "fixtures/request-admission.accepted.json": fixture("case.request_admission", {
    request: { meta: meta(), binding: binding() }, trusted: { ...binding(), lastSequence: 11, receivedAt: T.now },
    facts: { signatureValid: true, keyPinned: true, nonceSeen: false, commandIdSeen: false, trueValue: true, falseValue: false },
    expect: { outcome: "accepted", reason: "ok" },
  }),
  "fixtures/request-admission.replay.json": fixture("case.request_admission", {
    request: { meta: meta(), binding: binding() }, trusted: { ...binding(), lastSequence: 12, receivedAt: T.now },
    facts: { signatureValid: true, keyPinned: true, nonceSeen: true, commandIdSeen: true, trueValue: true, falseValue: false },
    expect: { outcome: "refused", reason: "replayed" },
  }),
  "fixtures/control-admission.accepted.json": fixture("case.control_admission", {
    sessionMode: "control", sessionState: "opened", requestedControlRevision: 4, currentControlRevision: 4,
    inputAuthority: "exclusive", authorityPresent: true, acceptedMode: "control", acceptedState: "opened", acceptedInputAuthority: "exclusive", acceptedAuthority: true,
    expect: { outcome: "accepted", reason: "ok" },
  }),
  "fixtures/control-admission.watch-refused.json": fixture("case.control_admission", {
    sessionMode: "watch", sessionState: "opened", requestedControlRevision: 4, currentControlRevision: 4,
    inputAuthority: "none", authorityPresent: true, acceptedMode: "control", acceptedState: "opened", acceptedInputAuthority: "exclusive", acceptedAuthority: true,
    expect: { outcome: "refused", reason: "watch_read_only" },
  }),
  "fixtures/canonical.vectors.json": fixture("vectors.canonical", CANONICAL_VECTORS),
  "fixtures/signatures.vectors.json": fixture("vectors.signatures", { vectors: [{
    name: "job.start Ed25519", algorithm: "Ed25519", publicKey: "MCowBQYDK2VwAyEAGdzbW5NSmW5vD-4W7nPy6RRUsTuKjEZl3F60Nb4ywTA",
    message: "job.start",
    signedBytesUtf8: `atum.device-service.v3\0job.start\0{"authorityExpiresAt":1800000020000,"authorityGrantId":"12121212-1212-4212-8212-121212121212","binding":{"agentPrincipal":"11111111-1111-4111-8111-111111111111","computerId":"22222222-2222-4222-8222-222222222222","ownerUserId":"@owner:atum.example"},"capabilityRevision":5,"checkpointable":true,"epochs":{"attachmentEpoch":7,"enrollmentEpoch":2,"runtimeEpoch":4},"jobId":"66666666-6666-4666-8666-666666666666","meta":{"commandId":"55555555-5555-4555-8555-555555555555","expiresAt":1800000015000,"issuedAt":1800000000000,"nonce":"CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC","requestId":"44444444-4444-4444-8444-444444444444","sequence":12,"signer":"platform_controller","signerKeyId":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"},"restartPolicy":"recover_if_checkpointable"}`,
    signature: "GB13_26_r0e663bhkiB__4Cd7v5xMpP7_r3MCaLIM__9nbAlwY37zbvT6RHbTyMDKj-6YkMuxpSzO41JYxzNAg", valid: true,
  }, {
    name: "job.start damaged Ed25519", algorithm: "Ed25519", publicKey: "MCowBQYDK2VwAyEAGdzbW5NSmW5vD-4W7nPy6RRUsTuKjEZl3F60Nb4ywTA",
    message: "job.start",
    signedBytesUtf8: `atum.device-service.v3\0job.start\0{"authorityExpiresAt":1800000020000,"authorityGrantId":"12121212-1212-4212-8212-121212121212","binding":{"agentPrincipal":"11111111-1111-4111-8111-111111111111","computerId":"22222222-2222-4222-8222-222222222222","ownerUserId":"@owner:atum.example"},"capabilityRevision":5,"checkpointable":true,"epochs":{"attachmentEpoch":7,"enrollmentEpoch":2,"runtimeEpoch":4},"jobId":"66666666-6666-4666-8666-666666666666","meta":{"commandId":"55555555-5555-4555-8555-555555555555","expiresAt":1800000015000,"issuedAt":1800000000000,"nonce":"CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC","requestId":"44444444-4444-4444-8444-444444444444","sequence":12,"signer":"platform_controller","signerKeyId":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"},"restartPolicy":"recover_if_checkpointable"}`,
    signature: "GB13_26_r0e663bhkiB__4Cd7v5xMpP7_r3MCaLIM__9nbAlwY37zbvT6RHbTyMDKj-6YkMuxpSzO41JYxzNAw", valid: false,
  }, {
    name: "job.start ECDSA P-256", algorithm: "ECDSA_P256",
    publicKey: "MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAE25sEI4UBfyjtXP0moseOgYgXWpSrsO5WLcC_L0OYSNmAh1P50IZVhCBE90e3sVf6ELHV8FJJZgmKhIvOAj11uw",
    message: "job.start",
    signedBytesUtf8: `atum.device-service.v3\0job.start\0{"authorityExpiresAt":1800000020000,"authorityGrantId":"12121212-1212-4212-8212-121212121212","binding":{"agentPrincipal":"11111111-1111-4111-8111-111111111111","computerId":"22222222-2222-4222-8222-222222222222","ownerUserId":"@owner:atum.example"},"capabilityRevision":5,"checkpointable":true,"epochs":{"attachmentEpoch":7,"enrollmentEpoch":2,"runtimeEpoch":4},"jobId":"66666666-6666-4666-8666-666666666666","meta":{"commandId":"55555555-5555-4555-8555-555555555555","expiresAt":1800000015000,"issuedAt":1800000000000,"nonce":"CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC","requestId":"44444444-4444-4444-8444-444444444444","sequence":12,"signer":"platform_controller","signerKeyId":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"},"restartPolicy":"recover_if_checkpointable"}`,
    signature: "FWVv_9nqQTIMeqtOOLpFgsRC9pPi_LCnSk1VOB_zpwfMQsYO7xl0laLP9FDl210KXhBm1z5VDUNmYUB5dP5VBQ", valid: true,
  }] }),
  "fixtures/reject-enrollment-darwin.json": fixture("enrollment.request", {
    meta: meta({ signer: "cloud_workload" }), computerId: T.computerId, agentPrincipal: T.agentPrincipal, platform: "darwin", hosting: "cloud",
    workloadIdentity: { issuer: "https://identity.atum.example", subject: "placement/22222222", audience: "atum.device-service.enroll" },
    workloadKey: { keyId: T.keyId, algorithm: "Ed25519", custody: "platform_workload_identity" },
  }, "reject", "const"),
  "fixtures/reject-job-persisted-token.json": fixture("job.start", {
    meta: meta(), binding: binding(), epochs: epochs(), jobId: T.jobId, restartPolicy: "never", checkpointable: false,
    authorityGrantId: "12121212-1212-4212-8212-121212121212", authorityExpiresAt: T.now + 20_000, capabilityRevision: 5,
    accessToken: "must-not-cross",
  }, "reject", "forbidden_field"),
  "fixtures/reject-job-unknown-state.json": fixture("job.status", {
    requestId: T.requestId, binding: binding(), epochs: epochs(), jobId: T.jobId, state: "succeeded", statusRevision: 10,
    lastCommandId: T.commandId, authorityPresent: false, updatedAt: T.now,
  }, "reject", "variant"),
  "fixtures/reject-control-stale-revision.json": fixture("case.control_admission", {
    sessionMode: "control", sessionState: "opened", requestedControlRevision: 3, currentControlRevision: 4,
    inputAuthority: "exclusive", authorityPresent: true, acceptedMode: "control", acceptedState: "opened", acceptedInputAuthority: "exclusive", acceptedAuthority: true,
    expect: { outcome: "accepted", reason: "ok" },
  }, "reject", "invariant"),
  "fixtures/reject-capability-duplicate.json": fixture("capabilities.offer", {
    meta: meta({ signer: "cloud_workload" }), binding: binding(), epochs: epochs(), protocol: { minimum: 3, maximum: 3 },
    executorVersion: "2.0.0", operations: ["terminal", "terminal"],
    browser: { engine: "chromium", retainedSession: true, routesThroughTargetResolver: true },
  }, "reject", "unique"),
  "fixtures/reject-enrollment-window.json": fixture("enrollment.request", {
    meta: meta({ signer: "cloud_workload", expiresAt: T.now + 30_001 }), computerId: T.computerId, agentPrincipal: T.agentPrincipal,
    platform: "linux", hosting: "cloud",
    workloadIdentity: { issuer: "https://identity.atum.example", subject: "placement/22222222", audience: "atum.device-service.enroll" },
    workloadKey: { keyId: T.keyId, algorithm: "Ed25519", custody: "platform_workload_identity" },
  }, "reject", "invariant"),
  ...signedExpiryRejects(),
  ...rotationRejects(),
  ...authorityAndOutcomeRejects(),
  ...admissionRejects(),
  ...admissionReasonAccepts(),
  ...controlRejects(),
  "fixtures/job.sequence.json": machineFixture("job", { steps: [
    { from: "running", to: "interrupted", event: "runtime_lost" },
    { from: "interrupted", to: "recovering", event: "restart_allowed" },
    { from: "recovering", to: "waiting_authority", event: "checkpoint_restored" },
    { from: "waiting_authority", to: "running", event: "fresh_grant" },
    { from: "running", to: "completed", event: "completed" },
  ] }),
  "fixtures/job.reconcile.sequence.json": machineFixture("job", { steps: [
    { from: "running", to: "interrupted", event: "runtime_lost" }, { from: "interrupted", to: "uncertain", event: "effect_unknown" },
    { from: "uncertain", to: "waiting_authority", event: "reconciled_no_effect" }, { from: "waiting_authority", to: "running", event: "fresh_grant" },
    { from: "running", to: "completed", event: "completed" },
  ] }),
  "fixtures/reject-job-direct-recovery.sequence.json": machineFixture("job", { steps: [
    { from: "running", to: "interrupted", event: "runtime_lost" }, { from: "interrupted", to: "recovering", event: "restart_allowed" },
    { from: "recovering", to: "running", event: "checkpoint_restored" },
  ] }, "reject", "transition"),
  "fixtures/reject-job-stale-resume.sequence.json": machineFixture("job", { steps: [
    { from: "waiting_authority", to: "running", event: "checkpoint_restored" },
  ] }, "reject", "transition"),
  "fixtures/reject-job-uncertain-resume.sequence.json": machineFixture("job", { steps: [
    { from: "running", to: "interrupted", event: "runtime_lost" }, { from: "interrupted", to: "uncertain", event: "effect_unknown" },
    { from: "uncertain", to: "running", event: "fresh_grant" },
  ] }, "reject", "transition"),
  "fixtures/presence.sequence.json": machineFixture("presence", { steps: [
    { from: "asleep_wakeable", to: "waking", event: "wake_requested" },
    { from: "waking", to: "awake", event: "runtime_ready" },
    { from: "awake", to: "owner_controlling", event: "owner_takeover" },
    { from: "owner_controlling", to: "awake", event: "owner_released" },
    { from: "awake", to: "draining", event: "idle_stop" },
    { from: "draining", to: "asleep_wakeable", event: "runtime_stopped" },
  ] }),
  "fixtures/owner-session.sequence.json": machineFixture("owner_session", { steps: [
    { from: "closed", to: "watching", event: "watch_opened" },
    { from: "watching", to: "controlling", event: "takeover" },
    { from: "controlling", to: "watching", event: "control_released" },
    { from: "watching", to: "closed", event: "watch_closed" },
  ] }),
  "fixtures/reject-presence-host-loss.sequence.json": machineFixture("presence", { steps: [
    { from: "asleep_wakeable", to: "waking", event: "wake_requested" }, { from: "waking", to: "awake", event: "runtime_ready" },
    { from: "awake", to: "awake", event: "host_lost" },
  ] }, "reject", "transition"),
  "fixtures/reject-owner-session-illegal.sequence.json": machineFixture("owner_session", { steps: [
    { from: "closed", to: "watching", event: "watch_opened" }, { from: "watching", to: "closed", event: "control_released" },
  ] }, "reject", "transition"),
};

function tooLongMeta(signer = "platform_controller") { return meta({ signer, expiresAt: T.now + MAX_SIGNED_LIFETIME_MS + 1 }); }
function rotationValue(overrides = {}) { return {
  meta: meta({ signer: "cloud_workload" }), binding: binding(), previous_epoch: 2, next_epoch: 3, previous_kid: T.keyId,
  workloadIdentity: { issuer: "https://identity.atum.example", subject: "placement/22222222", audience: "atum.device-service.rotate" },
  nextKey: { keyId: "E".repeat(43), algorithm: "Ed25519", custody: "platform_workload_identity" }, ...overrides,
}; }
function controlCase(overrides = {}) { return {
  sessionMode: "control", sessionState: "opened", requestedControlRevision: 4, currentControlRevision: 4,
  inputAuthority: "exclusive", authorityPresent: true, acceptedMode: "control", acceptedState: "opened",
  acceptedInputAuthority: "exclusive", acceptedAuthority: true, expect: { outcome: "accepted", reason: "ok" }, ...overrides,
}; }
function admissionCase(overrides = {}) { return {
  request: { meta: meta(), binding: binding(), ...(overrides.request ?? {}) },
  trusted: { ...binding(), lastSequence: 11, receivedAt: T.now, ...(overrides.trusted ?? {}) },
  facts: { signatureValid: true, keyPinned: true, nonceSeen: false, commandIdSeen: false, trueValue: true, falseValue: false, ...(overrides.facts ?? {}) },
  expect: overrides.expect ?? { outcome: "accepted", reason: "ok" },
}; }
function signedExpiryRejects() {
  return {
    "fixtures/reject-rotation-window.json": fixture("rotation.request", rotationValue({ meta: meta({ signer: "cloud_workload", expiresAt: T.now + 30_001 }) }), "reject", "invariant"),
    "fixtures/reject-capabilities-window.json": fixture("capabilities.offer", { meta: tooLongMeta("cloud_workload"), binding: binding(), epochs: epochs(),
      protocol: { minimum: 3, maximum: 3 }, executorVersion: "2.0.0", operations: OPERATIONS, browser: { engine: "chromium", retainedSession: true, routesThroughTargetResolver: true } }, "reject", "invariant"),
    "fixtures/reject-presence-window.json": fixture("presence.update", { meta: tooLongMeta("cloud_workload"), binding: binding(), epochs: epochs(), state: "awake", wakeable: true, presenceRevision: 8 }, "reject", "invariant"),
    "fixtures/reject-job-window.json": fixture("job.start", { meta: tooLongMeta(), binding: binding(), epochs: epochs(), jobId: T.jobId, restartPolicy: "recover_if_checkpointable",
      checkpointable: true, authorityGrantId: "12121212-1212-4212-8212-121212121212", authorityExpiresAt: T.now + MAX_SIGNED_LIFETIME_MS, capabilityRevision: 5 }, "reject", "invariant"),
    "fixtures/reject-job-status-window.json": fixture("job.status.request", { meta: tooLongMeta(), binding: binding(), jobId: T.jobId }, "reject", "invariant"),
    "fixtures/reject-job-stop-window.json": fixture("job.stop", { meta: tooLongMeta(), binding: binding(), epochs: epochs(), jobId: T.jobId, reason: "owner_requested" }, "reject", "invariant"),
    "fixtures/reject-owner-session-window.json": fixture("owner.session.open", { meta: tooLongMeta("owner_client"), binding: binding(), epochs: epochs(), mode: "watch", expectedControlRevision: 3 }, "reject", "invariant"),
    "fixtures/reject-owner-control-window.json": fixture("owner.control.command", { meta: tooLongMeta("owner_client"), binding: binding(), epochs: epochs(), sessionId: T.sessionId,
      controlRevision: 4, inputSequence: 1, input: { kind: "text", payload: "hello" } }, "reject", "invariant"),
    "fixtures/reject-attachment-claim-window.json": fixture("attachment.claim", { meta: tooLongMeta(), binding: binding(), expectedAttachmentEpoch: 7, expectedRuntimeEpoch: 4, hostId: "host-a", leaseId: T.leaseId }, "reject", "invariant"),
    "fixtures/reject-attachment-revoke-window.json": fixture("attachment.revoke", { meta: tooLongMeta(), binding: binding(), attachmentEpoch: 7, runtimeEpoch: 4, reason: "lease_expired" }, "reject", "invariant"),
  };
}
function rotationRejects() {
  return {
    "fixtures/reject-rotation-wrong-previous-key.json": fixture("rotation.request", rotationValue({ meta: meta({ signer: "cloud_workload", signerKeyId: "F".repeat(43) }) }), "reject", "invariant"),
    "fixtures/reject-rotation-skips-epoch.json": fixture("rotation.request", rotationValue({ next_epoch: 4 }), "reject", "invariant"),
    "fixtures/reject-rotation-same-key.json": fixture("rotation.request", rotationValue({ nextKey: { keyId: T.keyId, algorithm: "Ed25519", custody: "platform_workload_identity" } }), "reject", "invariant"),
    "fixtures/reject-owner-control-workload-signer.json": fixture("owner.control.command", { meta: meta({ signer: "cloud_workload" }), binding: binding(), epochs: epochs(), sessionId: T.sessionId,
      controlRevision: 4, inputSequence: 1, input: { kind: "text", payload: "hello" } }, "reject", "enum"),
    "fixtures/reject-job-workload-signer.json": fixture("job.start", { meta: meta({ signer: "cloud_workload" }), binding: binding(), epochs: epochs(), jobId: T.jobId,
      restartPolicy: "never", checkpointable: false, authorityGrantId: "12121212-1212-4212-8212-121212121212", authorityExpiresAt: T.now + 20_000, capabilityRevision: 5 }, "reject", "const"),
  };
}
function authorityAndOutcomeRejects() {
  const start = { meta: meta(), binding: binding(), epochs: epochs(), jobId: T.jobId, restartPolicy: "recover_if_checkpointable", checkpointable: true,
    authorityGrantId: "12121212-1212-4212-8212-121212121212", capabilityRevision: 5 };
  return {
    "fixtures/reject-job-authority-before-request.json": fixture("job.start", { ...start, authorityExpiresAt: T.now + 10_000 }, "reject", "invariant"),
    "fixtures/reject-job-authority-too-long.json": fixture("job.start", { ...start, authorityExpiresAt: T.now + MAX_SIGNED_LIFETIME_MS + 1 }, "reject", "invariant"),
    "fixtures/reject-job-running-without-authority.json": fixture("job.status", { requestId: T.requestId, binding: binding(), epochs: epochs(), jobId: T.jobId,
      state: "running", statusRevision: 8, lastCommandId: T.commandId, authorityPresent: false, updatedAt: T.now }, "reject", "variant"),
    "fixtures/reject-receipt-completed-uncertain.json": fixture("job.receipt", { requestId: T.requestId, commandId: T.commandId, binding: binding(), epochs: epochs(), jobId: T.jobId,
      outcome: "completed", state: "uncertain", receiptRevision: 10, resultSha256: T.sha256 }, "reject", "variant"),
    "fixtures/reject-receipt-uncertain-result.json": fixture("job.receipt", { requestId: T.requestId, commandId: T.commandId, binding: binding(), epochs: epochs(), jobId: T.jobId,
      outcome: "uncertain", state: "uncertain", receiptRevision: 11, resultSha256: T.sha256 }, "reject", "variant"),
    "fixtures/reject-takeover-skips-revision.json": fixture("owner.session.status", { requestId: T.requestId, commandId: T.commandId, binding: binding(), epochs: epochs(), sessionId: T.sessionId,
      mode: "control", state: "opened", previousControlRevision: 3, controlRevision: 5, inputAuthority: "exclusive", attachmentTransferred: false }, "reject", "invariant"),
    "fixtures/reject-owner-status-watch-exclusive.json": fixture("owner.session.status", { requestId: T.requestId, commandId: T.commandId, binding: binding(), epochs: epochs(), sessionId: T.sessionId,
      mode: "watch", state: "opened", previousControlRevision: 3, controlRevision: 3, inputAuthority: "exclusive", attachmentTransferred: false }, "reject", "variant"),
    "fixtures/reject-attachment-acquired-without-lock.json": fixture("attachment.status", { requestId: T.requestId, commandId: T.commandId, binding: binding(), outcome: "acquired",
      attachmentEpoch: 7, runtimeEpoch: 4, hostLockId: null }, "reject", "variant"),
  };
}
function admissionRejects() {
  return {
    "fixtures/reject-admission-wrong-owner.json": fixture("case.request_admission", admissionCase({ trusted: { ownerUserId: "@other:atum.example" } }), "reject", "invariant"),
    "fixtures/reject-admission-wrong-agent.json": fixture("case.request_admission", admissionCase({ trusted: { agentPrincipal: "13131313-1313-4313-8313-131313131313" } }), "reject", "invariant"),
    "fixtures/reject-admission-wrong-computer.json": fixture("case.request_admission", admissionCase({ trusted: { computerId: "14141414-1414-4414-8414-141414141414" } }), "reject", "invariant"),
    "fixtures/reject-admission-stale-sequence.json": fixture("case.request_admission", admissionCase({ trusted: { lastSequence: 12 } }), "reject", "invariant"),
    "fixtures/reject-admission-expired.json": fixture("case.request_admission", admissionCase({ trusted: { receivedAt: T.now + 45_001 } }), "reject", "invariant"),
    "fixtures/reject-admission-future-issued.json": fixture("case.request_admission", admissionCase({ request: { meta: meta({ issuedAt: T.now + 30_001, expiresAt: T.now + 45_000 }) } }), "reject", "invariant"),
    "fixtures/reject-admission-bad-signature.json": fixture("case.request_admission", admissionCase({ facts: { signatureValid: false } }), "reject", "invariant"),
    "fixtures/reject-admission-unpinned-key.json": fixture("case.request_admission", admissionCase({ facts: { keyPinned: false } }), "reject", "invariant"),
    "fixtures/reject-admission-nonce-replay.json": fixture("case.request_admission", admissionCase({ facts: { nonceSeen: true } }), "reject", "invariant"),
    "fixtures/reject-admission-command-replay.json": fixture("case.request_admission", admissionCase({ facts: { commandIdSeen: true } }), "reject", "invariant"),
  };
}
function admissionReasonAccepts() {
  const refused = (reason, overrides) => fixture("case.request_admission", admissionCase({ ...overrides, expect: { outcome: "refused", reason } }));
  return {
    "fixtures/request-admission.bad-signature.json": refused("bad_signature", { facts: { signatureValid: false } }),
    "fixtures/request-admission.replayed-command.json": refused("replayed", { facts: { commandIdSeen: true } }),
    "fixtures/request-admission.wrong-owner.json": refused("wrong_owner", { trusted: { ownerUserId: "@other:atum.example" } }),
    "fixtures/request-admission.wrong-agent.json": refused("wrong_agent", { trusted: { agentPrincipal: "13131313-1313-4313-8313-131313131313" } }),
    "fixtures/request-admission.wrong-computer.json": refused("wrong_computer", { trusted: { computerId: "14141414-1414-4414-8414-141414141414" } }),
    "fixtures/request-admission.stale-sequence.json": refused("stale_sequence", { trusted: { lastSequence: 12 } }),
    "fixtures/request-admission.expired.json": refused("expired", { trusted: { receivedAt: T.now + 45_001 } }),
    "fixtures/request-admission.future-issued.json": refused("expired", { request: { meta: meta({ issuedAt: T.now + 30_001, expiresAt: T.now + 45_000 }) } }),
  };
}
function controlRejects() {
  return {
    "fixtures/reject-control-watch-exclusive.json": fixture("case.control_admission", controlCase({ sessionMode: "watch" }), "reject", "invariant"),
    "fixtures/reject-control-closed.json": fixture("case.control_admission", controlCase({ sessionState: "closed" }), "reject", "invariant"),
    "fixtures/reject-control-not-exclusive.json": fixture("case.control_admission", controlCase({ inputAuthority: "none" }), "reject", "invariant"),
    "fixtures/reject-control-no-authority.json": fixture("case.control_admission", controlCase({ authorityPresent: false }), "reject", "invariant"),
  };
}

export function buildDeviceService3() {
  const contract = {
    contract_id: "atum.device-service", version: 3, status: "frozen",
    require_reject_per_invariant: true, require_illegal_transition_per_machine: true,
    reservation: { requested: 2, selected: 3, reason: "device-service/v2 is historically reserved by commit c457c751" },
    row: "Phase 1 cloud computer: cloud/Linux enrollment, control, presence and durable jobs",
    compatibility: {
      predecessorMacProfiles: ["atum.device-service/1", "atum.device-service/1.1"],
      predecessorMacBehavior: "continue_on_v1_hub_without_cloud_features",
      migratedAgentOldController: "claim_denied",
      oldClient: "update_required",
    },
    signing: {
      domain: "atum.device-service.v3\\u0000", canonical: "packages/protocol/src/host-fs.ts canonicalJson",
      signedBytes: "utf8(domain + message + NUL) || utf8(canonicalJson(body_without_signature))",
      replayKey: ["signerKeyId", "commandId", "sequence", "nonce"], expirySkewMs: 30_000,
      maxSignedLifetimeMs: MAX_SIGNED_LIFETIME_MS,
      pinnedKeyRule: "signerKeyId must resolve to the pinned active key for the declared signer; an unpinned key is bad_signature",
      keyIdDerivation: "unpadded base64url(sha256(SPKI DER)); Ed25519 is pure; ECDSA_P256 uses SHA-256 and IEEE-P1363 r||s",
      signers: {
        "enrollment.request": ["cloud_workload"], "rotation.request": ["cloud_workload"], "capabilities.offer": ["cloud_workload"],
        "presence.update": ["cloud_workload"], "job.start": ["platform_controller"], "job.status.request": ["platform_controller"],
        "job.stop": ["platform_controller"], "owner.session.open": ["owner_client", "platform_controller"],
        "owner.control.command": ["owner_client", "platform_controller"], "attachment.claim": ["platform_controller"],
        "attachment.revoke": ["platform_controller"],
      },
      rotation: "signed by the previous pinned key; previous_kid equals signerKeyId; next_epoch increments by one; next key differs",
      ownerBinding: "registry resolves owner/agent/computer from placement and refuses any mismatch",
    },
    authority: {
      freshGrants: "per turn and per job through the control seam; memory/tmpfs only; never persisted; expires no later than 2 hours after issue",
      watch: "read-only display stream; exclusive input is refused",
      takeover: "exclusive screen-input authority on the same computer; increments controlRevision; never transfers the executor lease or attachment",
      recovery: "recovering enters waiting_authority; only a fresh grant may enter running, and running implies authorityPresent=true",
      unknownOutcome: "uncertain permits no execution transition; only explicit reconcile may leave it; a possible effect is never replayed under a new commandId",
    },
    identity: { computerId: "the stable cloud device_services.deviceServiceId; it does not change across wake, stop, restart or host movement" },
    routing: {
      capabilities: ["terminal", "files", "browser", "computer_use"],
      defaultTarget: "the agent's cloud computer",
      explicitDeviceSelection: "an explicitly selected Mac remains explicit and is never silently rerouted to cloud",
    },
    types: TYPES, directions: DIRECTIONS, messages: MESSAGES, invariants: INVARIANTS, state_machines: MACHINES,
  };
  return {
    dir: DIR, contract, fixtures: fx,
    readme: readme("atum.device-service", 3, `
This major freezes the device boundary for the Phase 1 persistent cloud computer. The requested
\`device-service/2\` number is unavailable: commit \`c457c751\` already reserved it for the historical
N-way Mac migration contract, so this independently incompatible wire uses **3**.

Cloud computers enroll as \`platform=linux\`, \`hosting=cloud\` through platform workload identity;
they do not fabricate Secure Enclave keys. Every effectful request is signed, owner/agent/computer
bound, command-ID keyed, expiry bounded and replay checked. Capability negotiation includes browser
routing, durable jobs, watch and control. Durable job states are exactly \`running\`,
\`waiting_authority\`, \`interrupted\`, \`recovering\`, \`completed\`, \`stopped\`, and \`uncertain\`.
Unknown effect outcomes remain honest and are not converted to success or blindly retried.

One placement attachment wins by platform CAS epoch plus host lock. Runtime and attachment epochs
fence stale traffic. Owner watch is read-only; takeover increments the control revision and grants
exclusive screen-input authority without transferring the computer lease. Old v1/v1.1 Mac device
connections continue on the old hub; they do not gain v3 cloud features.
`),
  };
}
