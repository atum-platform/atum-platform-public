import { createHash } from "node:crypto";
import {
  REFUSED_BOUNDARY_HEADERS,
  UUID_LOWER_RE as CONTROLLER_UUID,
  UUID_RE as UUID,
  exactKeys,
  findForbiddenHeader,
  isPlainObject as object,
} from "./http-guards.ts";

export type CloudRpc = (name: string, args: Record<string, unknown>) => Promise<unknown>;

export class CloudAuthorityError extends Error {
  readonly status: 400 | 401 | 403 | 409 | 429 | 503;
  readonly reason: string | undefined;
  readonly revision: number | undefined;
  readonly policyDigest: string | undefined;
  /** Closed per-reason facts for the refusal body. Only `daily_cap_exhausted` uses it today:
   * the 1.11 `cap` and `spend` objects, emitted beside `reason` and never as an ambient meter. */
  readonly details: Record<string, unknown> | undefined;
  readonly retryAfterSeconds: number | undefined;
  constructor(status: 400 | 401 | 403 | 409 | 429 | 503, reason?: string, revision?: number, policyDigest?: string,
    details?: Record<string, unknown>, retryAfterSeconds?: number) {
    super(reason); this.status = status; this.reason = reason; this.revision = revision;
    this.policyDigest = policyDigest; this.details = details; this.retryAfterSeconds = retryAfterSeconds;
  }
}

/** Frozen cloud/first-use denials; unknown provider text must stay redacted. */
export function cloudRpcError(error: { code?: string | null; message?: string | null; details?: string | null; hint?: string | null }): CloudAuthorityError | undefined {
  if (error.message === "cloud_denied") return new CloudAuthorityError(403);
  const reasons = ["invalid", "request_conflict", "bootstrap_required", "cohort_budget_exhausted", "verification_required",
    "not_offered", "trial_used", "budget_exhausted", "trial_expired", "entitlement_required", "consent_required",
    "enrollment_revoked", "handoff_expired", "unsupported_kind", "not_preferred", "already_dispatched", "stopped",
    "capacity_unavailable", "trust_required", "agent_inactive", "wrong_state", "stale_term", "not_eligible",
    // S1 (0179-0182): answering mode, device services, agent home.
    "cloud_answering", "answering_conflict", "cloud_enrollment_required", "queue_busy", "stale_generation", "queue_full", "not_taken",
    "unavailable", "owner_disabled", "model_unavailable", "effort_unavailable", "cost_limit", "data_restricted",
    "policy_disabled", "model_not_allowed", "cloud_unavailable", "provider_unavailable", "policy_changed",
    "not_connected", "stale_revision", "not_prepared",
    // Self-work slice A (0523-0524): the Work operations' conflicts and denials (a 409 when SQLSTATE PT409, else a 403).
    "stale_epoch", "ahead_of_head", "stale_grant", "audience_conflict", "route_closed",
    // REQ-SPACE-WORK-SPLIT-01 Phase 2 (0646): designated company host excludes Personal Work writers.
    "company_host",
    "stale_enrollment", "bad_signature", "wrong_owner", "rotation_unauthorized", "enrollment_conflict", "key_conflict", "unknown_controller_key", "revoked",
    // REQ-WORK-CONSENT-UX-01 (0605): explicit consent-gated Work selection refusal.
    "work_consent_required",
    // REQ-NEW-USER-FLOW-LEAN-01 (0616): conditional onboarding account consent conflict.
    "work_account_consent_already_configured",
    // cloud-execution/1.4 (0215): the owner's other running work is in the way, not money; wait and retry.
    "busy",
    // cloud-execution/1.11 (0268): the agent's Asia/Ho_Chi_Minh day is at or over its daily cap.
    // Terminal for the message, never a funding denial and never an uncertain outcome.
    "daily_cap_exhausted"];
  const reason = reasons.find(code => error.message === code || error.message === "cloud_" + code || error.details === code);
  if (!reason) return undefined;
  // 0646 Personal acceptance floor (§4.4): SQL preserves legacy message/detail (`stale_epoch` or `route_closed`)
  // and emits `fresh_acceptance_required:<floor>` in HINT. We carry the parsed floor internally so callers that
  // negotiated `Atum-Work-Floor: 1` get 409 `fresh_acceptance_required`, while legacy callers see byte-identical replies.
  const floorMatch = typeof error.hint === "string" ? /^fresh_acceptance_required:([1-9][0-9]*)$/u.exec(error.hint) : null;
  const minimumAcceptanceEpoch = floorMatch ? Number(floorMatch[1]) : undefined;
  const floorDetails =
    minimumAcceptanceEpoch !== undefined && Number.isSafeInteger(minimumAcceptanceEpoch)
      ? { minimumAcceptanceEpoch }
      : undefined;
  // SQL marks a conflict with SQLSTATE PT409 (as 0150 marks a bound with PT429).
  return new CloudAuthorityError(error.code === "PT409" || ["request_conflict", "model_unavailable",
    "effort_unavailable", "cost_limit", "data_restricted", "policy_changed",
    "work_account_consent_already_configured"].includes(reason) ? 409 :
    ["capacity_unavailable", "unavailable", "provider_unavailable", "cloud_unavailable", "policy_disabled"].includes(reason) ? 503 : reason === "busy" ? 429 :
    ["invalid", "consent_required", "unsupported_kind", "bad_signature", "unknown_controller_key"].includes(reason) ? 400 : 403,
    reason, undefined, undefined, floorDetails);
}

const SHA256 = /^[a-f0-9]{64}$/;
const CONTROLLER_TOKEN = /^[A-Za-z0-9_-]{43}$/;
const device = (value: unknown) => typeof value === "string" && /^[!-~]{1,255}$/.test(value);
const matrixUser = (value: unknown): value is string => typeof value === "string" && /^@[^:\s]+:[^\s]+$/.test(value) && value.length <= 1024;
const agentTaskBinding = (value: unknown): value is Record<string, unknown> => object(value)
  && exactKeys(value,["v","task_id","owner","origin_principal","origin_user","target_principal","target_user",
    "main_principal","main_user","created_at","expires_at"])
  && value.v === 1 && UUID.test(String(value.task_id)) && UUID.test(String(value.origin_principal))
  && UUID.test(String(value.target_principal)) && UUID.test(String(value.main_principal))
  && matrixUser(value.owner) && matrixUser(value.origin_user) && matrixUser(value.target_user) && matrixUser(value.main_user)
  && Number.isSafeInteger(value.created_at) && Number(value.created_at) >= 0
  && Number.isSafeInteger(value.expires_at) && Number(value.expires_at) > Number(value.created_at)
  && Number(value.expires_at) - Number(value.created_at) <= 30 * 60_000
  && value.origin_principal !== value.target_principal && value.origin_user !== value.target_user;
const fileResource = (value: unknown) => object(value) && exactKeys(value,["storage","space","opaque"])
  && [value.storage,value.space,value.opaque].every(v=>typeof v === "string" && /^[!-~]{1,255}$/.test(v))
  && !String(value.storage).includes("$") && !String(value.space).includes("$");
const etag = (v:unknown) => typeof v === "string" && /^[!-~]{1,512}$/.test(v);
const fileSize = (v:unknown) => Number.isSafeInteger(v) && Number(v)>=0 && Number(v)<=5*1024*1024;

export function taskFileGrantInput(value: unknown): Record<string,unknown> {
  if (!object(value) || typeof value.mode!=="string" || !["read","create","replace"].includes(value.mode)
    || !exactKeys(value,["requestId","agentPrincipal","roomId","eventId","mode","resource","size",value.mode==="create"?"leafName":"etag"])
    || typeof value.requestId!=="string" || !CONTROLLER_UUID.test(value.requestId)
    || typeof value.agentPrincipal!=="string" || !CONTROLLER_UUID.test(value.agentPrincipal)
    || typeof value.roomId!=="string" || !/^![!-~]{1,254}$/.test(value.roomId)
    || typeof value.eventId!=="string" || !/^\$[!-~]{1,254}$/.test(value.eventId)
    || !fileResource(value.resource) || !fileSize(value.size)
    || (value.mode==="create" ? typeof value.leafName!=="string" || !/^[^\p{Cc}/\\]{1,128}$/u.test(value.leafName) || [".",".."].includes(value.leafName) : !etag(value.etag)))
    throw new CloudAuthorityError(400,"invalid");
  return value;
}

export function taskFileOperationInput(value: unknown): Record<string,unknown> {
  if (object(value) && value.operation === "list") {
    if (!exactKeys(value,["operation","invocationId"]) || typeof value.invocationId!=="string" || !CONTROLLER_UUID.test(value.invocationId))
      throw new CloudAuthorityError(400,"invalid");
    return value;
  }
  if (!object(value) || typeof value.operation!=="string" || !["read","admit","check","finish"].includes(value.operation)) throw new CloudAuthorityError(400,"invalid");
  const keys=["operation","grantId","invocationId"];
  if(value.operation==="admit") keys.push("artifactId","sha256","size");
  if(value.operation==="check") keys.push("artifactId","admissionId");
  if(value.operation==="finish") {
    keys.push("artifactId","admissionId","state");
    if(value.state==="committed") keys.push("receipt");
  }
  if(!exactKeys(value,keys) || ![value.grantId,value.invocationId].every(v=>typeof v === "string" && CONTROLLER_UUID.test(v))
    || value.operation!=="read" && (typeof value.artifactId!=="string" || !CONTROLLER_UUID.test(value.artifactId))
    || ["check","finish"].includes(value.operation) && (typeof value.admissionId!=="string" || !CONTROLLER_UUID.test(value.admissionId))
    || value.operation==="admit" && (typeof value.sha256!=="string" || !SHA256.test(value.sha256) || !fileSize(value.size)))
    throw new CloudAuthorityError(400,"invalid");
  if(value.operation==="finish") {
    if(typeof value.state!=="string" || !["committed","conflict","unknown"].includes(value.state)) throw new CloudAuthorityError(400,"invalid");
    if(value.state==="committed") {
      const receipt=value.receipt;
      if(!object(receipt) || !exactKeys(receipt,["resource","etag","sha256","size"]) || !fileResource(receipt.resource)
        || !etag(receipt.etag) || typeof receipt.sha256!=="string" || !SHA256.test(receipt.sha256) || !fileSize(receipt.size))
        throw new CloudAuthorityError(400,"invalid");
    }
  }
  return value;
}

/** One closed-code line per trust report: what the controller claimed and what the enrollment
 * became. No IDs, names or tokens. A refused report logs `state=refused`. */
export function cloudTrustLogLine(input: unknown, result: unknown): string {
  const i = object(input) ? input : {}, o = object(result) ? result : {};
  const report = ["trusted", "recovery_needed"].includes(String(i.report)) ? String(i.report) : "invalid";
  const facts = i.crossSigned === true && i.backupReadable === true ? "both"
    : i.crossSigned === true || i.backupReadable === true ? "partial" : "none";
  const state = ["provisioning", "awaiting_trust", "active"].includes(String(o.state)) ? String(o.state) : "refused";
  const trust = ["pending", "trusted", "recovery_needed"].includes(String(o.trust)) ? String(o.trust) : "none";
  return `cloud_trust report=${report} facts=${facts} state=${state} trust=${trust}`;
}

/** Funding denials that migration 0236's wrapper on atum.cloud_controller_invocation commits
 * instead of raising, so that the denial can be recorded (a RAISE rolls the record back with the
 * call). They reach the controller exactly as the RPC error did: 403 with the same reason. */
const COMMITTED_DENIALS: ReadonlySet<string> = new Set([
  "budget_exhausted",
  "trial_expired",
  "entitlement_required",
  "hire_renewal_required",
]);
const NO_COMMITTED_DENIALS: ReadonlySet<string> = new Set();

/** A committed SQL preference denial cannot use RAISE (it would erase yield).
 * Translate only its exact private shape after the transaction has completed. A dispatch's funding
 * denial (0236) uses the same envelope; only the invocation entry points accept those reasons. */
function committedCloudResult(value: unknown, denials: ReadonlySet<string> = NO_COMMITTED_DENIALS): unknown {
  if (object(value) && "_cloudError" in value) {
    const denial = value._cloudError;
    if (exactKeys(value, ["_cloudError"]) && object(denial) && exactKeys(denial, ["status", "reason"]) && denial.status === 403) {
      if (denial.reason === "not_preferred") throw new CloudAuthorityError(403, "not_preferred");
      if (typeof denial.reason === "string" && denials.has(denial.reason)) throw new CloudAuthorityError(403, denial.reason);
    }
    throw new CloudAuthorityError(503);
  }
  return value;
}

export function credentialDigest(value: string): string {
  return createHash("sha256").update(value, "utf8").digest("hex");
}

export function controllerCredentials(headers: Headers): { controller: string; credentialDigest: string } {
  const controller = headers.get("x-atum-controller") ?? "";
  const token = /^Bearer ([A-Za-z0-9_-]{43})$/.exec(headers.get("authorization") ?? "")?.[1];
  if (!CONTROLLER_UUID.test(controller) || !token || !CONTROLLER_TOKEN.test(token)
    || findForbiddenHeader(headers, REFUSED_BOUNDARY_HEADERS))
    throw new CloudAuthorityError(401);
  return { controller, credentialDigest: credentialDigest(token) };
}

export function enrollmentInput(value: unknown): Record<string, unknown> {
  if (!object(value) || !UUID.test(String(value.requestId)) || !device(value.ownerDevice)
    || !Number.isInteger(value.disclosureVersion) || (value.disclosureVersion as number) < 1
    || !["cloud", "owner_reader"].includes(String(value.kind))) throw new CloudAuthorityError(400, "invalid");
  if (value.disclosureBasis !== undefined && !["presented", "service_policy"].includes(String(value.disclosureBasis))) throw new CloudAuthorityError(400, "invalid");
  const keys = Object.keys(value);
  if (!keys.every(key => ["requestId", "kind", "agentPrincipal", "ownerDevice", "disclosureVersion", "disclosureBasis"].includes(key))) throw new CloudAuthorityError(400, "invalid");
  if (value.kind === "cloud" && !UUID.test(String(value.agentPrincipal))) throw new CloudAuthorityError(400, "invalid");
  if (value.kind === "owner_reader" && "agentPrincipal" in value) throw new CloudAuthorityError(400, "invalid");
  return value;
}

export function protocol3Input(value: unknown): Record<string, unknown> {
  if (!object(value) || value.protocol !== 3 || !UUID.test(String(value.executorId))
    || !["acquire", "release", "claim", "dispatch", "complete", "published", "recover"].includes(String(value.operation)))
    throw new CloudAuthorityError(400, "invalid");
  const operation = String(value.operation);
  const allowed = operation === "acquire"
    ? ["operation", "executorId", "protocol", "readiness", "leaseToken"]
    : operation === "release"
      ? ["operation", "executorId", "protocol", "leaseToken", "reason"]
      : ["operation", "executorId", "roomId", "eventId", "requestHash", "senderDevice", "protocol", "admission", "leaseToken", "invocationId", "publishedEvent", "outcome", "usage", "task"];
  if (!Object.keys(value).every(key => allowed.includes(key))) throw new CloudAuthorityError(400, "invalid");
  if (operation === "acquire") {
    const readiness = value.readiness;
    // `agentConversation` is the controller's one-conversation readiness (migration 0209,
    // atum.cloud-execution/1.3 A1). Mirror SQL exactly: absent is fine, present must be the
    // JSON boolean `true`; false, null, strings and numbers are invalid, as is any other key.
    if (!object(readiness) || !/^[a-f0-9]{10,64}$/.test(String(readiness.runtimeRevision))
      || !Array.isArray(readiness.capabilities) || !Number.isInteger(readiness.definitionRevision)
      || (readiness.definitionRevision as number) < 1
      || (Object.hasOwn(readiness, "agentConversation") && readiness.agentConversation !== true)
      || !Object.keys(readiness).every(key => ["runtimeRevision", "capabilities", "definitionRevision", "agentConversation"].includes(key)))
      throw new CloudAuthorityError(400, "invalid");
  }
  if (operation !== "acquire" && operation !== "release" && value.task !== undefined) {
    if (!agentTaskBinding(value.task) || value.senderDevice !== `agent:${value.task.origin_principal}`)
      throw new CloudAuthorityError(400, "invalid");
  }
  if (operation === "release" && (!UUID.test(String(value.leaseToken))
    || (Object.hasOwn(value, "reason") && !["deploy", "migration"].includes(String(value.reason)))))
    throw new CloudAuthorityError(400, "invalid");
  return value;
}

/** Pure shell seam; routes inject their already-introspected owner or controller identity. */
export function cloudExecutionAuthority(rpc: CloudRpc) {
  return {
    status: async (owner: string) => rpc("cloud_execution_status", { p_owner: owner }),
    disclosure: async (owner: string) => rpc("cloud_disclosure", { p_owner: owner }),
    stop: async (owner: string, input: unknown) => {
      if (!object(input) || !UUID.test(String(input.requestId)) || !UUID.test(String(input.agentPrincipal)) || !object(input.target)
        || input.target.kind !== "turn" || typeof input.target.roomId !== "string" || typeof input.target.eventId !== "string")
        throw new CloudAuthorityError(400, "invalid");
      return rpc("cloud_stop_request", { p_owner: owner, p_input: input });
    },
    enroll: async (owner: string, issuer: string, input: unknown) => {
      const body=enrollmentInput(input);
      return body.kind === "owner_reader"
        ? rpc("cloud_owner_reader_enrollment_create", { p_owner: owner, p_issuer: issuer, p_input: body })
        : rpc("cloud_enrollment_create", { p_owner: owner, p_input: body });
    },
    listEnrollments: async (owner: string) => rpc("cloud_enrollments_list", { p_owner: owner }),
    revokeEnrollment: async (owner: string, enrollment: string) => {
      if (!UUID.test(enrollment)) throw new CloudAuthorityError(400, "invalid");
      return rpc("cloud_enrollment_revoke", { p_owner: owner, p_enrollment: enrollment });
    },
    handoff: async (owner: string, enrollment: string, ownerDevice: string) => {
      if (!UUID.test(enrollment) || !device(ownerDevice)) throw new CloudAuthorityError(400, "invalid");
      return rpc("cloud_enrollment_handoff", { p_owner: owner, p_enrollment: enrollment, p_owner_device: ownerDevice });
    },
    assignments: async (controller: string, digest: string, after?: number) => {
      if (!UUID.test(controller) || !SHA256.test(digest) || (after !== undefined && (!Number.isSafeInteger(after) || after < 0))) throw new CloudAuthorityError(400, "invalid");
      return rpc("cloud_controller_assignments", { p_controller: controller, p_credential_digest: digest, p_after: after ?? null });
    },
    controllerMasBinding: async (controller: string, digest: string, executor: string) => {
      if (!UUID.test(controller) || !UUID.test(executor) || !SHA256.test(digest)) throw new CloudAuthorityError(400, "invalid");
      return rpc("cloud_controller_mas_binding", { p_controller: controller, p_credential_digest: digest, p_executor: executor });
    },
    sessionBegin: async (controller: string, digest: string, executor: string, operation: "create" | "rotate") => {
      if (!UUID.test(executor) || !SHA256.test(digest) || !["create", "rotate"].includes(operation)) throw new CloudAuthorityError(400, "invalid");
      return rpc("cloud_controller_session_begin", { p_controller: controller, p_credential_digest: digest, p_executor: executor, p_operation: operation });
    },
    sessionAbandon: async (controller: string, digest: string, executor: string, operation: string, session: string, expires: string) => {
      if (!UUID.test(executor) || !SHA256.test(digest) || !UUID.test(operation) || !/^[A-Za-z0-9]{1,255}$/.test(session)
        || !Number.isFinite(Date.parse(expires))) throw new CloudAuthorityError(400, "invalid");
      return rpc("cloud_controller_session_abandon", { p_controller: controller, p_credential_digest: digest, p_executor: executor,
        p_operation: operation, p_session: session, p_expires: expires });
    },
    trust: async (controller: string, executor: string, input: unknown) => {
      if (!UUID.test(executor) || !object(input) || !exactKeys(input,["report","crossSigned","backupReadable"])
        || !["trusted", "recovery_needed"].includes(String(input.report))
        || typeof input.crossSigned !== "boolean" || typeof input.backupReadable !== "boolean") throw new CloudAuthorityError(400, "invalid");
      // 0.20 (migration 0212): a cloud agent in plain rooms reports trusted with
      // false facts. SQL keeps the true/true rule for the owner reader only.
      return rpc("cloud_enrollment_trust", { p_controller: controller, p_executor: executor, p_input: input });
    },
    identity: async (controller: string, digest: string, executor: string) => {
      if (!UUID.test(executor) || !SHA256.test(digest)) throw new CloudAuthorityError(400, "invalid");
      return rpc("cloud_controller_identity", { p_controller: controller, p_credential_digest: digest, p_executor: executor });
    },
    operation: async (controller: string, digest: string, resource: "lease" | "invocations" | "trust" | "identity", executor: string, input: unknown) => {
      if (!UUID.test(controller) || !UUID.test(executor) || !SHA256.test(digest)) throw new CloudAuthorityError(400, "invalid");
      const body = resource === "identity" || resource === "trust" ? input : protocol3Input(input);
      const call = () => rpc("cloud_controller_operation", { p_controller: controller, p_credential_digest: digest, p_resource: resource, p_executor: executor, p_input: body });
      const denials = resource === "invocations" ? COMMITTED_DENIALS : NO_COMMITTED_DENIALS;
      if (resource !== "trust") return committedCloudResult(await call(), denials);
      let result: unknown;
      try { result = committedCloudResult(await call(), denials); } finally { console.info(cloudTrustLogLine(input, result)); }
      return result;
    },
    lease: async (controller: string, input: unknown) => committedCloudResult(await rpc("cloud_controller_lease", { p_controller: controller, p_input: protocol3Input(input) })),
    invocation: async (controller: string, input: unknown) => committedCloudResult(await rpc("cloud_controller_invocation", { p_controller: controller, p_input: protocol3Input(input) }), COMMITTED_DENIALS),
  };
}
