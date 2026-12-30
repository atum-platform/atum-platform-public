import { createPublicKey, verify } from "node:crypto";
import {
  AGENT_HOME_UNLEDGERED_PUBLICATION_MAX_PAYLOAD_BYTES,
  AgentHomeAuthorityFenceSchema,
  AgentHomeExecutorSignedMetaSchema,
  AgentHomeMacExecutorKeySchema,
  AgentHomePlacementMoveSchema,
  AgentHomePlacementRecordSchema,
  AgentHomeReadinessObservationSchema,
  AgentHomeReadinessReportSchema,
  MatrixHomePublicationEnqueueSchema,
  MatrixHomePublicationReceiptSchema,
  MatrixHomeUnledgeredPublicationEnqueueSchema,
  MatrixHomeUnledgeredPublicationReceiptSchema,
  canonicalJson,
} from "@atum/protocol";
import { z } from "zod";
import { CloudAuthorityError } from "./cloud-execution-authority.ts";
import { cloudBody, cloudFailure, cloudReply } from "./matrix-cloud-domain.ts";
import type { DomainIdentity, MatrixNativeTransport, Rpc } from "./matrix-authority.ts";
import type { AgentHomeArchive } from "./agent-home-archive.ts";
import {
  matrixAgentPlacementAuthority,
  type AgentHomeRateLimitClass,
  type AgentPlacementResource,
} from "./agent-placement-authority.ts";
import type { AgentHomePlatformSigner } from "./agent-home-platform-signing.ts";

export const AGENT_HOME_WIRE_HEADER = "Atum-Agent-Home-Wire";
export const AGENT_HOME_WIRE_VERSION = "2.1";
export const AGENT_HOME_UNLEDGERED_WIRE_VERSION = "2.3";
export const AGENT_HOME_PLACEMENT_WIRE_VERSION = "2.5";
const UUID = /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/iu;
const SIGNED_MESSAGE_MAX_MS = 7_200_000;

export type MatrixAgentHomeResource = {
  kind: "agent";
  id: string;
  action: "home" | "home-moves" | "home-drain" | "home-checkpoints" | "home-readiness" | "home-publications"
    | "home-key" | "home-checkpoint-archive" | "home-owner" | "home-owner-preflight"
    | "home-owner-moves" | "home-owner-progress" | "home-catalogs" | "home-catalog"
    | "home-owner-model-choice" | "home-owner-model-application" | "home-model-application"
    | "home-imports" | "home-import";
  generation?: number;
  moveId?: string;
  deviceServiceId?: string;
};

const uuid = z.string().regex(/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/u);
const positiveSafeInteger = z.number().int().positive().max(Number.MAX_SAFE_INTEGER);
const routeSignedMeta = AgentHomeExecutorSignedMetaSchema.superRefine((meta, context) => {
  if (meta.expiresAt <= meta.issuedAt || meta.expiresAt > meta.issuedAt + SIGNED_MESSAGE_MAX_MS) {
    context.addIssue({ code: "custom", path: ["expiresAt"], message: "signed message lifetime must be positive and at most two hours" });
  }
});

const MoveActionSchema = z.discriminatedUnion("operation", [
  z.object({
    operation: z.literal("request"),
    moveId: uuid,
    idempotencyKey: uuid,
    intent: z.literal("manual"),
    target: z.object({ kind: z.literal("mac"), deviceServiceId: uuid }).strict(),
    expectedHomeEpoch: positiveSafeInteger,
    expectedPlacementRevision: positiveSafeInteger,
  }).strict(),
  z.object({
    operation: z.literal("commit"), moveId: uuid, idempotencyKey: uuid,
    expectedHomeEpoch: positiveSafeInteger, expectedPlacementRevision: positiveSafeInteger,
  }).strict(),
  z.object({
    operation: z.literal("abort"), moveId: uuid, idempotencyKey: uuid,
    expectedHomeEpoch: positiveSafeInteger, expectedPlacementRevision: positiveSafeInteger,
    reason: z.enum(["drain_failed", "target_unavailable", "owner_cancelled", "sleep_budget_elapsed"]),
  }).strict(),
  z.object({
    operation: z.literal("supersede"), winningMoveId: uuid, supersededMoveId: uuid,
    expectedHomeEpoch: positiveSafeInteger, expectedPlacementRevision: positiveSafeInteger,
  }).strict(),
]);

const DrainAckSchema = z.object({
  meta: routeSignedMeta,
  moveId: uuid,
  fence: AgentHomeAuthorityFenceSchema,
  result: z.enum(["quiesced", "timed_out", "unreachable"]),
}).strict();

const CheckpointActionSchema = z.discriminatedUnion("operation", [
  z.object({
    operation: z.literal("reserve"), meta: routeSignedMeta,
    checkpointId: uuid, expectedPlacementRevision: positiveSafeInteger,
    fence: AgentHomeAuthorityFenceSchema,
  }).strict(),
  z.object({
    operation: z.literal("commit"), meta: routeSignedMeta,
    checkpointId: uuid, generation: positiveSafeInteger, parentGeneration: positiveSafeInteger,
    expectedHomeEpoch: positiveSafeInteger, expectedPlacementRevision: positiveSafeInteger,
    manifestSha256: z.string().regex(/^[a-f0-9]{64}$/u), uploadVerified: z.boolean(),
    fence: AgentHomeAuthorityFenceSchema,
  }).strict(),
]);

const KeyActionSchema = z.object({
  meta: routeSignedMeta,
  fence: AgentHomeAuthorityFenceSchema,
}).strict();

const ArchiveActionSchema = z.discriminatedUnion("operation", [
  z.object({
    operation: z.literal("begin"), meta: routeSignedMeta, fence: AgentHomeAuthorityFenceSchema,
    checkpointId: uuid, generation: positiveSafeInteger, byteSize: positiveSafeInteger.max(2_147_483_648),
  }).strict(),
  z.object({
    operation: z.literal("finalize"), meta: routeSignedMeta, fence: AgentHomeAuthorityFenceSchema,
    checkpointId: uuid, generation: positiveSafeInteger, byteSize: positiveSafeInteger.max(2_147_483_648),
    uploadToken: uuid, archiveSha256: z.string().regex(/^[a-f0-9]{64}$/u),
  }).strict(),
  z.object({
    operation: z.literal("download"), meta: routeSignedMeta, fence: AgentHomeAuthorityFenceSchema,
    generation: positiveSafeInteger,
  }).strict(),
]);

const sealBindingSchema = z.object({
  homeId: uuid,
  homeEpoch: positiveSafeInteger,
}).strict();

const PublicationEnvelopeSchema = z.union([
  z.object({
    publication: MatrixHomePublicationEnqueueSchema,
    eventType: z.enum(["m.room.message", "m.room.encrypted"]),
    payloadBase64: z.string().min(4).max(174_764).regex(/^[A-Za-z0-9+/]*={0,2}$/u),
    part: z.object({ index: z.number().int().min(0).max(1023), count: z.number().int().min(1).max(1024) })
      .strict().refine(value => value.index < value.count).optional(),
  }).strict(),
  z.object({
    publication: MatrixHomeUnledgeredPublicationEnqueueSchema,
    eventType: z.enum(["m.room.message", "m.room.encrypted"]),
    payloadBase64: z.string().min(4).max(174_764).regex(/^[A-Za-z0-9+/]*={0,2}$/u),
  }).strict(),
]);

const PublicationStatusSchema = z.object({
  outboxId: uuid,
  state: z.enum(["queued", "admitted", "sending", "published", "refused", "uncertain", "partial"]),
  eventId: z.string().regex(/^\$[!-~]+$/u).max(1024).nullable(),
  reason: z.enum(["stale_authority", "move_in_progress", "matrix_error", "effect_unknown"]).nullable(),
}).strict();

type SignedInput = { meta: z.infer<typeof AgentHomeExecutorSignedMetaSchema> };

/**
 * Stable signed bytes for the Mac executor routes. The signature field is omitted,
 * every remaining field is canonical JSON, and the action name prevents cross-route replay.
 */
export function agentHomeSignedBytes(action: string, input: SignedInput): Buffer {
  const unsigned = { ...input, meta: { ...input.meta } } as SignedInput;
  delete (unsigned.meta as Partial<SignedInput["meta"]>).signature;
  return Buffer.from(`atum.agent-home/2.1\0${action}\0${canonicalJson(unsigned)}`, "utf8");
}

export function verifyAgentHomeSignature(action: string, input: SignedInput, publicKey: string): boolean {
  try {
    const key = createPublicKey({ key: Buffer.from(publicKey, "base64url"), format: "der", type: "spki" });
    if (key.asymmetricKeyType !== "ec" || key.asymmetricKeyDetails?.namedCurve !== "prime256v1") return false;
    const signature = Buffer.from(input.meta.signature, "base64url");
    return signature.byteLength === 64
      && verify("sha256", agentHomeSignedBytes(action, input), { key, dsaEncoding: "ieee-p1363" }, signature);
  } catch {
    return false;
  }
}

function responseWithWire(value: unknown, status = 200): Response {
  const response = cloudReply(value, status);
  response.headers.set("Vary", AGENT_HOME_WIRE_HEADER);
  return response;
}

function failureWithWire(error: unknown): Response {
  const response = cloudFailure(error, true);
  response.headers.set("Vary", AGENT_HOME_WIRE_HEADER);
  return response;
}

function exactWire(request: Request): string {
  const version = request.headers.get(AGENT_HOME_WIRE_HEADER);
  if (version !== AGENT_HOME_WIRE_VERSION && version !== AGENT_HOME_UNLEDGERED_WIRE_VERSION
    && version !== AGENT_HOME_PLACEMENT_WIRE_VERSION) {
    throw new CloudAuthorityError(400, "invalid");
  }
  return version;
}

async function emptyBody(request: Request): Promise<void> {
  if ((await request.text()).length !== 0) throw new CloudAuthorityError(400, "invalid");
}

function placementResult(value: unknown, agent: string) {
  const parsed = AgentHomePlacementRecordSchema.safeParse(value);
  if (!parsed.success || parsed.data.agentPrincipal !== agent) throw new CloudAuthorityError(503, "binding_invalid");
  return parsed.data;
}

function moveResult(value: unknown, agent: string): unknown {
  if (!value || typeof value !== "object" || Array.isArray(value)) throw new CloudAuthorityError(503, "binding_invalid");
  const result = value as Record<string, unknown>;
  if ("move" in result && !AgentHomePlacementMoveSchema.safeParse(result.move).success) {
    throw new CloudAuthorityError(503, "binding_invalid");
  }
  if ("placement" in result) placementResult(result.placement, agent);
  if (typeof result.outcome !== "string") throw new CloudAuthorityError(503, "binding_invalid");
  return result;
}

function authorityResult(value: unknown): Record<string, unknown> {
  if (!value || typeof value !== "object" || Array.isArray(value)) throw new CloudAuthorityError(503, "binding_invalid");
  return value as Record<string, unknown>;
}

function publicationResult(value: unknown, unledgered: boolean, outboxId: string) {
  const result = unledgered
    ? MatrixHomeUnledgeredPublicationReceiptSchema.safeParse(value)
    : MatrixHomePublicationReceiptSchema.safeParse(value);
  if (!result.success || result.data.outboxId !== outboxId) throw new CloudAuthorityError(503, "binding_invalid");
  return result.data;
}

export function matrixAgentHome(rpc: Rpc, options: {
  now?(): number;
  publicationEnabled?(): boolean;
  archive?: AgentHomeArchive;
  inlinePublish?(outboxId: string): Promise<unknown>;
  platformSigner?: AgentHomePlatformSigner | null;
  rateLimit?(owner: DomainIdentity, kind: AgentHomeRateLimitClass): Promise<{
    allowed: boolean;
    retryAfterSeconds: number;
  }>;
} = {}) {
  const now = options.now ?? Date.now;
  const placementV25 = matrixAgentPlacementAuthority(rpc, {
    now,
    ...(options.platformSigner !== undefined ? { signer: options.platformSigner } : {}),
    ...(options.rateLimit !== undefined ? { rateLimit: options.rateLimit } : {}),
  });

  async function verified(
    owner: DomainIdentity,
    agent: string,
    action: string,
    input: SignedInput & { meta: z.infer<typeof AgentHomeExecutorSignedMetaSchema> },
  ): Promise<{ signerKeyId: string; replay: { commandId: string; sequence: number; issuedAt: number; expiresAt: number; nonce: string } }> {
    const current = now();
    if (input.meta.issuedAt > current || input.meta.expiresAt <= current
      || input.meta.expiresAt > input.meta.issuedAt + SIGNED_MESSAGE_MAX_MS) {
      throw new CloudAuthorityError(401, "signature_expired");
    }
    const placement = placementResult(await rpc("matrix_agent_home_read", {
      p_owner: owner.principal, p_agent: agent,
    }), agent);
    if (placement.location.kind !== "mac" || placement.location.deviceServiceId !== input.meta.deviceServiceId) {
      throw new CloudAuthorityError(403, "wrong_signer_location");
    }
    const keyValue = await rpc("agent_home_mac_executor_key", {
      p_owner: owner.principal,
      p_device_service: input.meta.deviceServiceId,
      p_key_id: input.meta.signerKeyId,
    });
    const key = AgentHomeMacExecutorKeySchema.safeParse(keyValue);
    if (!key.success || key.data.status !== "active" || key.data.keyId !== input.meta.signerKeyId
      || key.data.deviceServiceId !== input.meta.deviceServiceId) {
      throw new CloudAuthorityError(403, "unpinned_signer_key");
    }
    if (!verifyAgentHomeSignature(action, input, key.data.publicKey)) {
      throw new CloudAuthorityError(400, "bad_signature");
    }
    return { signerKeyId: key.data.keyId, replay: {
      commandId: input.meta.commandId,
      sequence: input.meta.sequence,
      issuedAt: input.meta.issuedAt,
      expiresAt: input.meta.expiresAt,
      nonce: input.meta.nonce,
    } };
  }

  async function verifiedArchiveRoute(
    owner: DomainIdentity,
    agent: string,
    action: string,
    input: SignedInput & { meta: z.infer<typeof AgentHomeExecutorSignedMetaSchema>; fence: z.infer<typeof AgentHomeAuthorityFenceSchema> },
  ): Promise<{ homeId: string; deviceServiceId: string }> {
    const current = now();
    if (input.meta.issuedAt > current || input.meta.expiresAt <= current
      || input.meta.expiresAt > input.meta.issuedAt + SIGNED_MESSAGE_MAX_MS) {
      throw new CloudAuthorityError(401, "signature_expired");
    }
    const keyValue = await rpc("agent_home_mac_executor_key", {
      p_owner: owner.principal,
      p_device_service: input.meta.deviceServiceId,
      p_key_id: input.meta.signerKeyId,
    });
    const key = AgentHomeMacExecutorKeySchema.safeParse(keyValue);
    if (!key.success || key.data.status !== "active" || key.data.keyId !== input.meta.signerKeyId
      || key.data.deviceServiceId !== input.meta.deviceServiceId) {
      throw new CloudAuthorityError(403, "unpinned_signer_key");
    }
    if (!verifyAgentHomeSignature(action, input, key.data.publicKey)) {
      throw new CloudAuthorityError(400, "bad_signature");
    }
    const binding = sealBindingSchema.safeParse(await rpc("agent_home_seal_binding", {
      p_owner: owner.principal,
      p_agent: agent,
      p_input: {
        fence: input.fence,
        deviceServiceId: input.meta.deviceServiceId,
        replay: {
          commandId: input.meta.commandId,
          sequence: input.meta.sequence,
          issuedAt: input.meta.issuedAt,
          expiresAt: input.meta.expiresAt,
          nonce: input.meta.nonce,
        },
        signerKeyId: key.data.keyId,
        signatureValid: true,
      },
    }));
    if (!binding.success || binding.data.homeId !== input.fence.homeId
      || binding.data.homeEpoch !== input.fence.homeEpoch) {
      throw new CloudAuthorityError(403, "wrong_signer_location");
    }
    return { homeId: binding.data.homeId, deviceServiceId: input.meta.deviceServiceId };
  }

  return async (owner: DomainIdentity, request: Request, resource: MatrixAgentHomeResource,
    transport: MatrixNativeTransport = "desktop"): Promise<Response> => {
    try {
      const wireVersion = exactWire(request);
      if (request.headers.has("cookie") || request.headers.has("x-atum-principal")
        || new URL(request.url).search || !UUID.test(resource.id)) {
        throw new CloudAuthorityError(400, "invalid");
      }
      const agent = resource.id.toLowerCase();
      if (["home-owner", "home-owner-preflight", "home-owner-moves", "home-owner-progress",
        "home-catalogs", "home-catalog", "home-owner-model-choice", "home-owner-model-application",
        "home-model-application", "home-imports", "home-import"].includes(resource.action)) {
        if (wireVersion !== AGENT_HOME_PLACEMENT_WIRE_VERSION) throw new CloudAuthorityError(400, "invalid");
        return placementV25(owner, request, resource as AgentPlacementResource, transport);
      }
      if (resource.action === "home-key") {
        if (request.method !== "POST") throw new CloudAuthorityError(400, "invalid");
        if (!options.archive) throw new CloudAuthorityError(503, "not_configured");
        const parsed = KeyActionSchema.safeParse(await cloudBody(request, 16_384));
        if (!parsed.success) throw new CloudAuthorityError(400, "invalid");
        const proof = await verifiedArchiveRoute(owner, agent, "HomeKeyRead", parsed.data);
        return responseWithWire(await options.archive.key(owner.principal, agent, proof.homeId));
      }
      if (resource.action === "home-checkpoint-archive") {
        if (!options.archive || !Number.isSafeInteger(resource.generation) || Number(resource.generation) < 1) {
          throw new CloudAuthorityError(400, "invalid");
        }
        if (request.method !== "POST") throw new CloudAuthorityError(400, "invalid");
        const parsed = ArchiveActionSchema.safeParse(await cloudBody(request, 16_384));
        if (!parsed.success || parsed.data.generation !== resource.generation) {
          throw new CloudAuthorityError(400, "invalid");
        }
        const action = { begin: "CheckpointArchiveBegin", finalize: "CheckpointArchiveFinalize",
          download: "CheckpointArchiveDownload" }[parsed.data.operation];
        const proof = await verifiedArchiveRoute(owner, agent, action, parsed.data);
        if (parsed.data.operation === "begin") {
          return responseWithWire(await options.archive.begin(owner.principal, agent, proof.deviceServiceId,
            resource.generation!, { checkpointId: parsed.data.checkpointId, byteSize: parsed.data.byteSize }));
        }
        if (parsed.data.operation === "finalize") {
          return responseWithWire(await options.archive.finalize(owner.principal, agent, proof.deviceServiceId,
            resource.generation!, { checkpointId: parsed.data.checkpointId, byteSize: parsed.data.byteSize,
              uploadToken: parsed.data.uploadToken, archiveSha256: parsed.data.archiveSha256 }));
        }
        return responseWithWire(await options.archive.download(owner.principal, agent, proof.deviceServiceId,
          resource.generation!));
      }
      if (resource.action === "home") {
        if (request.method !== "GET") throw new CloudAuthorityError(400, "invalid");
        await emptyBody(request);
        const result = placementResult(await rpc("matrix_agent_home_read", {
          p_owner: owner.principal, p_agent: agent,
        }), agent);
        return responseWithWire(result);
      }
      if (request.method !== "POST") throw new CloudAuthorityError(400, "invalid");
      const body = await cloudBody(request, resource.action === "home-publications" ? 196_608 : 16_384);
      if (resource.action === "home-moves") {
        const parsed = MoveActionSchema.safeParse(body);
        if (!parsed.success) throw new CloudAuthorityError(400, "invalid");
        const { operation, ...input } = parsed.data;
        const rpcName = {
          request: "agent_home_move_request",
          commit: "agent_home_move_commit",
          abort: "agent_home_move_abort",
          supersede: "agent_home_move_supersede",
        }[operation];
        const result = moveResult(await rpc(rpcName, {
          p_owner: owner.principal, p_agent: agent, p_input: input,
        }), agent);
        return responseWithWire(result);
      }
      if (resource.action === "home-drain") {
        const parsed = DrainAckSchema.safeParse(body);
        if (!parsed.success) throw new CloudAuthorityError(400, "invalid");
        const proof = await verified(owner, agent, "DrainAck", parsed.data);
        const { meta: _meta, ...input } = parsed.data;
        const result = authorityResult(await rpc("agent_home_move_drain_ack", {
          p_owner: owner.principal, p_agent: agent,
          p_input: { ...input, replay: proof.replay, signerKeyId: proof.signerKeyId, signatureValid: true },
        }));
        return responseWithWire(result, result.outcome === "refused" ? 403 : 200);
      }
      if (resource.action === "home-checkpoints") {
        const parsed = CheckpointActionSchema.safeParse(body);
        if (!parsed.success) throw new CloudAuthorityError(400, "invalid");
        const proof = await verified(owner, agent,
          parsed.data.operation === "reserve" ? "CheckpointReserve" : "CheckpointCommit", parsed.data);
        const { operation, meta: _meta, ...input } = parsed.data;
        const result = authorityResult(await rpc(operation === "reserve"
          ? "agent_home_checkpoint_reserve" : "agent_home_checkpoint_commit", {
          p_owner: owner.principal, p_agent: agent,
          p_input: { ...input, replay: proof.replay, signerKeyId: proof.signerKeyId, signatureValid: true },
        }));
        return responseWithWire(result, result.outcome === "refused" ? 403 : 200);
      }
      if (resource.action === "home-readiness") {
        const parsed = AgentHomeReadinessReportSchema.safeParse(body);
        if (!parsed.success) throw new CloudAuthorityError(400, "invalid");
        const proof = await verified(owner, agent, "ReadinessReport", parsed.data);
        const { meta: _meta, ...input } = parsed.data;
        const value = await rpc("agent_home_readiness_report", {
          p_owner: owner.principal, p_agent: agent,
          p_input: { ...input, replay: proof.replay, signerKeyId: proof.signerKeyId, signatureValid: true },
        });
        if ((value as { outcome?: unknown })?.outcome === "refused") return responseWithWire(value, 403);
        const result = AgentHomeReadinessObservationSchema.safeParse(value);
        if (!result.success || result.data.agentPrincipal !== agent) throw new CloudAuthorityError(503, "binding_invalid");
        return responseWithWire(result.data);
      }
      if (resource.action === "home-publications") {
        const parsed = PublicationEnvelopeSchema.safeParse(body);
        if (!parsed.success) throw new CloudAuthorityError(400, "invalid");
        const unledgered = "publicationKind" in parsed.data.publication;
        if (unledgered && wireVersion !== AGENT_HOME_UNLEDGERED_WIRE_VERSION) {
          throw new CloudAuthorityError(400, "invalid");
        }
        let payload: unknown;
        let payloadBytes: Buffer;
        try {
          payloadBytes = Buffer.from(parsed.data.payloadBase64, "base64");
          if (payloadBytes.byteLength < 2 || payloadBytes.byteLength > AGENT_HOME_UNLEDGERED_PUBLICATION_MAX_PAYLOAD_BYTES) {
            throw new Error("payload_size");
          }
          payload = JSON.parse(payloadBytes.toString("utf8"));
        } catch {
          throw new CloudAuthorityError(400, "invalid");
        }
        if (!payload || typeof payload !== "object" || Array.isArray(payload)) {
          throw new CloudAuthorityError(400, "invalid");
        }
        if ("payloadBytes" in parsed.data.publication
          && payloadBytes.byteLength !== parsed.data.publication.payloadBytes) {
          throw new CloudAuthorityError(400, "invalid");
        }
        const proof = await verified(owner, agent, "MatrixPublicationEnqueue", parsed.data.publication);
        if (options.publicationEnabled?.() === false) {
          let sweepStagingAllowed = false;
          if (!("publicationKind" in parsed.data.publication)) {
            const operation = parsed.data.publication.fence.operation;
            sweepStagingAllowed = operation.kind === "job"
              && await rpc("agent_sweep_native_publication_stage_allowed", {
                p_owner: owner.principal,
                p_agent: agent,
                p_occurrence: operation.id,
              }) === true;
          }
          if (!sweepStagingAllowed) throw new CloudAuthorityError(503, "publication_disabled");
        }
        const { meta: _meta, ...input } = parsed.data.publication;
        const value = unledgered
          ? await rpc("agent_home_unledgered_publication_enqueue", {
            p_owner: owner.principal,
            p_agent: agent,
            p_input: { ...input, replay: proof.replay },
            p_signer_key_id: proof.signerKeyId,
            p_signature_valid: true,
            p_event_type: parsed.data.eventType,
            p_payload_base64: parsed.data.payloadBase64,
          })
          : await rpc("agent_home_publication_enqueue", {
            p_owner: owner.principal,
            p_agent: agent,
            p_input: { ...input, replay: proof.replay },
            p_signer_key_id: proof.signerKeyId,
            p_signature_valid: true,
            p_event_type: parsed.data.eventType,
            p_payload_base64: parsed.data.payloadBase64,
            p_part_index: "part" in parsed.data ? parsed.data.part?.index ?? 0 : 0,
            p_part_count: "part" in parsed.data ? parsed.data.part?.count ?? 1 : 1,
          });
        if ((value as { outcome?: unknown })?.outcome === "refused") {
          return responseWithWire(value, 403);
        }
        let result = publicationResult(value, unledgered, parsed.data.publication.outboxId);
        if (["queued", "admitted", "sending"].includes(result.state) && options.inlinePublish) {
          try {
            await options.inlinePublish(result.outboxId);
            const status = PublicationStatusSchema.safeParse(await rpc("agent_home_publication_status", {
              p_owner: owner.principal,
              p_agent: agent,
              p_outbox: result.outboxId,
            }));
            if (status.success && status.data.outboxId === result.outboxId) {
              result = publicationResult({
                ...result,
                state: status.data.state === "partial" ? "refused" : status.data.state,
                eventId: status.data.eventId,
                reason: status.data.reason,
              }, unledgered, result.outboxId);
            }
          } catch {
            // The durable outbox owns the accepted bytes. Cron or a later retry resumes the same txnId.
          }
        }
        return responseWithWire(result, result.state === "refused" ? 403 : 200);
      }
      throw new CloudAuthorityError(400, "invalid");
    } catch (error) {
      return failureWithWire(error);
    }
  };
}
