import { cloudFunding } from "./cloud-funding.ts";
import { CloudAuthorityError, cloudExecutionAuthority, enrollmentInput, taskFileGrantInput } from "./cloud-execution-authority.ts";
import { admitCloudStoreAgent } from "./cloud-store-admission.ts";
import type { StoreCloudOptions } from "./matrix-store.ts";
import { MatrixAuthorityError, type DomainIdentity, type MatrixCloudDomain, type Rpc, type MasAuthority } from "./matrix-authority.ts";
import { readerVerificationInput, readerVerificationResult } from "./cloud-reader-verification.ts";
import { workspaceGrantInput } from "./cloud-workspace-input.ts";
import { unavailableReasonOf } from "./matrix-503-log.ts";
import { HttpBodyTooLargeError, readBoundedBytes } from "./http-body.ts";
import { NO_STORE_JSON_HEADERS, UUID_RE as UUID, exactKeys, isPlainObject } from "./http-guards.ts";

export const cloudResponseHeaders = NO_STORE_JSON_HEADERS;
export function cloudReply(value: unknown, status = 200): Response {
  return new Response(JSON.stringify(value), {status, headers: cloudResponseHeaders});
}
/** `closedReasons` is for the cloud controller's routes (custody): a 503 that names no reason of its own
 * names one of the closed unavailable reasons (matrix-503-log.ts) instead of answering bare. The phone's
 * owner routes keep the bare 503 their contract (`spec/mobile-native-api/v1`) describes. */
export function cloudFailure(error: unknown, closedReasons = false): Response {
  const status = error instanceof CloudAuthorityError || error instanceof MatrixAuthorityError ? error.status : 503;
  // On the controller's routes the bare `unavailable` of the shared cloud helpers is not in the closed
  // vocabulary; it is the catch-all, so it is published as `internal` (a switched-off cloud says
  // `not_configured` itself). Other reasons a 503 carries (the cloud contract's) pass through unchanged.
  // A Matrix-domain reason (e.g. agent-home 409s) is published, except on a 503 the caller did not ask
  // to name: the phone's routes keep their bare `matrix_503` contract.
  const own = error instanceof CloudAuthorityError ? error.reason
    : error instanceof MatrixAuthorityError && (status !== 503 || closedReasons) ? error.reason : undefined;
  const reason = own !== undefined ? (closedReasons && status === 503 && own === "unavailable" ? "internal" : own)
    : closedReasons && status === 503 ? unavailableReasonOf(error) : undefined;
  const revision = error instanceof CloudAuthorityError && Number.isSafeInteger(error.revision) && Number(error.revision) >= 0
    ? error.revision : undefined;
  const policyDigest = error instanceof CloudAuthorityError && /^[a-f0-9]{64}$/u.test(error.policyDigest ?? "")
    ? error.policyDigest : undefined;
  // cloud-execution/1.11 (0268): a daily-cap refusal carries its own two facts beside the reason.
  // The body stays exactly `{reason, cap, spend}`; nothing else from the error is published, and
  // clients render the spec's state line rather than a balance or a meter.
  const dailyFacts = own === "daily_cap_exhausted" && error instanceof CloudAuthorityError
    && error.details && typeof error.details === "object" && !Array.isArray(error.details)
    && error.details.cap && typeof error.details.cap === "object" && !Array.isArray(error.details.cap)
    && error.details.spend && typeof error.details.spend === "object" && !Array.isArray(error.details.spend)
    ? { reason, cap: error.details.cap, spend: error.details.spend } : null;
  const refusalExtras = error instanceof MatrixAuthorityError && error.refusalDetails
    ? error.refusalDetails : undefined;
  const detailBody = dailyFacts ?? (reason ? { reason, ...(refusalExtras ?? {}) } : undefined);
  const response = cloudReply({error: `matrix_${status}`, ...(detailBody ? {details: detailBody} : {}),
    ...(revision !== undefined ? {revision} : {}), ...(policyDigest ? {policyDigest} : {})}, status);
  if (status === 503 && reason === "capacity_unavailable") response.headers.set("Retry-After", "5");
  if (error instanceof CloudAuthorityError && error.retryAfterSeconds !== undefined) {
    response.headers.set("Retry-After", String(error.retryAfterSeconds));
  }
  if (error instanceof MatrixAuthorityError && error.retryAfterSeconds !== undefined) {
    response.headers.set("Retry-After", String(error.retryAfterSeconds));
  }
  // A busy admission (cloud-execution/1.4, 0215) clears when the owner's other turn ends.
  if (status === 429 && reason === "busy") response.headers.set("Retry-After", "15");
  return response;
}
/** JSON media type, with at most a UTF-8 charset parameter (RFC 8259 §8.1: JSON is UTF-8). */
export function isJsonContentType(value: string | null): boolean {
  if (value === null) return false;
  const [type, ...params] = value.split(";").map((part) => part.trim().toLowerCase());
  if (type !== "application/json") return false;
  return params.every((param) => param === "charset=utf-8" || param === 'charset="utf-8"');
}
export async function cloudBody(request: Request, limit = 8192, tooLargeReason = "invalid"): Promise<Record<string, unknown>> {
  return (await cloudBodyMeasured(request, limit, tooLargeReason)).value;
}
/** The same bounded read, also reporting the body's size in bytes so a caller can hold one operation to a tighter bound than the read cap. */
export async function cloudBodyMeasured(request: Request, limit = 8192, tooLargeReason = "invalid"): Promise<{ value: Record<string, unknown>; size: number }> {
  if (!isJsonContentType(request.headers.get("content-type"))) throw new CloudAuthorityError(400,"invalid");
  try {
    const bytes = await readBoundedBytes(request, limit);
    const value = JSON.parse(bytes.toString("utf8"));
    if (!isPlainObject(value)) throw new CloudAuthorityError(400,"invalid");
    return { value, size: bytes.byteLength };
  } catch (error) {
    if (error instanceof HttpBodyTooLargeError) throw new CloudAuthorityError(400, tooLargeReason);
    if (error instanceof CloudAuthorityError) throw error;
    throw new CloudAuthorityError(400, "invalid");
  }
}
function exact(input: Record<string, unknown>, keys: string[]) {
  if (!exactKeys(input, keys)) throw new CloudAuthorityError(400, "invalid");
}
function fileStatus(value: unknown): {agents: Array<{agentPrincipal: string; available: boolean}>} {
  if (!value || typeof value !== "object" || Array.isArray(value) || Object.keys(value).sort().join(",") !== "agents"
    || !Array.isArray((value as {agents?: unknown}).agents)) throw new CloudAuthorityError(503,"unavailable");
  const agents = (value as {agents: unknown[]}).agents;
  if (agents.length > 50 || agents.some(agent => !agent || typeof agent !== "object" || Array.isArray(agent)
    || Object.keys(agent).sort().join(",") !== "agentPrincipal,available"
    || !UUID.test(String((agent as {agentPrincipal?: unknown}).agentPrincipal))
    || typeof (agent as {available?: unknown}).available !== "boolean")) throw new CloudAuthorityError(503,"unavailable");
  return {agents: agents as Array<{agentPrincipal: string; available: boolean}>};
}

const DRIVE_MAPPING_STATES: readonly unknown[] = ["provisioning","active","suspended","deleting","deleted"];

/** Drive admission is independent of cloud admission. `ownerAllowed` admits the cloud for an owner (every owner
 * while the cloud is enabled); `readerAllowed` is the narrower, owner-by-owner gate for the owner reader.
 * workspaces is the WS-5 broker client. */
export function matrixCloudDomain(rpc: Rpc, configuration: {enabled(): boolean; driveEnabled?(): boolean; driveServerUrl?: string | undefined; mas?(): MasAuthority; store?: StoreCloudOptions;
  ownerAllowed?(principal: string): boolean; readerAllowed?(principal: string): boolean; workspaces?(owner: DomainIdentity, input: Record<string, unknown>): Promise<unknown>}): MatrixCloudDomain {
  const funding = cloudFunding(rpc), execution = cloudExecutionAuthority(rpc);
  return async (owner: DomainIdentity, request, resource) => {
    try {
      const open = resource === "drive-account" ? configuration.driveEnabled?.() === true
        : configuration.enabled() && (!configuration.ownerAllowed || configuration.ownerAllowed(owner.principal));
      if (!open) throw new CloudAuthorityError(503,"unavailable");
      // The owner reader is not a cloud assistant: it stays behind its own owner-by-owner gate.
      const readerOpen = !configuration.readerAllowed || configuration.readerAllowed(owner.principal);
      let result: unknown;
      if (resource === "cloud-status" && request.method === "GET") {
        const [fundingStatus,executionStatus] = await Promise.all([
          rpc("cloud_status",{p_owner:owner.principal}),rpc("cloud_execution_status",{p_owner:owner.principal}),
        ]);
        if (!Array.isArray(executionStatus?.agents) || executionStatus?.scheduling?.available !== false)
          throw new CloudAuthorityError(503,"unavailable");
        result = {...fundingStatus,agents:executionStatus.agents,scheduling:executionStatus.scheduling};
      }
      else if (resource === "cloud-file-status" && request.method === "GET") result = fileStatus(await rpc("cloud_file_status",{p_owner:owner.principal}));
      else if (resource === "cloud-disclosure" && request.method === "GET") result = await rpc("cloud_disclosure",{p_owner:owner.principal});
      else if (resource === "cloud-enrollments" && request.method === "GET") result = await rpc("cloud_enrollments_list",{p_owner: owner.principal});
      else if (typeof resource === "object" && resource.action === "verification") {
        if (!readerOpen) throw new CloudAuthorityError(503,"unavailable");
        if (!UUID.test(resource.id) || new URL(request.url).search || !["GET","POST"].includes(request.method)) throw new CloudAuthorityError(400,"invalid");
        const provider=configuration.mas?.();
        if (!provider) throw new CloudAuthorityError(503,"unavailable");
        const status=await provider.userStatus({issuer:owner.issuer,masUser:owner.subject});
        if (status === "locked" || status === "deactivated") {
          await rpc("matrix_suspend_mas_participant",{p_owner:owner.principal,p_agent:null,p_issuer:owner.issuer,p_mas_user:owner.subject});
          throw new CloudAuthorityError(403);
        }
        if (status !== "active") throw new CloudAuthorityError(503,"unavailable");
        const input=request.method === "POST" ? readerVerificationInput(await cloudBody(request),true) : null;
        result=readerVerificationResult(await rpc("cloud_owner_reader_verification",{
          p_owner:owner.principal,p_enrollment:resource.id,p_input:input,
        }),true,input ? String(input.ownerDevice) : undefined);
      }
      else if (typeof resource === "object" && resource.action === "revoke" && request.method === "DELETE") {
        if (!UUID.test(resource.id)) throw new CloudAuthorityError(400,"invalid");
        const revoked = await rpc("cloud_enrollment_revoke",{p_owner: owner.principal,p_enrollment: resource.id});
        result = revoked;
        if (revoked?.enrollment?.state !== "revoked") {
          const provider = configuration.mas?.();
          if (!provider) throw new CloudAuthorityError(503,"unavailable");
          const binding = await rpc("cloud_enrollment_revocation_binding",{p_owner:owner.principal,p_enrollment:resource.id});
          if (typeof binding?.sessionId !== "string" || !/^[A-Za-z0-9]{1,255}$/.test(binding.sessionId))
            throw new CloudAuthorityError(503,"unavailable"); // An unknown create stays pending reconciliation.
          await provider.session("revoke",binding);
          result = await rpc("cloud_enrollment_revoked",{p_owner:owner.principal,p_enrollment:resource.id,p_session:binding.sessionId});
        }
      } else {
        const input = await cloudBody(request);
        if (request.method !== "POST") throw new CloudAuthorityError(400,"invalid");
        if (resource === "cloud-trial") result = await funding.decideTrial(owner,input);
        else if (resource === "cloud-funding") result = await funding.setWalletFunding(owner,input);
        else if (resource === "cloud-enrollments") {
          const parsed = enrollmentInput(input);
          if (parsed.kind === "owner_reader" && !readerOpen) throw new CloudAuthorityError(503,"unavailable");
          if (parsed.kind === "cloud") await admitCloudStoreAgent(owner, String(parsed.agentPrincipal), rpc, configuration.store);
          result = await execution.enroll(owner.principal,owner.issuer,parsed);
        }
        else if (resource === "cloud-file-grants") result = await rpc("cloud_file_grant_issue",{p_owner:owner.principal,p_input:taskFileGrantInput(input)});
        else if (resource === "cloud-workspaces") {
          if (!configuration.workspaces) throw new CloudAuthorityError(503,"unavailable");
          result = await configuration.workspaces(owner,workspaceGrantInput(input));
        }
        else if (typeof resource === "object" && resource.action === "handoff") {
          exact(input,["ownerDevice"]);
          result = await execution.handoff(owner.principal,resource.id,String(input.ownerDevice));
        } else if (resource === "cloud-stop") {
          exact(input,["requestId","agentPrincipal","target"]);
          const target = input.target as Record<string,unknown> | null;
          if (!UUID.test(String(input.requestId)) || !UUID.test(String(input.agentPrincipal)) || !target ||
              typeof target !== "object" || Array.isArray(target)) throw new CloudAuthorityError(400,"invalid");
          exact(target,["kind","roomId","eventId"]);
          if (target.kind !== "turn" || typeof target.roomId !== "string" || !/^!.+/.test(target.roomId)
            || typeof target.eventId !== "string" || !/^\$.+/.test(target.eventId)) throw new CloudAuthorityError(400,"invalid");
          result = await rpc("cloud_stop_request",{p_owner:owner.principal,p_input:input});
        } else if (resource === "drive-account") {
          exact(input,[]);
          const server = configuration.driveServerUrl ? new URL(configuration.driveServerUrl) : null;
          if (!server || server.protocol !== "https:" || server.origin + "/" !== server.href) throw new CloudAuthorityError(503,"unavailable");
          const mapping = await rpc("drive_mapping_provision_begin",{p_issuer: owner.issuer,p_subject: owner.subject});
          // The SQL's own states (0160 drive_mappings, spec/drive-identity mapping_state): a new
          // mapping is `provisioning` until the provisioner publishes it.
          if (!DRIVE_MAPPING_STATES.includes(mapping?.state)) throw new CloudAuthorityError(503,"unavailable");
          result = {state: mapping.state,serverUrl: server.origin};
        } else throw new CloudAuthorityError(400,"invalid");
      }
      return cloudReply(result);
    } catch (error) { return cloudFailure(error); }
  };
}
