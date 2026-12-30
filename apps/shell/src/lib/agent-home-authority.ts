import { macHostSuffix, macHostPrefix } from './mac-cloudflare.ts';
import { ContactFactsResponseSchema, RoutineCoverageSchema } from "@atum/protocol";
import { CloudAuthorityError } from "./cloud-execution-authority.ts";
import { array, bool, capabilities, type Check, constant, deviceId, fingerprint, int, keyId, nullable, object, oneOf, pattern, pinnedKeys,
  shape, spkiP256, timestamp, UUID_TEXT, uuid } from "./contract-shape.ts";

// Exact-key validators for the S1 controller resources `agent` (spec/agent-home/v1, and the operation
// `requeue` of spec/agent-home/v1.3), `occurrences` (spec/cloud-execution/v1 §9) and `devices`
// (spec/device-service/v1), and for the shapes DA answers with. A request is refused with 400 invalid
// before any SQL; an answer that is not the contract's shape is 503, so a malformed authority result
// never reaches a controller. SQL re-checks every rule (supabase/migrations/0180, 0181, 0182, 0239);
// these validators only keep the edge exact. A platform whose database has no `requeue` yet answers
// it `matrix_invalid`, which reaches the controller as the same 400 invalid any malformed request gets.

const seq = int(1);
const generation = int(0);
const leaseGeneration = int(1);
const sha256Hex = pattern(/^[0-9a-f]{64}$/u);
const b64uSha256 = pattern(/^[A-Za-z0-9_-]{43}$/u);
const digest = pattern(/^sha256:[0-9a-f]{64}$/u);
const roomId = pattern(/^![!-~]+$/u, 2, 1024);
const eventId = pattern(/^[$][!-~]+$/u, 2, 1024);
const manifestKey = pattern(new RegExp(`^v1/${UUID_TEXT}/${UUID_TEXT}/generations/(?:0|[1-9][0-9]{0,15})[.]manifest$`, "u"));
const bodyKey = pattern(new RegExp(`^v1/${UUID_TEXT}/${UUID_TEXT}/outbox/${UUID_TEXT}$`, "u"));
const queueState = oneOf("queued", "waiting_device", "taken", "done", "dropped");
const outcome = oneOf("answered", "stopped", "failed", "uncertain");
const answerStatus = oneOf("memory_not_saved", "saved_to_drive", "saved_as_copy", "save_unconfirmed");
const statusCode = oneOf("stopped", "failed", "deadline", "couldnt_confirm", "unfunded", "trial_expired", "queue_full", "memory_not_saved",
  "couldnt_verify_mac", "resuming_on_device", "attachment_unsupported", "thread_unsupported", "saved_to_drive", "saved_as_copy", "save_unconfirmed", "reply_unreadable",
  "daily_cap", "daily_cap_warning");
const origin: Check = value => shape({ kind: constant("device"), deviceServiceId: uuid, assertionHash: b64uSha256 })(value)
  || shape({ kind: constant("other") })(value) || shape({ kind: constant("schedule") })(value);
const usage = shape({ computeSeconds: int(0, 86400) });
const occurrenceOutcomeShape = shape({
  profile: constant("atum.occurrence-outcome/1"),
  stage: oneOf("policy", "script", "preflight", "model", "delivery"),
  code: oneOf(
    "completed", "legacy_unclassified", "disabled", "not_due", "owner_active", "pending_work",
    "missing_time_zone", "audience_unavailable", "source_denied", "source_unavailable", "source_failed",
    "no_change", "model_budget_exhausted", "compute_budget_exhausted", "unfunded", "lease_lost",
    "definition_stale", "tools_policy_mismatch", "script_failed", "script_timeout", "preflight_failed",
    "model_failed", "result_invalid", "submission_unknown", "delivery_pending", "delivery_failed", "stopped",
  ),
  retryable: bool,
  disposition: oneOf("deferred", "silent", "offer", "delivered", "failed", "stopped", "uncertain"),
  native: nullable(shape({
    jobId: pattern(/^[A-Za-z0-9][A-Za-z0-9._:-]*$/u, 1, 128),
    executionId: pattern(/^[A-Za-z0-9][A-Za-z0-9._:-]*$/u, 1, 128),
  })),
});
const occurrenceOutcome: Check = value => occurrenceOutcomeShape(value) && object(value) && (
  (value.code !== "completed" || ["silent", "offer", "delivered"].includes(String(value.disposition)))
  && (!["silent", "offer", "delivered"].includes(String(value.disposition)) || ["completed", "no_change"].includes(String(value.code)))
  && (value.disposition !== "failed" || !["completed", "no_change"].includes(String(value.code)))
);
const occurrenceOutcomeMatches = (value: unknown) => {
  if (!object(value) || !object(value.occurrenceOutcome)) return true;
  const expected = value.outcome === "answered"
    ? value.delivery === "silent" ? "silent" : "delivered"
    : value.outcome;
  return value.occurrenceOutcome.disposition === expected;
};
// atum.agent-home/1.6: what a put-back turn's spent run is known to have done. Tool NAMES only, never arguments or content.
const requeueEffect = oneOf("none", "read_only", "side_effect_possible");
const toolName = pattern(/^[A-Za-z0-9_.:/-]{1,64}$/u);
const resumeFacts = shape({ attempt: int(1, 100), effect: requeueEffect, tools: array(toolName, 12) });
const requeueFields = { seq, leaseToken: uuid, leaseGeneration, effect: requeueEffect, tools: array(toolName, 12) };
const homeMaxBytes = 2_147_483_648;
const homeRef = shape({ generation, manifestKey, manifestSha256: sha256Hex, sizeBytes: int(0, homeMaxBytes), imageDigest: digest, configDigest: digest, quiesced: bool });
const outboxRef: Check = value =>
  shape({ outboxId: uuid, kind: constant("answer"), bodySha256: sha256Hex, bodyKey }, { statusCode: answerStatus })(value)
  || shape({ outboxId: uuid, kind: constant("status"), statusCode, bodySha256: sha256Hex, bodyKey })(value)
  || shape({ outboxId: uuid, kind: constant("file"), bodySha256: sha256Hex, bodyKey })(value);
const base = (operation: string) => ({ executorId: uuid, operation: constant(operation) });
const nextGeneration = (value: Record<string, unknown>) =>
  !object(value.home) || value.home.generation === (value.expectedGeneration as number) + 1;
const ownedKeys = (value: Record<string, unknown>, owner: string, agent: string) => {
  const prefix = `v1/${owner}/${agent}/`;
  const home = value.home, outbox = value.outbox;
  return (!object(home) || (String(home.manifestKey).startsWith(prefix) && home.manifestKey === `${prefix}generations/${String(home.generation)}.manifest`))
    && (!object(outbox) || outbox.bodyKey === `${prefix}outbox/${String(outbox.outboxId)}`);
};

const AGENT_REQUESTS: Record<string, Check> = {
  enqueue: value => shape({ ...base("enqueue"), source: constant("matrix"), roomId, eventId, requestHash: sha256Hex, hashVersion: constant(2), senderDevice: deviceId, origin })(value)
    || shape({ ...base("enqueue"), source: constant("occurrence"), occurrenceId: uuid, origin: shape({ kind: constant("schedule") }) }, { roomId })(value)
    || shape({ ...base("enqueue"), source: constant("followup"), roomId, eventId, requestHash: sha256Hex, hashVersion: constant(2), parentInvocationId: uuid,
      waitDeviceServiceId: uuid, origin }, { senderDevice: deviceId })(value),
  receipt: shape({ ...base("receipt"), seq, originReceiptEvent: eventId }),
  wake: shape({ ...base("wake"), deviceServiceId: uuid }),
  take: shape({ ...base("take"), leaseToken: uuid }),
  dispatched: shape({ ...base("dispatched"), seq, leaseToken: uuid, invocationId: uuid }),
  release: shape({ ...base("release"), seq, leaseToken: uuid }),
  commit: value => (shape({ ...base("commit"), seq, leaseToken: uuid, leaseGeneration, invocationId: uuid, outcome, usage, expectedGeneration: generation, outbox: outboxRef }, { home: homeRef })(value)
    || shape({ ...base("commit"), seq, leaseToken: uuid, leaseGeneration, occurrenceId: uuid, outcome, usage, expectedGeneration: generation, outbox: outboxRef }, { home: homeRef })(value)
    // atum.agent-home/1.8: the silent form is occurrence-only and answered, and carries no outbox and no invocationId.
    || shape({ ...base("commit"), seq, leaseToken: uuid, leaseGeneration, occurrenceId: uuid, outcome: constant("answered"), usage, expectedGeneration: generation,
      delivery: constant("silent") }, { home: homeRef })(value)
    // atum.agent-home/1.9: only occurrence commits add the shared outcome receipt.
    || shape({ ...base("commit"), seq, leaseToken: uuid, leaseGeneration, occurrenceId: uuid, outcome, usage, expectedGeneration: generation,
      outbox: outboxRef, occurrenceOutcome }, { home: homeRef })(value)
    || shape({ ...base("commit"), seq, leaseToken: uuid, leaseGeneration, occurrenceId: uuid, outcome: constant("answered"), usage,
      expectedGeneration: generation, delivery: constant("silent"), occurrenceOutcome }, { home: homeRef })(value))
    && nextGeneration(value as Record<string, unknown>) && occurrenceOutcomeMatches(value),
  learn: value => shape({ ...base("learn"), leaseToken: uuid, leaseGeneration, expectedGeneration: generation, home: homeRef })(value)
    && nextGeneration(value as Record<string, unknown>),
  abandon: shape({ ...base("abandon"), seq, leaseToken: uuid, leaseGeneration,
    reason: oneOf("stale", "unfunded", "trial_expired", "unverified_origin", "unsupported", "failed"), outbox: outboxRef }),
  requeue: value => shape({ ...base("requeue"), ...requeueFields, invocationId: uuid })(value)
    || shape({ ...base("requeue"), ...requeueFields, occurrenceId: uuid })(value),
  outbox: shape({ ...base("outbox"), leaseToken: uuid }),
  published: shape({ ...base("published"), outboxId: uuid, publishedEvent: eventId }),
  home: shape(base("home")),
  contactFacts: shape({ ...base("contactFacts"), seq, leaseToken: uuid, invocationId: uuid, roomId, eventId }),
};

/** The `agent` resource's request, exactly. `owner`/`agent` (from the trusted binding) pin S3 keys. */
export function agentOperationInput(value: unknown, binding?: { ownerPrincipal: string; agentPrincipal: string }): Record<string, unknown> {
  const check = object(value) && typeof value.operation === "string" ? AGENT_REQUESTS[value.operation] : undefined;
  if (!check || !check(value) || (binding && !ownedKeys(value as Record<string, unknown>, binding.ownerPrincipal, binding.agentPrincipal)))
    throw new CloudAuthorityError(400, "invalid");
  return value as Record<string, unknown>;
}

const queuedItem = shape({ seq, source: oneOf("matrix", "occurrence", "followup"), hashVersion: constant(2), origin, enqueuedAt: timestamp, takenLeaseGeneration: leaseGeneration },
  { roomId, eventId, occurrenceId: uuid, parentInvocationId: uuid, waitDeviceServiceId: uuid, requestHash: sha256Hex, senderDevice: deviceId, originReceiptEvent: eventId });
const staleItem = shape({ seq, source: oneOf("matrix", "occurrence", "followup"), takenLeaseGeneration: leaseGeneration, dispatched: bool },
  { roomId, eventId, occurrenceId: uuid, parentInvocationId: uuid, waitDeviceServiceId: uuid, invocationId: uuid });
const takeResponse: Check = value => shape({ item: nullable(queuedItem), stale: array(seq, 100, true) },
  { staleItems: array(staleItem, 100) })(value) && (!object(value) || !Array.isArray(value.staleItems)
    || JSON.stringify(value.stale) === JSON.stringify(value.staleItems.map(item => (item as { seq: number }).seq)));
const ok = shape({ ok: constant(true) });
const AGENT_RESPONSES: Record<string, Check> = {
  enqueue: shape({ seq, state: queueState, duplicate: bool }),
  receipt: ok,
  wake: shape({ woken: array(seq, 100) }),
  take: takeResponse,
  dispatched: ok,
  release: ok,
  commit: shape({ transactionId: uuid, homeGeneration: generation }),
  learn: shape({ homeGeneration: generation }),
  abandon: shape({ transactionId: uuid, state: oneOf("done", "dropped"), outcome: nullable(constant("uncertain")) }),
  requeue: shape({ seq, state: constant("queued"), attempt: int(1, 100) }),
  outbox: shape({ rows: array(shape({ outboxId: uuid, kind: oneOf("answer", "status", "file"), statusCode: nullable(statusCode), bodySha256: sha256Hex, bodyKey,
    transactionId: uuid, queueSeq: nullable(seq), invocationId: nullable(uuid), occurrenceId: nullable(uuid), roomId: nullable(roomId), eventId: nullable(eventId),
    createdAt: timestamp }), 100) }),
  published: ok,
  home: value => shape({ generation: constant(0), manifestKey: constant(null), manifestSha256: constant(null), committedAt: constant(null) })(value)
    || shape({ generation: int(1), manifestKey, manifestSha256: sha256Hex, sizeBytes: int(0, homeMaxBytes), imageDigest: digest, configDigest: digest,
      quiesced: bool, parentGeneration: generation, committedAt: timestamp })(value),
  contactFacts: value => ContactFactsResponseSchema.safeParse(value).success,
};

// A shared terminal `queue_full` refusal: the enqueue RPC recorded the Matrix event as `dropped` because the
// queue was full, and answers that, on the first call and on every duplicate, with exactly these four keys.
// The wire is unchanged: it leaves as the same 409 `queue_full` the PT409 raise does (spec/agent-home/v1.7
// queue-full.error.json), so a retrier whose first 409 was lost still learns the event was refused. Only
// this exact closed shape is translated. Any other `terminalReason`, a `terminalReason` on a state that is
// not `dropped`, or any extra key fails the closed enqueue shape below as 503 response_invalid. A `dropped`
// answer without `terminalReason` (a stale drop) stays a 200. This translator must be live before the SQL
// that emits the shape is (rollout order: Shell first, then SQL; to roll back, SQL down first).
const enqueueQueueFullRefusal = shape({ seq, state: constant("dropped"), duplicate: bool, terminalReason: constant("queue_full") });

/** DA's answer to an `agent` operation, exactly, or 503. A shared terminal `queue_full` refusal is the 409 it stands for. */
export function agentOperationResult(operation: string, value: unknown): unknown {
  if (operation === "enqueue" && enqueueQueueFullRefusal(value)) throw new CloudAuthorityError(409, "queue_full");
  const check = Object.hasOwn(AGENT_RESPONSES, operation) ? AGENT_RESPONSES[operation] : undefined;
  if (!check || !check(value)) throw new CloudAuthorityError(503, "response_invalid");
  return value;
}

// ── occurrences (atum.cloud-execution/1 §9) ─────────────────────────────────────────
const scheduleId = pattern(/^[A-Za-z0-9_-]+$/u, 1, 64);
const OCCURRENCE_REQUESTS: Record<string, Check> = {
  claim: shape({ operation: constant("claim"), executorId: uuid, protocol: constant(3), leaseToken: uuid, scheduleId, occurrenceAt: timestamp,
    definitionDigest: sha256Hex, catchupWindowMs: int(120000, 7200000), roomId }),
  dispatch: shape({ operation: constant("dispatch"), executorId: uuid, protocol: constant(3), leaseToken: uuid, occurrenceId: uuid }),
  complete: value => shape({ operation: constant("complete"), executorId: uuid, protocol: constant(3), occurrenceId: uuid, outcome, usage })(value)
    || shape({ operation: constant("complete"), executorId: uuid, protocol: constant(4), occurrenceId: uuid, outcome, usage,
      occurrenceOutcome })(value) && occurrenceOutcomeMatches(value),
  published: shape({ operation: constant("published"), executorId: uuid, protocol: constant(3), occurrenceId: uuid, publishedEvent: eventId }),
};
export function occurrenceOperationInput(value: unknown): Record<string, unknown> {
  const check = object(value) && typeof value.operation === "string" ? OCCURRENCE_REQUESTS[value.operation] : undefined;
  if (!check || !check(value)) throw new CloudAuthorityError(400, "invalid");
  return value as Record<string, unknown>;
}
const funding = oneOf("trial", "wallet");
const microProtons = int(0);
const providerModel = pattern(/^[A-Za-z0-9][A-Za-z0-9._/-]{0,199}$/u);
/** The managed-model keys `matrix_model_apply_grant` (0226, 0241) adds to `grants.model` on a dispatch, as atum.cloud-execution/1.7 and 1.8
 * define them (the `managed_default_grant` and `google_protected_grant` types): the default branch carries `effort` and `policyDigest`, the
 * Google-protected branch carries `googlePolicy` and `latchState` instead, and the managed alias under a latched agent carries both families.
 * All optional here, since the shape is one for every managed branch; the controller, not the Shell, holds the exact per-branch pin. */
const MODEL_GRANT_KEYS: Record<string, Check> = {
  alias: pattern(/^[a-z0-9-]+$/u, 1, 40), model: pattern(/^[a-z0-9-]+$/u, 1, 40), effort: pattern(/^[a-z]{1,16}$/u), policyDigest: sha256Hex,
  contextBudget: int(1), outputBudget: int(1), maxTurnMicroProtons: int(1), googlePolicy: constant("limited_use_v1"), latchState: oneOf("eligible", "latched"),
};
const managedModelGrant = shape({ token: pattern(/^[A-Za-z0-9_-]{43}$/u), expiresAt: timestamp,
  aliases: array(pattern(/^[a-z0-9-]+$/u, 1, 40), 8, true, 1), ceilingMicroProtons: microProtons, funding }, MODEL_GRANT_KEYS);
const subscriptionModelGrant = shape({ token: pattern(/^[A-Za-z0-9_-]{43}$/u), expiresAt: timestamp,
  source: constant("opencode_go"), aliases: array(providerModel, 1, true, 1), alias: providerModel, model: providerModel,
  effort: oneOf("low", "medium", "high"), policyDigest: sha256Hex, contextBudget: int(1, 2_000_000),
  outputBudget: int(1, 2_000_000), maxTurnMicroProtons: constant(0), connectionRevision: int(1) });
const chatGptRelayModelGrant = shape({ token: pattern(/^[A-Za-z0-9_-]{43}$/u), expiresAt: timestamp,
  source: constant("chatgpt_plan"), aliases: array(providerModel, 1, true, 1), alias: providerModel, model: providerModel,
  effort: oneOf("low", "medium", "high"), policyDigest: sha256Hex, contextBudget: int(1, 2_000_000),
  outputBudget: int(1, 200_000), maxTurnMicroProtons: constant(0), relayRevision: int(1), relayDeviceServiceId: uuid });
const modelGrant: Check = value => managedModelGrant(value) || subscriptionModelGrant(value) || chatGptRelayModelGrant(value);
const occurrenceResult = shape({ occurrenceId: uuid, state: oneOf("claimed", "dispatched", "completed", "skipped"), scheduleId, occurrenceAt: timestamp,
  agentPrincipal: uuid, executorId: uuid, roomId, expiresAt: timestamp }, {
  coverage: value => RoutineCoverageSchema.safeParse(value).success,
  skipReason: oneOf("superseded", "missed", "unfunded", "capacity_unavailable", "stopped", "revoked", "access_ended"), transactionId: uuid, publishedEvent: eventId, outcome,
  occurrenceOutcome,
  resume: resumeFacts,
  grants: shape({ model: modelGrant }),
  budget: shape({ reservationId: uuid, funding, ceilingMicroProtons: microProtons, computeSeconds: int(1, 86400), firstAdmission: bool }, {
    runTokenBudget: shape({ inputTokens: int(1), outputTokens: int(1) }),
  }),
});
export function occurrenceOperationResult(value: unknown): unknown {
  if (!occurrenceResult(value)) throw new CloudAuthorityError(503, "response_invalid");
  return value;
}

// ── invocations (atum.cloud-execution/1, as the participant function answers; atum.agent-home/1.3 for `resume`) ──────
/** DA's answer to an `invocations` operation (claim, dispatch, recover, complete, published). The answer is the participant function's and
 * is forwarded as it is, except for `resume` (atum.agent-home/1.3: what a put-back message's spent runs are known to have done), which, like
 * an occurrence's, is exactly the pack's shape (a closed effect, at most twelve tool NAMES, no other key) or the answer is 503: a malformed
 * authority result never reaches a controller, and facts a controller will act on (resume silently, or tell the owner) are never guessed. */
export function invocationOperationResult(value: unknown): unknown {
  if (object(value) && Object.hasOwn(value, "resume") && !resumeFacts(value.resume)) throw new CloudAuthorityError(503, "response_invalid");
  return value;
}

// ── devices (atum.device-service/1) ─────────────────────────────────────────────────
export function devicesOperationInput(value: unknown): Record<string, unknown> {
  if (!shape({ executorId: uuid, operation: oneOf("list", "list_native") })(value)
    && !shape({ executorId: uuid, operation: constant("ssh_publish_key"), agentId: uuid, publicKey: sshPublicKey }, { purpose: constant("shell") })(value)) throw new CloudAuthorityError(400, "invalid");
  return value as Record<string, unknown>;
}
const controllerDevice = shape({ deviceServiceId: uuid, displayName: pattern(/^[\s\S]+$/u, 1, 64), identityKey: spkiP256,
  identityKeyId: keyId, approvalKeyId: keyId, matrixDeviceId: deviceId, matrixFingerprint: fingerprint,
  enrollmentEpoch: int(1), scopes: capabilities, pinnedControllerKeys: pinnedKeys, state: oneOf("active", "revoked"), revokeSeq: int(0) });
export const sshHost = (value:unknown):value is string => {
  let suffix:string, prefix:string;
  try { suffix=macHostSuffix(); prefix=macHostPrefix(); } catch { return false; }
  return typeof value==='string' && value.length<=253 && value.endsWith(suffix) && value.startsWith(prefix)
    && /^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$(?![\s\S])/.test(value.slice(0,-suffix.length));
};
export const sshUser = pattern(/^[A-Za-z_][A-Za-z0-9_-]{0,31}$(?![\s\S])/u);
export function sshPublicKey(value: unknown): boolean {
  if (typeof value !== "string" || value.length !== 80 || !/^ssh-ed25519 [A-Za-z0-9+/]{68}$/u.test(value)) return false;
  const bytes = Buffer.from(value.slice(12), "base64");
  return bytes.length === 51 && bytes.subarray(0, 19).equals(Buffer.from("0000000b7373682d6564323535313900000020", "hex"));
}
export const nativeSsh = shape({ host: sshHost, user: sshUser, knownHost: sshPublicKey, epoch: int(1) });
export const sshPublished = shape({ agentId: uuid, publicKey: sshPublicKey, updatedAt: timestamp });
const sshAuthorizedKey = shape({ agentId: uuid, publicKey: sshPublicKey, updatedAt: timestamp, purpose: oneOf("shell", "relay") });
export const sshAuthorizedKeys = (value: unknown, purposes = false): boolean => Array.isArray(value) && value.every(purposes ? sshAuthorizedKey : sshPublished);
const nativeControllerDevice: Check = value => {
  if (!object(value)) return false;
  const { nativeSsh: route, lastSeenAt, ...base } = value;
  return (!Object.hasOwn(value, "lastSeenAt") || lastSeenAt === null || timestamp(lastSeenAt))
    && controllerDevice(base) && (!Object.hasOwn(value, "nativeSsh") || nativeSsh(route)
    && Array.isArray(value.scopes) && value.scopes.includes("terminal")
    && object(route) && route.epoch === value.enrollmentEpoch && value.state === "active");
};
export function devicesOperationResult(value: unknown, operation = "list"): unknown {
  const valid = operation === "ssh_publish_key" ? sshPublished(value)
    : shape({ deviceServices: array(operation === "list_native" ? nativeControllerDevice : controllerDevice, 64) })(value);
  if (!valid) throw new CloudAuthorityError(503, "response_invalid");
  return value;
}
