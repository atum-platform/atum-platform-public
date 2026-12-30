import { z } from "zod";
import {
  AgentHomeMacExecutorKeySchema,
  AgentSweepAnyClaimResponseSchema,
  AgentSweepAnyDispatchResponseSchema,
  AgentSweepAnyNativeExecutorEnvelopeSchema,
  AgentSweepAnyReleaseResponseSchema,
  AgentSweepAnySettlementResponseSchema,
  AgentSweepSettingSnapshotSchema,
  AgentSweepSettingWriteSchema,
  type AgentSweepAnyNativeExecutorEnvelope,
  type AgentSweepSettingSnapshot,
} from "@atum/protocol";
import { CloudAuthorityError } from "./cloud-execution-authority.ts";
import type { AgentSourceProjector } from "./cloud-controller-sources.ts";
import { cloudBody, cloudFailure, cloudReply } from "./matrix-cloud-domain.ts";
import { verifyAgentHomeSignature } from "./matrix-agent-home.ts";
import type { DomainIdentity, Rpc } from "./matrix-authority.ts";

const UUID = /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/u;
const MAX_SIGNED_MS = 7_200_000;
export const AGENT_SWEEP_SIGNATURE_ACTION = "BackgroundSweepExecutor";

/** The durable worker's verdict for one targeted publication claim. */
const PublicationWorkerResultSchema = z.object({
  claimed: z.number().int().min(0),
  published: z.number().int().min(0),
  refused: z.number().int().min(0),
  retryScheduled: z.number().int().min(0),
  completionPending: z.number().int().min(0),
}).passthrough();
const PublicationStateSchema = z.object({
  outboxId: z.string().regex(UUID),
  state: z.enum(["queued", "admitted", "sending", "published", "refused", "uncertain", "partial"]),
  eventId: z.string().nullable(),
  reason: z.string().nullable(),
}).strict();
const ActiveAgentRouteRowSchema = z.object({
  id: z.string().regex(UUID),
  principal: z.string().regex(UUID),
  status: z.literal("active"),
}).passthrough();
const ActiveAgentRouteRowsSchema = z.array(ActiveAgentRouteRowSchema);

export type MatrixAgentSweepResource = {
  kind: "agent";
  id: string;
  action: "background-sweep" | "background-sweep-executor";
};

const object = (value: unknown): value is Record<string, unknown> =>
  !!value && typeof value === "object" && !Array.isArray(value);

export function agentSweepSettingResult(value: unknown): AgentSweepSettingSnapshot {
  const parsed = AgentSweepSettingSnapshotSchema.safeParse(value);
  if (!parsed.success) throw new CloudAuthorityError(503, "store_unavailable");
  return parsed.data;
}

export function agentSweepExecutorResult(
  operation: "claim" | "dispatch" | "settle" | "release", value: unknown,
) {
  const parsed = operation === "claim" ? AgentSweepAnyClaimResponseSchema.safeParse(value)
    : operation === "dispatch" ? AgentSweepAnyDispatchResponseSchema.safeParse(value)
      : operation === "release" ? AgentSweepAnyReleaseResponseSchema.safeParse(value)
        : AgentSweepAnySettlementResponseSchema.safeParse(value);
  if (!parsed.success) throw new CloudAuthorityError(503, "store_unavailable");
  return parsed.data;
}

function signedTimeIsCurrent(envelope: AgentSweepAnyNativeExecutorEnvelope, now: number): boolean {
  return envelope.meta.issuedAt <= now && envelope.meta.expiresAt > now
    && envelope.meta.expiresAt <= envelope.meta.issuedAt + MAX_SIGNED_MS;
}

/**
 * The `/agents/{assistantId}/background-sweep/executor` route names an assistant
 * registry ID, while source projection and publication status are keyed by the
 * distinct agent principal. Resolve the active owner-scoped row once at this
 * seam; never treat a principal as an alternate route identifier.
 */
async function resolveSweepAgentPrincipal(
  rpc: Rpc,
  owner: DomainIdentity,
  assistantId: string,
): Promise<string> {
  const parsed = ActiveAgentRouteRowsSchema.safeParse(await rpc("matrix_agents_projection", {
    p_owner: owner.principal,
  }));
  if (!parsed.success) throw new CloudAuthorityError(503, "store_unavailable");
  const matches = parsed.data.filter(row => row.id === assistantId);
  if (matches.length === 0) throw new CloudAuthorityError(403);
  if (matches.length !== 1) throw new CloudAuthorityError(503, "store_unavailable");
  return matches[0]!.principal;
}

/** Owner switch and signed native executor route. Identity is always the MAS owner + path assistant. */
export function matrixAgentSweep(rpc: Rpc, options: {
  now?(): number;
  inlinePublish?(outboxId: string): Promise<unknown>;
  sources?: AgentSourceProjector;
} = {}) {
  const now = options.now ?? Date.now;
  return async (owner: DomainIdentity, request: Request, resource: MatrixAgentSweepResource): Promise<Response> => {
    try {
      if (!UUID.test(resource.id) || new URL(request.url).search) throw new CloudAuthorityError(400, "invalid");
      if (resource.action === "background-sweep") {
        if (request.method === "GET") {
          if (request.body !== null) throw new CloudAuthorityError(400, "invalid");
          return cloudReply(agentSweepSettingResult(await rpc("matrix_agent_sweep_setting_read", {
            p_owner: owner.principal,
            p_assistant: resource.id,
          })));
        }
        if (request.method !== "POST") throw new CloudAuthorityError(400, "invalid");
        const write = AgentSweepSettingWriteSchema.safeParse(await cloudBody(request, 4_096));
        if (!write.success) throw new CloudAuthorityError(400, "invalid");
        const raw = await rpc("matrix_agent_sweep_setting_mutate", {
          p_owner: owner.principal,
          p_assistant: resource.id,
          p_input: write.data,
        });
        if (object(raw) && raw._conflict === "revision" && Object.keys(raw).length === 2) {
          return cloudReply(agentSweepSettingResult(raw.current), 409);
        }
        return cloudReply(agentSweepSettingResult(raw));
      }

      if (request.method !== "POST") throw new CloudAuthorityError(400, "invalid");
      const parsed = AgentSweepAnyNativeExecutorEnvelopeSchema.safeParse(await cloudBody(request, 262_144));
      if (!parsed.success || parsed.data.meta.signer !== "mac_executor" || !signedTimeIsCurrent(parsed.data, now())) {
        throw new CloudAuthorityError(parsed.success ? 401 : 400, parsed.success ? "signature_expired" : "invalid");
      }
      const key = AgentHomeMacExecutorKeySchema.safeParse(await rpc("agent_home_mac_executor_key", {
        p_owner: owner.principal,
        p_device_service: parsed.data.meta.deviceServiceId,
        p_key_id: parsed.data.meta.signerKeyId,
      }));
      if (!key.success || key.data.status !== "active" || key.data.deviceServiceId !== parsed.data.meta.deviceServiceId
        || key.data.keyId !== parsed.data.meta.signerKeyId) throw new CloudAuthorityError(403, "stale_authority");
      if (!verifyAgentHomeSignature(AGENT_SWEEP_SIGNATURE_ACTION, parsed.data, key.data.publicKey)) {
        throw new CloudAuthorityError(401, "bad_signature");
      }
      let resolvedAgentPrincipal: string | undefined;
      const agentPrincipal = async (): Promise<string> => {
        resolvedAgentPrincipal ??= await resolveSweepAgentPrincipal(rpc, owner, resource.id);
        return resolvedAgentPrincipal;
      };
      const v2 = parsed.data.request.profile === "atum.agent-sweep/2"
        || parsed.data.request.profile === "atum.agent-sweep/2.1";
      if (v2 && !options.sources) throw new CloudAuthorityError(503, "not_configured");
      const projection = v2 ? await options.sources!(owner, await agentPrincipal(), {
        kind: "native",
        deviceServiceId: parsed.data.meta.deviceServiceId,
      }) : undefined;
      const result = await rpc(v2 ? "matrix_agent_sweep_executor_v2" : "matrix_agent_sweep_executor", {
        p_owner: owner.principal,
        p_assistant: resource.id,
        p_input: parsed.data,
        p_signer_key_id: key.data.keyId,
        p_signature_valid: true,
        ...(projection ? { p_admitted_sources: projection.admission } : {}),
        ...(projection ? { p_gate_revision: projection.gateRevision } : {}),
      });
      const validated = agentSweepExecutorResult(parsed.data.request.operation, result);
      if (parsed.data.request.operation === "settle" && "publication" in validated
        && validated.publication.state === "admitted"
        && options.inlinePublish) {
        // The SQL transaction has now released the held row. A transport failure returns 503 so
        // the caller replays the identical settlement and retries this same durable outbox.
        const outboxId = validated.publication.outboxId;
        let workerPublished = false;
        try {
          const worker = PublicationWorkerResultSchema.safeParse(await options.inlinePublish(outboxId));
          workerPublished = worker.success && worker.data.published > 0;
        } catch {
          throw new CloudAuthorityError(503, "publication_pending");
        }
        if (!workerPublished) {
          // A scheduled retry or an unconfirmed Matrix PUT is not "done". Answer retryably so the
          // caller keeps its local publication record; sweep-only cron recovery resumes the row.
          let status: z.infer<typeof PublicationStateSchema> | undefined;
          try {
            const parsedStatus = PublicationStateSchema.safeParse(await rpc("agent_home_publication_status", {
              p_owner: owner.principal,
              p_agent: await agentPrincipal(),
              p_outbox: outboxId,
            }));
            if (parsedStatus.success) status = parsedStatus.data;
          } catch {
            status = undefined;
          }
          if (!status || status.outboxId !== outboxId) {
            throw new CloudAuthorityError(503, "publication_pending");
          }
          // `refused`, `uncertain` and `partial` are terminal publication outcomes the platform
          // has already recorded against this settlement; only unresolved rows are retryable.
          if (status.state !== "published" && status.state !== "refused"
            && status.state !== "uncertain" && status.state !== "partial") {
            throw new CloudAuthorityError(503, "publication_pending");
          }
        }
      }
      return cloudReply(validated);
    } catch (error) {
      return cloudFailure(error, true);
    }
  };
}
