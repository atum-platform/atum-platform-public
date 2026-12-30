import { createPublicKey, randomUUID, verify } from "node:crypto";

import {
  AgentHomeArchiveConversionReceiptSchema,
  AgentHomeArchiveExportReceiptSchema,
  AgentHomeArchiveImportReceiptSchema,
  AgentHomeAuthorityFenceSchema,
  AgentHomeCloudArchiveExportSchema,
  AgentHomeControllerArchiveConversionSchema,
  AgentHomeExecutorSignedMetaSchema,
  AgentHomeMoveAbortSchema,
  AgentHomeMoveCommitSchema,
  AgentHomePlacementRecordSchema,
  AgentHomePortableArchiveImportSchema,
  AgentHomePortableCheckpointCommitSchema,
  AgentHomeCheckpointCaptureSchema,
  AgentHomeReadinessObservationSchema,
  AgentHomeReadinessReportSchema,
} from "@atum/protocol";
import { z } from "zod";

import type { AgentHomeCloudArchive } from "./agent-home-archive.ts";
import {
  agentHomeV24SignedBytes,
  type AgentHomePlatformSigner,
} from "./agent-home-platform-signing.ts";
import { CloudAuthorityError } from "./cloud-execution-authority.ts";
import {
  activeCloudParticipants,
  controllerCloudBinding,
  type ControllerAuthorityInput,
} from "./cloud-controller-definition.ts";
import { cloudBody, cloudFailure, cloudReply } from "./matrix-cloud-domain.ts";

const UUID = /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/u;
const KEY_ID = /^[A-Za-z0-9_-]{43}$/u;
const WIRE_HEADER = "Atum-Agent-Home-Wire";
const WIRE_VERSION = "2.5";

const platformMetaSchema = z.object({
  requestId: z.string().regex(UUID), commandId: z.string().regex(UUID),
  signer: z.literal("platform_controller"), signerKeyId: z.string().regex(KEY_ID),
  sequence: z.number().int().positive().max(Number.MAX_SAFE_INTEGER),
  issuedAt: z.number().int().nonnegative().max(Number.MAX_SAFE_INTEGER),
  expiresAt: z.number().int().nonnegative().max(Number.MAX_SAFE_INTEGER),
  nonce: z.string().regex(KEY_ID), signature: z.string().regex(/^[A-Za-z0-9_-]{86}$/u),
}).strict();
const signedInputSchema = z.object({ meta: z.union([AgentHomeExecutorSignedMetaSchema, platformMetaSchema]) }).passthrough();
const signingSeedSchema = z.object({
  requestId: z.string().regex(UUID), commandId: z.string().regex(UUID),
  sequence: z.number().int().positive().max(Number.MAX_SAFE_INTEGER),
  issuedAt: z.number().int().nonnegative().max(Number.MAX_SAFE_INTEGER),
  expiresAt: z.number().int().nonnegative().max(Number.MAX_SAFE_INTEGER), nonce: z.string().regex(KEY_ID),
}).strict();
const storedResultSchema = z.object({ payload: z.record(z.string(), z.unknown()), signing: signingSeedSchema,
  replay: z.boolean().optional() }).strict();
const participantContextSchema = z.object({
  ownerPrincipal: z.string().regex(UUID), ownerUserId: z.string(), agentPrincipal: z.string().regex(UUID),
  executorId: z.string().regex(UUID), placement: AgentHomePlacementRecordSchema,
}).strict();
const contextSchema = participantContextSchema.extend({
  controllerKeyId: z.string().regex(KEY_ID), controllerPublicKey: z.string(),
}).strict();
const homeRefSchema = z.object({
  generation: z.number().int().positive().max(Number.MAX_SAFE_INTEGER),
  manifestKey: z.string().min(1).max(200), manifestSha256: z.string().regex(/^[a-f0-9]{64}$/u),
  sizeBytes: z.number().int().nonnegative().max(536_870_912),
  imageDigest: z.string().regex(/^sha256:[a-f0-9]{64}$/u),
  configDigest: z.string().regex(/^sha256:[a-f0-9]{64}$/u), quiesced: z.boolean(),
}).strict();
const drainSchema = z.object({
  meta: AgentHomeExecutorSignedMetaSchema, moveId: z.string().regex(UUID),
  fence: z.object({
    ownerUserId: z.string(), agentPrincipal: z.string().regex(UUID), homeId: z.string().regex(UUID),
    homeEpoch: z.number().int().positive(), executorTerm: z.number().int().positive(),
    leaseId: z.string().regex(UUID), leaseExpiresAtPlatform: z.number().int().nonnegative(),
    operation: z.object({ kind: z.enum(["invocation", "job"]), id: z.string().regex(UUID) }).strict(),
  }).strict(), result: z.enum(["quiesced", "timed_out", "unreachable"]),
}).strict();
const featureReportSchema = z.object({
  meta: AgentHomeExecutorSignedMetaSchema, homeId: z.string().regex(UUID),
  homeEpoch: z.number().int().positive(), reportRevision: z.number().int().positive(),
  lossCodes: z.array(z.enum([
    "google_protected_route", "protected_private_skill", "cloud_browser_session", "cloud_computer",
    "drive_publication", "routine_execution", "push_delivery", "changes_since_last_checkpoint_lost",
    "model_source_changes_to_atum", "local_tools_unavailable", "local_files_unavailable",
    "local_browser_sessions_unavailable", "conversation_overrides_cleared",
  ])).max(13), unknownExportClass: z.boolean(), conversationOverrideCount: z.number().int().min(0).max(1_000_000),
}).strict();
const moveCasSchema = z.object({ moveId: z.string().regex(UUID), idempotencyKey: z.string().regex(UUID),
  expectedHomeEpoch: z.number().int().positive(), expectedPlacementRevision: z.number().int().positive() }).strict();
const moveAbortSchema = moveCasSchema.extend({
  reason: z.enum(["drain_failed", "target_unavailable", "owner_cancelled", "sleep_budget_elapsed"]),
}).strict();
const archiveBeginSchema = z.object({ moveId: z.string().regex(UUID), generation: z.number().int().positive(),
  byteSize: z.number().int().positive().max(2_147_483_648) }).strict();
const archiveFinalizeSchema = archiveBeginSchema.extend({ uploadToken: z.string().regex(UUID),
  archiveSha256: z.string().regex(/^[a-f0-9]{64}$/u) }).strict();
const periodicArchiveBeginSchema = z.object({ checkpointId: z.string().regex(UUID),
  generation: z.number().int().positive(), byteSize: z.number().int().positive().max(2_147_483_648) }).strict();
const periodicArchiveFinalizeSchema = periodicArchiveBeginSchema.extend({ uploadToken: z.string().regex(UUID),
  archiveSha256: z.string().regex(/^[a-f0-9]{64}$/u) }).strict();
const archiveDownloadSchema = z.object({ moveId: z.string().regex(UUID),
  generation: z.number().int().positive() }).strict();
const checkpointReserveSchema = z.object({ operation: z.literal("reserve"),
  meta: AgentHomeExecutorSignedMetaSchema, checkpointId: z.string().regex(UUID),
  expectedPlacementRevision: z.number().int().positive(), fence: AgentHomeAuthorityFenceSchema }).strict();
const checkpointCommitSchema = z.object({ checkpointId: z.string().regex(UUID), capture: AgentHomeCheckpointCaptureSchema,
  home: homeRefSchema }).strict();
const verifiedArchiveSchema = z.object({ generation: z.number().int().positive(),
  manifestSha256: z.string().regex(/^[a-f0-9]{64}$/u), archiveSha256: z.string().regex(/^[a-f0-9]{64}$/u),
  bytes: z.number().int().positive().max(2_147_483_648) }).strict();
const standingSchema = z.object({ placement: AgentHomePlacementRecordSchema,
  latestVerifiedArchive: verifiedArchiveSchema.nullable() }).strict();

export type CloudAgentHomeAction = "feed" | "drain" | "checkpoint" | "export" | "conversion"
  | "import" | "import-receipt" | "import-receipt-read" | "commit" | "abort" | "readiness"
  | "features" | "key" | "archive-begin" | "archive-finalize" | "archive-download";

export const CLOUD_AGENT_HOME_ROUTES = [
  ["POST", "executors/:executor/home/moves/feed", "feed"],
  ["POST", "executors/:executor/home/drain", "drain"],
  ["POST", "executors/:executor/home/checkpoints", "checkpoint"],
  ["POST", "executors/:executor/home/exports", "export"],
  ["POST", "executors/:executor/home/conversions", "conversion"],
  ["POST", "executors/:executor/home/imports", "import"],
  ["POST", "executors/:executor/home/import-receipts", "import-receipt"],
  ["GET", "executors/:executor/home/import-receipts/:moveId", "import-receipt-read"],
  ["POST", "executors/:executor/home/commit", "commit"],
  ["POST", "executors/:executor/home/abort", "abort"],
  ["POST", "executors/:executor/home/readiness", "readiness"],
  ["POST", "executors/:executor/home/features", "features"],
  ["POST", "executors/:executor/home/key", "key"],
  ["POST", "executors/:executor/home/archive/begin", "archive-begin"],
  ["POST", "executors/:executor/home/archive/finalize", "archive-finalize"],
  ["POST", "executors/:executor/home/archive/download", "archive-download"],
] as const satisfies ReadonlyArray<readonly ["GET" | "POST", string, CloudAgentHomeAction]>;

export function cloudAgentHomeRoute(path: readonly string[], method: string): {
  action: CloudAgentHomeAction; executor: string; moveId?: string;
} | null {
  if (path[0] !== "executors" || !UUID.test(path[1] ?? "") || path[2] !== "home") return null;
  const tail = path.slice(3).join("/");
  const fixed: Record<string, CloudAgentHomeAction> = {
    "POST moves/feed": "feed", "POST drain": "drain", "POST checkpoints": "checkpoint",
    "POST exports": "export", "POST conversions": "conversion", "POST imports": "import",
    "POST import-receipts": "import-receipt", "POST commit": "commit", "POST abort": "abort",
    "POST readiness": "readiness", "POST features": "features", "POST key": "key",
    "POST archive/begin": "archive-begin", "POST archive/finalize": "archive-finalize",
    "POST archive/download": "archive-download",
  };
  const action = fixed[`${method} ${tail}`];
  if (action) return { action, executor: path[1]! };
  if (method === "GET" && path.length === 5 && path[3] === "import-receipts" && UUID.test(path[4] ?? "")) {
    return { action: "import-receipt-read", executor: path[1]!, moveId: path[4]! };
  }
  return null;
}

function response(value: unknown, status = 200): Response {
  const result = cloudReply(value, status);
  result.headers.set(WIRE_HEADER, WIRE_VERSION);
  result.headers.set("Vary", WIRE_HEADER);
  return result;
}

function failure(error: unknown): Response {
  const result = cloudFailure(error, true);
  result.headers.set(WIRE_HEADER, WIRE_VERSION);
  result.headers.set("Vary", WIRE_HEADER);
  return result;
}

function ed25519(publicKey: string, bytes: Uint8Array, signature: string): boolean {
  try {
    const key = createPublicKey({ key: Buffer.from(publicKey, "base64url"), format: "der", type: "spki" });
    const raw = Buffer.from(signature, "base64url");
    return key.asymmetricKeyType === "ed25519" && raw.byteLength === 64 && verify(null, bytes, key, raw);
  } catch { return false; }
}

function publicResult(value: unknown): Record<string, unknown> {
  if (!value || typeof value !== "object" || Array.isArray(value)) throw new CloudAuthorityError(503, "binding_invalid");
  const { _platformSequence: _sequence, ...payload } = value as Record<string, unknown>;
  return payload;
}

function bound<T>(schema: z.ZodType<T>, value: unknown): T {
  const parsed = schema.safeParse(value);
  if (!parsed.success) throw new CloudAuthorityError(503, "binding_invalid");
  return parsed.data;
}

function signStored<T>(signer: AgentHomePlatformSigner | null, message: string, schema: z.ZodType<T>, raw: unknown): T {
  if (!signer) throw new CloudAuthorityError(503, "not_configured");
  const stored = bound(storedResultSchema, raw);
  const { requestId, sequence, ...replaySeed } = stored.signing;
  return bound(schema, signer.sign(message, stored.payload, { requestId, sequence, replaySeed }));
}

async function empty(request: Request): Promise<void> {
  if ((await request.text()).length !== 0) throw new CloudAuthorityError(400, "invalid");
}

/** Controller-credential + current enrollment auth wraps every cloud participant message. */
export async function controllerAgentHome(input: ControllerAuthorityInput & {
  request: Request;
  action: CloudAgentHomeAction;
  moveId?: string;
  archive: AgentHomeCloudArchive;
  signer: AgentHomePlatformSigner | null;
}): Promise<Response> {
  try {
    if (input.request.headers.get(WIRE_HEADER) !== WIRE_VERSION || new URL(input.request.url).search) {
      throw new CloudAuthorityError(400, "invalid");
    }
    const binding = await controllerCloudBinding(input);
    await activeCloudParticipants(input.mas, input.issuer, binding);
    const participant = bound(participantContextSchema, await input.rpc("agent_home_cloud_participant_context", {
      p_controller: input.controller, p_credential_digest: input.digest, p_executor: input.executor,
    }));
    if (participant.ownerPrincipal !== binding.ownerPrincipal || participant.agentPrincipal !== binding.agentPrincipal
      || participant.executorId !== input.executor) throw new CloudAuthorityError(403, "binding_invalid");
    const owner = participant.ownerPrincipal;
    const agent = participant.agentPrincipal;

    const verifyMessage = async <T extends { meta: { signer: string; signerKeyId: string; signature: string;
      issuedAt: number; expiresAt: number; deviceServiceId?: string } }>(message: string, value: T,
      signer: "cloud_workload" | "platform_controller"): Promise<void> => {
      const now = Date.now();
      if (value.meta.signer !== signer) throw new CloudAuthorityError(403, "bad_signature");
      if (value.meta.issuedAt > now || value.meta.expiresAt <= now
        || value.meta.expiresAt > value.meta.issuedAt + 7_200_000
        || (value.meta.deviceServiceId !== undefined && value.meta.deviceServiceId !== input.executor)) {
        throw new CloudAuthorityError(401, "signature_expired");
      }
      const context = bound(contextSchema, await input.rpc("agent_home_cloud_context", {
        p_controller: input.controller, p_credential_digest: input.digest, p_executor: input.executor,
        p_signer_key_id: value.meta.signerKeyId,
      }));
      if (context.ownerPrincipal !== owner || context.agentPrincipal !== agent || context.executorId !== input.executor
        || context.controllerKeyId !== value.meta.signerKeyId
        || !ed25519(context.controllerPublicKey,
          agentHomeV24SignedBytes(message, value as unknown as Record<string, unknown>), value.meta.signature)) {
        throw new CloudAuthorityError(403, "bad_signature");
      }
    };

    if (input.action === "feed") {
      if (input.request.method !== "POST") throw new CloudAuthorityError(400, "invalid");
      const body = z.object({ cursor: z.string().regex(/^c(?:0|[1-9][0-9]{0,15})$/u).optional() }).strict()
        .parse(await cloudBody(input.request, 1_024));
      const page = bound(z.object({ cursor: z.string(), pollAfterMs: z.number().int(),
        observations: z.array(z.record(z.string(), z.unknown())) }), await input.rpc("agent_home_cloud_move_feed", {
          p_controller: input.controller, p_credential_digest: input.digest, p_executor: input.executor,
          p_cursor: body.cursor ?? null,
        }));
      const observations = await Promise.all(page.observations.map(async observation => {
        const placement = AgentHomePlacementRecordSchema.parse(observation.placement);
        const moveId = placement.activeMove?.moveId;
        if (!moveId) throw new CloudAuthorityError(503, "binding_invalid");
        const keyBinding = z.object({ homeId: z.string().regex(UUID), homeEpoch: z.number().int().positive(),
          moveId: z.string().regex(UUID), selectedGeneration: z.number().int().positive() }).parse(
          await input.rpc("agent_home_cloud_key_binding", { p_owner: owner, p_agent: agent, p_move: moveId }),
        );
        const portableKey = await input.archive.key(owner, agent, keyBinding.homeId);
        const direction = observation.direction;
        let archive: unknown;
        let importMessage: unknown;
        if (direction === "mac_to_cloud") {
          const prepared = await input.rpc("agent_home_archive_import_prepare", {
            p_owner: owner, p_agent: agent, p_move: moveId,
          });
          if (prepared && typeof prepared === "object" && !Array.isArray(prepared) && "message" in prepared) {
            importMessage = AgentHomePortableArchiveImportSchema.parse((prepared as { message: unknown }).message);
          } else {
            const signed = signStored(input.signer, "home.archive.import", AgentHomePortableArchiveImportSchema, prepared);
            await input.rpc("agent_home_archive_import_store", {
              p_owner: owner, p_agent: agent, p_input: signed, p_signature_valid: true,
            });
            importMessage = signed;
          }
          archive = await input.archive.cloudDownload(owner, agent, moveId, placement.selectedGeneration);
        }
        return {
          ...observation,
          sourceReachability: observation.sourceReachability === "reachable" ? "reachable" : "unreachable",
          portableKey,
          ...(importMessage ? { import: importMessage } : {}),
          ...(archive ? { archive } : {}),
        };
      }));
      const standingRaw = await input.rpc("agent_home_cloud_standing", {
        p_controller: input.controller, p_credential_digest: input.digest, p_executor: input.executor,
      });
      const standing = standingRaw === null ? null : standingSchema.parse(standingRaw);
      const standingWithKey = standing === null ? null : {
        ...standing,
        portableKey: await input.archive.key(owner, agent, standing.placement.homeId),
      };
      return response({ ...page, observations, ...(standingWithKey ? { standing: standingWithKey } : {}) });
    }

    if (input.action === "import-receipt-read") {
      if (input.request.method !== "GET" || !input.moveId || !UUID.test(input.moveId)) {
        throw new CloudAuthorityError(400, "invalid");
      }
      await empty(input.request);
      const receipt = await input.rpc("agent_home_archive_import_receipt_read", {
        p_owner: owner, p_agent: agent, p_move: input.moveId,
      });
      if (receipt === null) return response({ error: "matrix_404" }, 404);
      return response(AgentHomeArchiveImportReceiptSchema.parse(receipt));
    }

    if (input.request.method !== "POST") throw new CloudAuthorityError(400, "invalid");
    const body = await cloudBody(input.request, 4 * 1_024 * 1_024);

    if (input.action === "drain") {
      const value = drainSchema.parse(body); await verifyMessage("home.move.drain", value, "cloud_workload");
      const { meta, ...effect } = value;
      return response(await input.rpc("agent_home_move_drain_ack", { p_owner: owner, p_agent: agent,
        p_input: { ...effect, replay: { commandId: meta.commandId, sequence: meta.sequence, issuedAt: meta.issuedAt,
          expiresAt: meta.expiresAt, nonce: meta.nonce }, signerKeyId: meta.signerKeyId, signatureValid: true } }));
    }
    if (input.action === "checkpoint") {
      const reserved = checkpointReserveSchema.safeParse(body);
      if (reserved.success) {
        await verifyMessage("home.checkpoint.reserve", reserved.data, "cloud_workload");
        // `operation` only routes reserve vs commit here; the SQL input is the exact four signed
        // effect keys (0364 json_keys_exact), so strip it after the signature check.
        const { operation: _operation, ...reserveInput } = reserved.data;
        const raw = await input.rpc("agent_home_cloud_checkpoint_reserve", {
          p_owner: owner, p_agent: agent, p_input: reserveInput, p_signature_valid: true,
        });
        return response(raw, (raw as { outcome?: unknown }).outcome === "refused" ? 409 : 200);
      }
      const value = checkpointCommitSchema.parse(body);
      await verifyMessage("home.checkpoint.capture", value.capture, "cloud_workload");
      const rpcName = value.capture.reason === "move_drain"
        ? "agent_home_cloud_checkpoint_commit" : "agent_home_cloud_periodic_checkpoint_commit";
      if (value.capture.reason === "manual") throw new CloudAuthorityError(400, "invalid");
      const raw = await input.rpc(rpcName, { p_owner: owner, p_agent: agent,
        p_checkpoint: value.checkpointId, p_capture: value.capture, p_home: value.home, p_signature_valid: true });
      const outcome = (raw as { outcome?: unknown })?.outcome;
      if (outcome === "refused" || !["committed", "already_committed", "verification_failed"].includes(String(outcome))) {
        return response(raw, 409);
      }
      if (!input.signer) throw new CloudAuthorityError(503, "not_configured");
      const sequence = Number((raw as { _platformSequence?: unknown })._platformSequence);
      const signed = input.signer.sign("home.checkpoint.commit", publicResult(raw), {
        requestId: value.capture.meta.requestId, sequence,
      });
      return response(AgentHomePortableCheckpointCommitSchema.parse(signed));
    }
    if (input.action === "export") {
      const value = AgentHomeCloudArchiveExportSchema.parse(body);
      await verifyMessage("home.cloud-archive.export", value, "cloud_workload");
      const raw = await input.rpc("agent_home_cloud_export_admit", {
        p_owner: owner, p_agent: agent, p_input: value, p_signature_valid: true,
      });
      return response(signStored(input.signer, "home.cloud-archive.export-receipt", AgentHomeArchiveExportReceiptSchema, raw));
    }
    if (input.action === "conversion") {
      const value = AgentHomeControllerArchiveConversionSchema.parse(body);
      await verifyMessage("home.archive.convert", value, "platform_controller");
      const raw = await input.rpc("agent_home_archive_conversion_admit", {
        p_owner: owner, p_agent: agent, p_input: value, p_signature_valid: true,
      });
      return response(signStored(input.signer, "home.archive.convert-receipt", AgentHomeArchiveConversionReceiptSchema, raw));
    }
    if (input.action === "import") {
      const value = AgentHomePortableArchiveImportSchema.parse(body);
      await verifyMessage("home.archive.import", value, "platform_controller");
      const raw = await input.rpc("agent_home_archive_import_stage", {
        p_owner: owner, p_agent: agent, p_input: value, p_signature_valid: true,
      });
      return response(raw, (raw as { outcome?: unknown }).outcome === "staged" ? 202 : 200);
    }
    if (input.action === "import-receipt") {
      const value = AgentHomeArchiveImportReceiptSchema.parse(body);
      await verifyMessage("home.archive.import-receipt", value, "cloud_workload");
      return response(AgentHomeArchiveImportReceiptSchema.parse(await input.rpc("agent_home_archive_import_receipt_admit", {
        p_owner: owner, p_agent: agent, p_input: value, p_signature_valid: true, p_device: null,
      })));
    }
    if (input.action === "commit") {
      const value = moveCasSchema.parse(body);
      const raw = await input.rpc("agent_home_cloud_move_commit", { p_owner: owner, p_agent: agent, p_input: value });
      if ((raw as { refusal?: unknown })?.refusal) return response((raw as { refusal: unknown }).refusal, 409);
      return response(signStored(input.signer, "home.move.commit", AgentHomeMoveCommitSchema, raw));
    }
    if (input.action === "abort") {
      const value = moveAbortSchema.parse(body);
      const raw = await input.rpc("agent_home_move_abort", { p_owner: owner, p_agent: agent, p_input: value });
      if (!input.signer) throw new CloudAuthorityError(503, "not_configured");
      const signed = input.signer.sign("home.move.abort", { ...value, outcome: (raw as { outcome: string }).outcome },
        { requestId: randomUUID(), sequence: Date.now() });
      return response(AgentHomeMoveAbortSchema.parse(signed));
    }
    if (input.action === "readiness") {
      const value = AgentHomeReadinessReportSchema.parse(body);
      await verifyMessage("home.readiness.report", value, "cloud_workload");
      const { meta, ...effect } = value;
      const raw = await input.rpc("agent_home_readiness_report", { p_owner: owner, p_agent: agent,
        p_input: { ...effect, replay: { commandId: meta.commandId, sequence: meta.sequence, issuedAt: meta.issuedAt,
          expiresAt: meta.expiresAt, nonce: meta.nonce }, signerKeyId: meta.signerKeyId, signatureValid: true } });
      return response(AgentHomeReadinessObservationSchema.parse(raw));
    }
    if (input.action === "features") {
      const value = featureReportSchema.parse(body);
      await verifyMessage("home.feature-inventory.report", value, "cloud_workload");
      return response(await input.rpc("agent_home_feature_report", {
        p_owner: owner, p_agent: agent, p_input: value, p_signature_valid: true,
      }));
    }
    if (input.action === "key") {
      const value = z.object({ moveId: z.string().regex(UUID) }).strict().parse(body);
      const bindingValue = await input.rpc("agent_home_cloud_key_binding", {
        p_owner: owner, p_agent: agent, p_move: value.moveId,
      });
      const bindingResult = z.object({ homeId: z.string().regex(UUID) }).passthrough().parse(bindingValue);
      return response(await input.archive.key(owner, agent, bindingResult.homeId));
    }
    if (input.action === "archive-begin") {
      const periodic = periodicArchiveBeginSchema.safeParse(body);
      if (periodic.success) return response(await input.archive.cloudCheckpointBegin(owner, agent,
        periodic.data.checkpointId, periodic.data.generation, periodic.data.byteSize));
      const value = archiveBeginSchema.parse(body);
      return response(await input.archive.cloudBegin(owner, agent, value.moveId, value.generation, value.byteSize));
    }
    if (input.action === "archive-finalize") {
      const periodic = periodicArchiveFinalizeSchema.safeParse(body);
      if (periodic.success) return response(await input.archive.cloudCheckpointFinalize(owner, agent,
        periodic.data.checkpointId, periodic.data.generation, { uploadToken: periodic.data.uploadToken,
          byteSize: periodic.data.byteSize, archiveSha256: periodic.data.archiveSha256 }));
      const value = archiveFinalizeSchema.parse(body);
      return response(await input.archive.cloudFinalize(owner, agent, value.moveId, value.generation, {
        uploadToken: value.uploadToken, byteSize: value.byteSize, archiveSha256: value.archiveSha256,
      }));
    }
    if (input.action === "archive-download") {
      const value = archiveDownloadSchema.parse(body);
      return response(await input.archive.cloudDownload(owner, agent, value.moveId, value.generation));
    }
    throw new CloudAuthorityError(400, "invalid");
  } catch (error) {
    if (error instanceof z.ZodError) return failure(new CloudAuthorityError(400, "invalid"));
    return failure(error);
  }
}
