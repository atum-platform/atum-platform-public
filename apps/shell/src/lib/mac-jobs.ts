import { createHash } from "node:crypto";
import {
  AgentHomeMacExecutorKeySchema, MAC_JOB_SIGNATURE_ACTIONS,
  MacJobFireEnvelopeSchema, MacJobOccurrenceEnvelopeSchema, MacJobGrantEnvelopeSchema,
  MacJobFireResponseSchema, MacJobOccurrenceResponseSchema, MacJobGrantResponseSchema,
  MacJobSnapshotEnvelopeSchema, MacJobSnapshotResponseSchema,
  MacJobRefusalSchema, type MacJobRefusal,
} from "@atum/protocol";
import { CloudAuthorityError } from "./cloud-execution-authority.ts";
import { MatrixAuthorityError, type DomainIdentity, type Rpc } from "./matrix-authority.ts";
import { cloudBody, cloudReply } from "./matrix-cloud-domain.ts";
import { verifyAgentHomeSignature } from "./matrix-agent-home.ts";

export interface MatrixMacJobResource {
  kind: "agent";
  id: string;
  action: keyof typeof MAC_JOB_SIGNATURE_ACTIONS;
}
export function macJobRpcError(error: { message?: string; details?: string | null }): MatrixAuthorityError {
  // Two closed details keep their meaning: 0215's `busy` is a wait (the cloud answers it 429), and a
  // duplicate dispatch is a conflict with the stored run, not an authority denial. No text escapes.
  if (error.message === "matrix_denied" && error.details === "busy") return new MatrixAuthorityError(429);
  if (error.message === "matrix_denied" && error.details === "already_dispatched") return new MatrixAuthorityError(409);
  const status = error.message === "matrix_invalid" ? 400 : error.message === "matrix_denied" ? 403
    : error.message === "matrix_not_found" ? 404 : error.message === "matrix_conflict" ? 409 : 503;
  return new MatrixAuthorityError(status);
}
export function macJobFailure(status: number): Response {
  const code = status === 400 ? "matrix_invalid" : status === 401 || status === 403 ? "denied"
    : status === 404 ? "not_found" : status === 409 ? "conflict" : status === 429 ? "busy" : "unavailable";
  return cloudReply({ profile: "atum.mac-job-fire/1", code } satisfies MacJobRefusal, status);
}
export function matrixMacJobs(rpc: Rpc, now: () => number = Date.now) {
  return async (owner: DomainIdentity, request: Request, resource: MatrixMacJobResource): Promise<Response> => {
    try {
      if (request.method !== "POST" || new URL(request.url).search
        || !/^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/u.test(resource.id)) return macJobFailure(400);
      const schema = resource.action === "job-snapshot" ? MacJobSnapshotEnvelopeSchema : resource.action === "job-fire" ? MacJobFireEnvelopeSchema
        : resource.action === "job-occurrence" ? MacJobOccurrenceEnvelopeSchema : MacJobGrantEnvelopeSchema;
      const parsed = schema.safeParse(await cloudBody(request, 262144));
      if (!parsed.success) return macJobFailure(400);
      const input = parsed.data;
      if (input.meta.issuedAt > now() || input.meta.expiresAt <= now()) return macJobFailure(401);
      const key = AgentHomeMacExecutorKeySchema.safeParse(await rpc("agent_home_mac_executor_key", {
        p_owner: owner.principal, p_device_service: input.meta.deviceServiceId, p_key_id: input.meta.signerKeyId,
      }));
      if (!key.success || key.data.status !== "active" || key.data.keyId !== input.meta.signerKeyId
        || key.data.deviceServiceId !== input.meta.deviceServiceId) return macJobFailure(403);
      if (!verifyAgentHomeSignature(MAC_JOB_SIGNATURE_ACTIONS[resource.action], input, key.data.publicKey)) {
        return macJobFailure(401);
      }
      // D1's durable nonce/command/sequence ledger is shared across Shell processes and routes.
      // Consume before effects. A lost response requires a fresh signed envelope; settlement itself is idempotent.
      const admitted = await rpc("matrix_agent_job_replay_admit", {
        p_owner: owner.principal, p_assistant: resource.id, p_device: key.data.deviceServiceId,
        p_signer_key_id: key.data.keyId, p_signature_valid: true,
        p_replay: { commandId: input.meta.commandId, sequence: input.meta.sequence,
          issuedAt: input.meta.issuedAt, expiresAt: input.meta.expiresAt, nonce: input.meta.nonce },
      });
      if (admitted !== "accepted") return macJobFailure(admitted === "replayed" ? 409 : 401);
      const body = "request" in input && "token" in input.request
        ? { ...input, request: { tokenDigest: createHash("sha256").update(input.request.token, "utf8").digest("hex") } }
        : input;
      const name = resource.action === "job-snapshot" ? "matrix_agent_job_snapshot" : resource.action === "job-fire" ? "matrix_agent_job_fire"
        : resource.action === "job-occurrence" ? "matrix_agent_job_occurrence" : "matrix_agent_job_model_grant_check";
      const raw = await rpc(name, { p_owner: owner.principal, p_assistant: resource.id,
        p_input: body, p_signer_key_id: key.data.keyId, p_signature_valid: true });
      const responseSchema = resource.action === "job-snapshot" ? MacJobSnapshotResponseSchema : resource.action === "job-fire" ? MacJobFireResponseSchema
        : resource.action === "job-occurrence" ? MacJobOccurrenceResponseSchema : MacJobGrantResponseSchema;
      const result = responseSchema.safeParse(raw);
      if (!result.success) {
        // D1 non-placement refusals are deliberately collapsed; never expose arbitrary DB text.
        if (raw && typeof raw === "object" && raw.profile === "atum.mac-job-fire/1" && typeof raw.code === "string") {
          return macJobFailure(403);
        }
        return macJobFailure(503);
      }
      if (MacJobRefusalSchema.safeParse(result.data).success) {
        const refusal = result.data as MacJobRefusal;
        return cloudReply(refusal, refusal.code === "lease_lost" || refusal.code === "conflict" ? 409
          : refusal.code === "matrix_invalid" ? 400 : refusal.code === "not_found" ? 404
            : refusal.code === "unavailable" ? 503 : refusal.code === "busy" ? 429 : 403);
      }
      if ("agentPrincipal" in result.data && result.data.agentPrincipal !== input.home.agentPrincipal) return macJobFailure(503);
      if ("operation" in result.data && "request" in input && "operation" in input.request
        && result.data.operation !== (input.request.operation === "claim" ? "claimed" : "completed")) return macJobFailure(503);
      return cloudReply(result.data);
    } catch (error) {
      // No raw body, token, signature, database message or exception detail is logged.
      return macJobFailure(error instanceof MatrixAuthorityError || error instanceof CloudAuthorityError ? error.status : 503);
    }
  };
}
