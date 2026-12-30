import { createHash, createPublicKey, randomUUID, verify } from "node:crypto";

import {
  AGENT_HOME_PLACEMENT_CONNECTION_PREVIOUS_PROFILE,
  AGENT_HOME_PLACEMENT_CONNECTION_PROFILE,
  AgentHomeOwnerModelChoiceReceiptSchema,
  AgentHomeOwnerModelChoiceRefusalSchema,
  AgentHomeOwnerModelChoiceWriteSchema,
  AgentHomeOwnerMoveCancelSchema,
  AgentHomeOwnerMovePreflightSchema,
  AgentHomeOwnerMoveProgressSchema,
  AgentHomeOwnerMoveRefusalSchema,
  AgentHomeOwnerMoveRequestSchema,
  AgentHomeOwnerPlacementSnapshotSchema,
  AgentHomeOwnerPreflightRequestSchema,
  AgentHomeArchiveImportReceiptSchema,
  AgentHomePortableArchiveImportSchema,
  AgentHomeMacExecutorKeySchema,
  HomeModelApplicationReportSchema,
  MacConnectionCatalogIngestSchema,
  MacConnectionCatalogReceiptSchema,
  MacConnectionCatalogSchema,
  ModelApplicationProjectionSchema,
  type AgentHomeOwnerWriteMeta,
  canonicalJson,
} from "@atum/protocol";
import { z } from "zod";

import {
  agentHomeV24SignedBytes,
  type AgentHomePlatformSigner,
} from "./agent-home-platform-signing.ts";
import { CloudAuthorityError } from "./cloud-execution-authority.ts";
import { cloudBody, cloudFailure, cloudReply } from "./matrix-cloud-domain.ts";
import { MatrixAuthorityError, type DomainIdentity, type MatrixNativeTransport, type Rpc } from "./matrix-authority.ts";

const UUID = /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/u;
const PROFILE = AGENT_HOME_PLACEMENT_CONNECTION_PROFILE;
const MAX_SIGNED_MESSAGE_MS = 7_200_000;
const MAX_CATALOG_BODY_BYTES = 4 * 1_024 * 1_024;
const FallbackDestinationSchema = z.discriminatedUnion("kind", [
  z.object({ kind: z.literal("cloud"), enabled: z.boolean() }).strict(),
  z.object({ kind: z.literal("mac"), deviceServiceId: z.string().regex(UUID), enabled: z.boolean() }).strict(),
]);
const FallbackOrderInputSchema = z.object({
  operation: z.literal("fallback_order"), requestId: z.string().regex(UUID),
  idempotencyKey: z.string().regex(UUID), expectedPolicyRevision: z.number().int().positive(),
  fallbackOrder: z.array(FallbackDestinationSchema).min(1).max(65),
}).strict();
const FallbackOrderResultSchema = z.union([
  z.object({ outcome: z.enum(["applied", "replay"]), policyRevision: z.number().int().positive(),
    fallbackOrder: z.array(FallbackDestinationSchema).min(1).max(65) }).strict(),
  z.object({ outcome: z.literal("refused"),
    reason: z.enum(["stale_policy", "unknown_destination", "idempotency_conflict"]) }).strict(),
]);
const StoredImportResultSchema = z.object({
  payload: z.record(z.string(), z.unknown()),
  signing: z.object({ requestId: z.string().regex(UUID), commandId: z.string().regex(UUID),
    sequence: z.number().int().positive(), issuedAt: z.number().int().nonnegative(),
    expiresAt: z.number().int().nonnegative(), nonce: z.string().regex(/^[A-Za-z0-9_-]{43}$/u) }).strict(),
}).strict();

export type AgentPlacementResource =
  | { kind: "agent"; id: string; action: "home-owner" }
  | { kind: "agent"; id: string; action: "home-owner-preflight" }
  | { kind: "agent"; id: string; action: "home-owner-moves" }
  | { kind: "agent"; id: string; action: "home-owner-progress"; moveId: string }
  | { kind: "agent"; id: string; action: "home-catalogs" }
  | { kind: "agent"; id: string; action: "home-catalog"; deviceServiceId: string }
  | { kind: "agent"; id: string; action: "home-owner-model-choice" }
  | { kind: "agent"; id: string; action: "home-owner-model-application" }
  | { kind: "agent"; id: string; action: "home-model-application" }
  | { kind: "agent"; id: string; action: "home-imports" }
  | { kind: "agent"; id: string; action: "home-import"; moveId: string };

export type AgentHomeRateLimitClass = "read" | "mutation" | "catalog";
export type AgentHomeOwnerMessage = "owner.home.move.preflight-request" | "owner.home.move.request"
  | "owner.home.move.cancel" | "owner.home.model-choice.write";

interface PlatformResult extends Record<string, unknown> {
  _platformSequence: number;
  _kind?: string;
}

const OwnerDeviceServicesSchema = z.object({
  deviceServices: z.array(z.object({
    deviceServiceId: z.string().regex(UUID),
    identityKeyId: z.string().regex(/^[A-Za-z0-9_-]{43}$/u),
    state: z.enum(["active", "revoked"]),
  }).passthrough()).max(64),
}).passthrough();

function resultObject(value: unknown): PlatformResult {
  if (!value || typeof value !== "object" || Array.isArray(value)) {
    throw new CloudAuthorityError(503, "binding_invalid");
  }
  const result = value as PlatformResult;
  if (!Number.isSafeInteger(result._platformSequence) || result._platformSequence < 1) {
    throw new CloudAuthorityError(503, "binding_invalid");
  }
  return result;
}

function publicPayload(value: PlatformResult): Record<string, unknown> {
  const { _platformSequence: _sequence, _kind, ...payload } = value;
  return payload;
}

function currentProfilePayload(value: unknown): Record<string, unknown> {
  if (!value || typeof value !== "object" || Array.isArray(value)) {
    throw new CloudAuthorityError(503, "binding_invalid");
  }
  const payload = structuredClone(value) as Record<string, unknown>;
  if (payload.profile === AGENT_HOME_PLACEMENT_CONNECTION_PREVIOUS_PROFILE) payload.profile = PROFILE;
  const capability = payload.moveCapability;
  if (capability && typeof capability === "object" && !Array.isArray(capability)) {
    const current = capability as Record<string, unknown>;
    if (current.profile === AGENT_HOME_PLACEMENT_CONNECTION_PREVIOUS_PROFILE) current.profile = PROFILE;
  }
  return payload;
}

function response(value: unknown, status = 200): Response {
  const reply = cloudReply(value, status);
  reply.headers.set("Atum-Agent-Home-Wire", PROFILE);
  reply.headers.set("Vary", "Atum-Agent-Home-Wire");
  return reply;
}

function failure(error: unknown): Response {
  const reply = cloudFailure(error, true);
  reply.headers.set("Atum-Agent-Home-Wire", PROFILE);
  reply.headers.set("Vary", "Atum-Agent-Home-Wire");
  return reply;
}

function ownerSurface(transport: MatrixNativeTransport): "phone" | "desktop" {
  return transport === "ios" ? "phone" : "desktop";
}

async function assertOwnerEnvelope(
  owner: DomainIdentity,
  message: AgentHomeOwnerMessage,
  value: { meta: AgentHomeOwnerWriteMeta },
  transport: MatrixNativeTransport,
  now: number,
  rpc: Rpc,
): Promise<"bearer" | "signed"> {
  const surface = ownerSurface(transport);
  if (value.meta.surface !== surface || value.meta.authenticatedChannel !== surface) {
    throw new CloudAuthorityError(403, "surface_mismatch");
  }
  const meta = value.meta;
  if (!("signature" in meta)) return "bearer";
  if (meta.issuedAt > now || meta.expiresAt <= now
    || meta.expiresAt > meta.issuedAt + MAX_SIGNED_MESSAGE_MS) {
    throw new CloudAuthorityError(401, "signature_expired");
  }
  let servicesValue: unknown;
  try { servicesValue = await rpc("device_services_list", { p_owner: owner.principal }); }
  catch { throw new CloudAuthorityError(503, "store_unavailable"); }
  const services = OwnerDeviceServicesSchema.safeParse(servicesValue);
  if (!services.success) throw new CloudAuthorityError(503, "binding_invalid");
  const matches = services.data.deviceServices.filter(device => device.state === "active"
    && device.identityKeyId === meta.signerKeyId);
  if (matches.length !== 1) throw new CloudAuthorityError(403, "bad_signature");
  let keyValue: unknown;
  try {
    keyValue = await rpc("agent_home_mac_executor_key", {
      p_owner: owner.principal,
      p_device_service: matches[0]!.deviceServiceId,
      p_key_id: meta.signerKeyId,
    });
  } catch { throw new CloudAuthorityError(503, "store_unavailable"); }
  if (keyValue === null) throw new CloudAuthorityError(403, "bad_signature");
  const key = AgentHomeMacExecutorKeySchema.safeParse(keyValue);
  if (!key.success) throw new CloudAuthorityError(503, "binding_invalid");
  if (key.data.status !== "active" || key.data.deviceServiceId !== matches[0]!.deviceServiceId
    || key.data.keyId !== meta.signerKeyId
    || !p256SignatureValid(key.data.publicKey,
      agentHomeV24SignedBytes(message, value as unknown as Record<string, unknown>), meta.signature)) {
    throw new CloudAuthorityError(403, "bad_signature");
  }
  return "signed";
}

async function admitOwnerBearerReplay(
  rpc: Rpc,
  owner: DomainIdentity,
  agent: string,
  message: AgentHomeOwnerMessage,
  value: { meta: AgentHomeOwnerWriteMeta },
): Promise<void> {
  const replay = await rpc("agent_home_owner_bearer_replay_admit", {
    p_owner: owner.principal,
    p_agent: agent,
    p_message: message,
    p_request: value.meta.requestId,
    p_input: value,
  });
  if (replay !== "accepted" && replay !== "replay") {
    throw new CloudAuthorityError(503, "binding_invalid");
  }
}

function p256SignatureValid(publicKey: string, bytes: Uint8Array, signature: string): boolean {
  try {
    const key = createPublicKey({ key: Buffer.from(publicKey, "base64url"), format: "der", type: "spki" });
    const raw = Buffer.from(signature, "base64url");
    return key.asymmetricKeyType === "ec" && key.asymmetricKeyDetails?.namedCurve === "prime256v1"
      && raw.byteLength === 64 && verify("sha256", bytes, { key, dsaEncoding: "ieee-p1363" }, raw);
  } catch {
    return false;
  }
}

function requestIdOf(input: { meta: { requestId: string } }): string {
  return input.meta.requestId;
}

function signed<T>(
  signer: AgentHomePlatformSigner | null | undefined,
  message: string,
  schema: z.ZodType<T>,
  raw: unknown,
  requestId: string,
  metaPath: "top" | "common" = "top",
): T {
  if (!signer) throw new CloudAuthorityError(503, "not_configured");
  const result = resultObject(raw);
  const envelope = signer.sign(message, currentProfilePayload(publicPayload(result)), {
    requestId,
    sequence: result._platformSequence,
    metaPath,
  });
  const parsed = schema.safeParse(envelope);
  if (!parsed.success) throw new CloudAuthorityError(503, "binding_invalid");
  return parsed.data;
}

function signStoredImport(signer: AgentHomePlatformSigner | null | undefined, raw: unknown) {
  if (!signer) throw new CloudAuthorityError(503, "not_configured");
  const stored = StoredImportResultSchema.safeParse(raw);
  if (!stored.success) throw new CloudAuthorityError(503, "binding_invalid");
  const { requestId, sequence, ...replaySeed } = stored.data.signing;
  const message = signer.sign("home.archive.import", stored.data.payload, { requestId, sequence, replaySeed });
  const parsed = AgentHomePortableArchiveImportSchema.safeParse(message);
  if (!parsed.success) throw new CloudAuthorityError(503, "binding_invalid");
  return parsed.data;
}

async function emptyBody(request: Request): Promise<void> {
  if ((await request.text()).length !== 0) throw new CloudAuthorityError(400, "invalid");
}

export function matrixAgentPlacementAuthority(rpc: Rpc, options: {
  now?(): number;
  signer?: AgentHomePlatformSigner | null;
  rateLimit?(owner: DomainIdentity, kind: AgentHomeRateLimitClass): Promise<{
    allowed: boolean;
    retryAfterSeconds: number;
  }>;
} = {}) {
  const now = options.now ?? Date.now;

  async function limited(owner: DomainIdentity, kind: AgentHomeRateLimitClass): Promise<void> {
    if (!options.rateLimit) return;
    let verdict: { allowed: boolean; retryAfterSeconds: number };
    try {
      verdict = await options.rateLimit(owner, kind);
    } catch {
      throw new CloudAuthorityError(503, "store_unavailable");
    }
    if (!verdict.allowed) {
      throw new MatrixAuthorityError(429, undefined, verdict.retryAfterSeconds);
    }
  }

  return async (
    owner: DomainIdentity,
    request: Request,
    resource: AgentPlacementResource,
    transport: MatrixNativeTransport,
  ): Promise<Response> => {
    try {
      if (!UUID.test(resource.id) || new URL(request.url).search || request.headers.has("cookie")
        || request.headers.has("x-atum-principal")) throw new CloudAuthorityError(400, "invalid");
      const agent = resource.id.toLowerCase();

      if (resource.action === "home-owner") {
        if (request.method === "GET") {
          await emptyBody(request); await limited(owner, "read");
          const requestId = randomUUID();
          return response(signed(options.signer, "owner.home.snapshot", AgentHomeOwnerPlacementSnapshotSchema,
            await rpc("agent_home_owner_snapshot", { p_owner: owner.principal, p_agent: agent }), requestId));
        }
        if (request.method === "POST") {
          const input = FallbackOrderInputSchema.parse(await cloudBody(request, 32_768));
          await limited(owner, "mutation");
          const result = FallbackOrderResultSchema.safeParse(await rpc("agent_home_owner_fallback_order", {
            p_owner: owner.principal, p_agent: agent, p_input: input,
          }));
          if (!result.success) throw new CloudAuthorityError(503, "binding_invalid");
          return response(result.data, result.data.outcome === "refused" ? 409 : 200);
        }
        throw new CloudAuthorityError(400, "invalid");
      }

      if (resource.action === "home-owner-preflight") {
        if (request.method !== "POST") throw new CloudAuthorityError(400, "invalid");
        const input = AgentHomeOwnerPreflightRequestSchema.parse(await cloudBody(request, 32_768));
        const authority = await assertOwnerEnvelope(owner,
          "owner.home.move.preflight-request", input, transport, now(), rpc);
        await limited(owner, "mutation");
        if (authority === "bearer") {
          await admitOwnerBearerReplay(rpc, owner, agent, "owner.home.move.preflight-request", input);
        }
        const result = await rpc("agent_home_owner_preflight", { p_owner: owner.principal, p_agent: agent, p_input: input });
        return response(signed(options.signer, "owner.home.move.preflight", AgentHomeOwnerMovePreflightSchema,
          result, requestIdOf(input), "common"));
      }

      if (resource.action === "home-owner-moves") {
        if (request.method !== "POST" && request.method !== "DELETE") throw new CloudAuthorityError(400, "invalid");
        const body = await cloudBody(request, 32_768);
        const input = request.method === "POST"
          ? AgentHomeOwnerMoveRequestSchema.parse(body)
          : AgentHomeOwnerMoveCancelSchema.parse(body);
        const message = request.method === "POST" ? "owner.home.move.request" : "owner.home.move.cancel";
        const authority = await assertOwnerEnvelope(owner, message, input, transport, now(), rpc);
        await limited(owner, "mutation");
        if (authority === "bearer") await admitOwnerBearerReplay(rpc, owner, agent, message, input);
        const raw = resultObject(await rpc(request.method === "POST"
          ? "agent_home_owner_move_request" : "agent_home_owner_move_cancel", {
          p_owner: owner.principal, p_agent: agent, p_input: input,
        }));
        if (raw._kind === "refusal") {
          return response(signed(options.signer, "owner.home.move.refusal", AgentHomeOwnerMoveRefusalSchema,
            raw, requestIdOf(input)), 409);
        }
        const progress = AgentHomeOwnerMoveProgressSchema.safeParse(currentProfilePayload(publicPayload(raw)));
        if (!progress.success) throw new CloudAuthorityError(503, "binding_invalid");
        return response(progress.data, request.method === "POST" ? 202 : 200);
      }

      if (resource.action === "home-owner-progress") {
        if (request.method !== "GET" || !UUID.test(resource.moveId)) throw new CloudAuthorityError(400, "invalid");
        await emptyBody(request); await limited(owner, "read");
        const progress = AgentHomeOwnerMoveProgressSchema.safeParse(currentProfilePayload(
          await rpc("agent_home_owner_move_progress", {
            p_owner: owner.principal, p_agent: agent, p_move: resource.moveId,
          }),
        ));
        if (!progress.success) throw new CloudAuthorityError(503, "binding_invalid");
        return response(progress.data);
      }

      if (resource.action === "home-catalog") {
        if (request.method !== "GET" || !UUID.test(resource.deviceServiceId)) throw new CloudAuthorityError(400, "invalid");
        await emptyBody(request); await limited(owner, "read");
        const catalog = MacConnectionCatalogSchema.safeParse(currentProfilePayload(
          await rpc("agent_home_catalog_read", {
            p_owner: owner.principal, p_agent: agent, p_device: resource.deviceServiceId,
          }),
        ));
        if (!catalog.success) throw new CloudAuthorityError(503, "binding_invalid");
        return response(catalog.data);
      }

      if (resource.action === "home-catalogs") {
        if (request.method !== "PUT") throw new CloudAuthorityError(400, "invalid");
        const input = MacConnectionCatalogIngestSchema.parse(await cloudBody(request, MAX_CATALOG_BODY_BYTES));
        if (input.meta.issuedAt > now() || input.meta.expiresAt <= now()) {
          throw new CloudAuthorityError(401, "signature_expired");
        }
        const key = AgentHomeMacExecutorKeySchema.safeParse(await rpc("agent_home_mac_executor_key", {
          p_owner: owner.principal, p_device_service: input.deviceServiceId, p_key_id: input.meta.signerKeyId,
        }));
        if (!key.success) throw new CloudAuthorityError(403, "bad_signature");
        const digest = createHash("sha256").update(canonicalJson(input.connections)).digest("hex");
        const signatureValid = key.data.status === "active" && key.data.deviceServiceId === input.deviceServiceId
          && key.data.keyId === input.meta.signerKeyId && digest === input.contentSha256
          && p256SignatureValid(key.data.publicKey,
            agentHomeV24SignedBytes("home.connection-catalog.ingest", input as unknown as Record<string, unknown>),
            input.meta.signature);
        if (!signatureValid) throw new CloudAuthorityError(403, "bad_signature");
        await limited(owner, "catalog");
        const receipt = await rpc("agent_home_catalog_ingest", {
          p_owner: owner.principal, p_agent: agent, p_input: input, p_signature_valid: true,
        });
        const parsed = signed(options.signer, "home.connection-catalog.receipt", MacConnectionCatalogReceiptSchema,
          receipt, input.meta.requestId);
        return response(parsed, parsed.outcome === "refused" ? 409 : 200);
      }

      if (resource.action === "home-owner-model-choice") {
        if (request.method !== "PUT") throw new CloudAuthorityError(400, "invalid");
        const input = AgentHomeOwnerModelChoiceWriteSchema.parse(await cloudBody(request, 32_768));
        const authority = await assertOwnerEnvelope(owner,
          "owner.home.model-choice.write", input, transport, now(), rpc);
        await limited(owner, "mutation");
        if (authority === "bearer") {
          await admitOwnerBearerReplay(rpc, owner, agent, "owner.home.model-choice.write", input);
        }
        const raw = resultObject(await rpc("agent_home_owner_model_choice_write", {
          p_owner: owner.principal, p_agent: agent, p_input: input,
        }));
        if (raw._kind === "model_refusal") {
          return response(signed(options.signer, "owner.home.model-choice.refusal", AgentHomeOwnerModelChoiceRefusalSchema,
            raw, requestIdOf(input)), 409);
        }
        return response(signed(options.signer, "owner.home.model-choice.receipt", AgentHomeOwnerModelChoiceReceiptSchema,
          raw, requestIdOf(input)));
      }

      if (resource.action === "home-import") {
        if (request.method !== "GET" || !UUID.test(resource.moveId)) throw new CloudAuthorityError(400, "invalid");
        await emptyBody(request); await limited(owner, "read");
        const prepared = await rpc("agent_home_archive_import_prepare", {
          p_owner: owner.principal, p_agent: agent, p_move: resource.moveId,
        });
        const preparedRecord = prepared && typeof prepared === "object" && !Array.isArray(prepared)
          ? prepared as Record<string, unknown> : null;
        const rawMessage = preparedRecord && "message" in preparedRecord
          ? preparedRecord.message : signStoredImport(options.signer, prepared);
        const message = AgentHomePortableArchiveImportSchema.safeParse(rawMessage);
        if (!message.success) throw new CloudAuthorityError(503, "binding_invalid");
        if (!preparedRecord || !("message" in preparedRecord)) {
          await rpc("agent_home_archive_import_store", {
            p_owner: owner.principal, p_agent: agent, p_input: message.data, p_signature_valid: true,
          });
        }
        return response(message.data);
      }

      if (resource.action === "home-imports") {
        if (request.method !== "POST") throw new CloudAuthorityError(400, "invalid");
        const input = AgentHomeArchiveImportReceiptSchema.parse(await cloudBody(request, 32_768));
        if (input.target.kind !== "mac" || input.meta.signer !== "mac_executor"
          || input.meta.deviceServiceId !== input.target.deviceServiceId
          || input.meta.issuedAt > now() || input.meta.expiresAt <= now()) {
          throw new CloudAuthorityError(403, "bad_signature");
        }
        const key = AgentHomeMacExecutorKeySchema.parse(await rpc("agent_home_mac_executor_key", {
          p_owner: owner.principal, p_device_service: input.meta.deviceServiceId, p_key_id: input.meta.signerKeyId,
        }));
        if (key.status !== "active" || key.deviceServiceId !== input.meta.deviceServiceId
          || key.keyId !== input.meta.signerKeyId || !p256SignatureValid(key.publicKey,
            agentHomeV24SignedBytes("home.archive.import-receipt", input as unknown as Record<string, unknown>),
            input.meta.signature)) throw new CloudAuthorityError(403, "bad_signature");
        await limited(owner, "catalog");
        const receipt = AgentHomeArchiveImportReceiptSchema.safeParse(await rpc("agent_home_archive_import_receipt_admit", {
          p_owner: owner.principal, p_agent: agent, p_input: input, p_signature_valid: true,
          p_device: input.meta.deviceServiceId,
        }));
        if (!receipt.success) throw new CloudAuthorityError(503, "binding_invalid");
        return response(receipt.data);
      }

      if (resource.action === "home-owner-model-application") {
        if (request.method !== "GET") throw new CloudAuthorityError(400, "invalid");
        await emptyBody(request); await limited(owner, "read");
        const projection = ModelApplicationProjectionSchema.safeParse(currentProfilePayload(await rpc(
          "agent_home_owner_model_application_read", { p_owner: owner.principal, p_agent: agent },
        )));
        if (!projection.success) throw new CloudAuthorityError(503, "binding_invalid");
        return response(projection.data);
      }

      if (resource.action === "home-model-application") {
        if (request.method !== "PUT") throw new CloudAuthorityError(400, "invalid");
        const input = HomeModelApplicationReportSchema.parse(await cloudBody(request, 32_768));
        if (input.meta.issuedAt > now() || input.meta.expiresAt <= now()) {
          throw new CloudAuthorityError(401, "signature_expired");
        }
        const key = AgentHomeMacExecutorKeySchema.parse(await rpc("agent_home_mac_executor_key", {
          p_owner: owner.principal, p_device_service: input.meta.deviceServiceId, p_key_id: input.meta.signerKeyId,
        }));
        const signatureValid = key.status === "active" && key.deviceServiceId === input.meta.deviceServiceId
          && key.keyId === input.meta.signerKeyId
          && p256SignatureValid(key.publicKey,
            agentHomeV24SignedBytes("home.model-choice.application", input as unknown as Record<string, unknown>),
            input.meta.signature);
        if (!signatureValid) throw new CloudAuthorityError(403, "bad_signature");
        await limited(owner, "catalog");
        const projection = ModelApplicationProjectionSchema.safeParse(currentProfilePayload(
          await rpc("agent_home_model_application_report", {
            p_owner: owner.principal, p_agent: agent, p_input: input, p_signature_valid: true,
          }),
        ));
        if (!projection.success) throw new CloudAuthorityError(503, "binding_invalid");
        return response(projection.data);
      }

      throw new CloudAuthorityError(400, "invalid");
    } catch (error) {
      if (error instanceof z.ZodError) return failure(new CloudAuthorityError(400, "invalid"));
      return failure(error);
    }
  };
}
