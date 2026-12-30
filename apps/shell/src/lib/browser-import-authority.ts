import { createPublicKey, verify } from "node:crypto";
import {
  BrowserEraseAcknowledgementSchema,
  BrowserImportAdmissionSchema,
  BrowserImportEnvelopeSchema,
  BrowserImportRecipientKeyReadRequestSchema,
  BrowserImportRecipientKeyRecordSchema,
  BrowserSessionRemovalAcknowledgementSchema,
  browserImportSignatureBytes,
  decideBrowserEraseAcknowledgement,
  decideBrowserImportAdmission,
  decideBrowserSessionRemovalAcknowledgement,
} from "@atum/protocol/browser-import";
import { canonicalJson } from "@atum/protocol/host-fs";
import { z } from "zod";

import { CloudAuthorityError } from "./cloud-execution-authority.ts";
import { cloudBody, cloudFailure, cloudReply } from "./matrix-cloud-domain.ts";
import type { DomainIdentity, Rpc } from "./matrix-authority.ts";

const UUID = /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/u;
const KEY_ID = /^[A-Za-z0-9_-]{43}$/u;
const DEVICE_SERVICE_V3_SIGNING_DOMAIN = "atum.device-service.v3\0";
const MAX_TRANSFER_BODY = 4 * 1_024 * 1_024;
const MAX_REMOVAL_CIPHERTEXT_BYTES = 1_024 * 1_024;
const MAX_REMOVAL_CIPHERTEXT_CHARS = 1_398_102;

export type MatrixBrowserImportResource = {
  kind: "agent";
  id: string;
  action: "computer" | "browser-import-recipient-key" | "browser-import-transfers"
    | "browser-import-removals" | "browser-import-erases"
    | "browser-import-removal-acknowledgements" | "browser-import-erase-acknowledgements";
};

const removalInputSchema = z.object({
  removalId: z.string().regex(UUID),
  expectedAttachmentEpoch: z.number().int().positive().max(Number.MAX_SAFE_INTEGER),
  scope: z.union([
    z.object({ kind: z.literal("all") }).strict(),
    z.object({
      kind: z.literal("sites"),
      sitesDigest: z.string().regex(KEY_ID),
      siteCount: z.number().int().min(1).max(1_000),
      encryptedSites: z.object({
        hpkeKeyId: z.string().regex(KEY_ID),
        plaintextEncoding: z.literal("RFC8785_JCS_UTF8"),
        ciphertext: z.string().min(2).max(MAX_REMOVAL_CIPHERTEXT_CHARS).regex(/^[A-Za-z0-9_-]+$/u)
          .refine((value) => Math.floor(value.length * 3 / 4) <= MAX_REMOVAL_CIPHERTEXT_BYTES,
            "ciphertext exceeds 1 MiB"),
        ciphertextDigest: z.string().regex(/^[a-f0-9]{64}$/u),
      }).strict(),
    }).strict(),
  ]),
}).strict();

const eraseInputSchema = z.object({
  erasureId: z.string().regex(UUID),
  storageEraseRequestId: z.string().regex(UUID),
  expectedAttachmentEpoch: z.number().int().positive().max(Number.MAX_SAFE_INTEGER),
  eraseEpoch: z.number().int().positive().max(Number.MAX_SAFE_INTEGER),
  scope: z.enum(["agent_deletion", "account_deletion"]),
  signer: z.object({
    deviceServiceId: z.string().regex(UUID),
    approvalKeyId: z.string().regex(KEY_ID),
  }).strict(),
  signatureAlgorithm: z.literal("ECDSA_P256_SHA256_P1363"),
  signature: z.string().regex(/^[A-Za-z0-9_-]{86}$/u),
}).strict();

const transferContextSchema = z.object({
  ownerUserId: z.string(),
  allowedAgents: z.array(z.string().regex(UUID)),
  primaryAgentPrincipal: z.string().regex(UUID),
  computerId: z.string().regex(UUID),
  authenticatedAttachmentEpoch: z.number().int().positive(),
  currentAttachmentEpoch: z.number().int().positive(),
  now: z.number().int().nonnegative(),
  admittedAt: z.number().int().nonnegative(),
  importIdSeen: z.boolean(),
  eraseState: z.enum(["none", "pending_offline", "complete"]),
  removedAfter: z.number().int().nonnegative().nullable(),
  consentRevoked: z.boolean(),
  verifiedSignature: z.object({
    valid: z.boolean(),
    signerState: z.enum(["active", "revoked", "unknown"]),
    ownerUserId: z.string(),
    deviceServiceId: z.string().regex(UUID),
    approvalKeyId: z.string(),
  }),
  approvalPublicKey: z.string().nullable(),
  signerOwnerPrincipal: z.string().regex(UUID).nullable(),
  registeredApprovalKeyId: z.string().nullable(),
}).strict();

const recipientContextSchema = z.object({
  ownerUserId: z.string(), computerId: z.string().regex(UUID), attachmentEpoch: z.number().int().positive(),
  deviceServiceId: z.string().regex(UUID),
  signerKeyId: z.string().regex(KEY_ID), signerPublicKey: z.string(), record: BrowserImportRecipientKeyRecordSchema,
}).strict();

const publishContextSchema = z.object({
  ownerUserId: z.string(), agentPrincipal: z.string().regex(UUID), computerId: z.string().regex(UUID),
  controllerKeyId: z.string().regex(KEY_ID), controllerPublicKey: z.string(),
}).strict();

const eraseContextSchema = z.object({
  ownerUserId: z.string(), computerId: z.string().regex(UUID), attachmentEpoch: z.number().int().positive(),
  deviceServiceId: z.string().regex(UUID), signerState: z.enum(["active", "revoked", "unknown"]),
  approvalKeyId: z.string(), approvalPublicKey: z.string().nullable(),
  signerOwnerPrincipal: z.string().regex(UUID).nullable(), signerOwnerUserId: z.string(),
}).strict();

const ackContextSchema = z.object({
  deviceId: z.string().regex(UUID), signerState: z.enum(["active", "revoked", "unknown"]),
  signerKeyId: z.string(), signerPublicKey: z.string().nullable(), ownerMatches: z.boolean().nullable(),
  pending: z.boolean(), pendingScopes: z.array(z.string()), nextSequenceFloor: z.number().int().positive(),
  scope: z.unknown().nullable(), eraseEpoch: z.number().int().positive().nullable(),
}).strict();

function p256SignatureValid(publicKey: string | null, bytes: Uint8Array, signature: string): boolean {
  if (publicKey === null) return false;
  try {
    const key = createPublicKey({ key: Buffer.from(publicKey, "base64url"), format: "der", type: "spki" });
    const raw = Buffer.from(signature, "base64url");
    return key.asymmetricKeyType === "ec" && key.asymmetricKeyDetails?.namedCurve === "prime256v1"
      && raw.byteLength === 64 && verify("sha256", bytes, { key, dsaEncoding: "ieee-p1363" }, raw);
  } catch { return false; }
}

function ed25519SignatureValid(publicKey: string, bytes: Uint8Array, signature: string): boolean {
  try {
    const key = createPublicKey({ key: Buffer.from(publicKey, "base64url"), format: "der", type: "spki" });
    const raw = Buffer.from(signature, "base64url");
    return key.asymmetricKeyType === "ed25519" && raw.byteLength === 64 && verify(null, bytes, key, raw);
  } catch { return false; }
}

export function browserImportDeviceSignedBytes<T extends { meta: { signature: string } }>(message: string, value: T): Uint8Array {
  const unsigned = structuredClone(value) as typeof value;
  delete (unsigned.meta as Partial<typeof unsigned.meta>).signature;
  return Buffer.from(`${DEVICE_SERVICE_V3_SIGNING_DOMAIN}${message}\0${canonicalJson(unsigned)}`, "utf8");
}

export function browserImportApprovalSignedBytes<T extends { signature: string }>(message: string, value: T): Uint8Array {
  const unsigned = structuredClone(value) as typeof value;
  delete (unsigned as Partial<typeof unsigned>).signature;
  return Buffer.from(`${DEVICE_SERVICE_V3_SIGNING_DOMAIN}${message}\0${canonicalJson(unsigned)}`, "utf8");
}

function refused(reason: string, status: 400 | 401 | 403 | 409 = 403): never {
  throw new CloudAuthorityError(status, reason);
}

function resultObject(value: unknown): Record<string, unknown> {
  if (!value || typeof value !== "object" || Array.isArray(value)) throw new CloudAuthorityError(503, "binding_invalid");
  return value as Record<string, unknown>;
}

async function emptyBody(request: Request): Promise<void> {
  if ((await request.text()).length !== 0) throw new CloudAuthorityError(400, "invalid");
}

export function matrixBrowserImport(rpc: Rpc) {
  return async (owner: DomainIdentity, request: Request, resource: MatrixBrowserImportResource): Promise<Response> => {
    try {
      if (!UUID.test(resource.id) || new URL(request.url).search) refused("invalid", 400);
      const agent = resource.id.toLowerCase();
      if (resource.action === "computer") {
        if (request.method !== "GET") refused("invalid", 400);
        await emptyBody(request);
        const computer = await rpc("browser_import_primary_computer", { p_owner: owner.principal, p_agent: agent });
        return computer === null ? cloudReply({ error: "matrix_404" }, 404) : cloudReply(computer);
      }
      if (request.method !== "POST" || request.headers.get("content-type") !== "application/json") refused("invalid", 400);

      if (resource.action === "browser-import-recipient-key") {
        const input = BrowserImportRecipientKeyReadRequestSchema.parse(await cloudBody(request, 16_384));
        const contextValue = await rpc("browser_import_recipient_read_context", {
          p_owner: owner.principal, p_agent: agent, p_input: input,
        });
        if (contextValue === null) return cloudReply({ error: "matrix_404" }, 404);
        const context = recipientContextSchema.parse(contextValue);
        const valid = p256SignatureValid(context.signerPublicKey,
          browserImportDeviceSignedBytes("browser.import.recipient-key.read", input), input.meta.signature);
        const record = await rpc("browser_import_recipient_read", {
          p_owner: owner.principal, p_agent: agent, p_input: input, p_signature_valid: valid,
        });
        return cloudReply(BrowserImportRecipientKeyRecordSchema.parse(record));
      }

      if (resource.action === "browser-import-transfers") {
        const body = await cloudBody(request, MAX_TRANSFER_BODY, "payload_too_large");
        if (Object.keys(body).sort().join(",") !== "admission,envelope") refused("invalid", 400);
        const envelope = BrowserImportEnvelopeSchema.parse(body.envelope);
        const admission = BrowserImportAdmissionSchema.parse(body.admission);
        const context = transferContextSchema.parse(await rpc("browser_import_transfer_context", {
          p_owner: owner.principal, p_agent: agent,
          p_device: envelope.signer.deviceServiceId, p_approval_key_id: envelope.signer.approvalKeyId,
          p_import: envelope.authenticatedData.importId,
        }));
        const signatureValid = p256SignatureValid(context.approvalPublicKey,
          browserImportSignatureBytes(envelope), envelope.signature);
        const signature = {
          ...context.verifiedSignature,
          valid: signatureValid && context.signerOwnerPrincipal === owner.principal
            && context.registeredApprovalKeyId === envelope.signer.approvalKeyId,
        };
        const decision = decideBrowserImportAdmission(envelope, admission, {
          ...context,
          admittedAt: Math.min(envelope.authenticatedData.createdAt, context.now),
          verifiedSignature: signature,
        });
        if (decision.outcome !== "accepted") refused(decision.reason,
          decision.reason === "replayed_import_id" ? 409 : decision.reason === "expired" ? 400 : 403);
        const committed = resultObject(await rpc("browser_import_transfer_admit", {
          p_owner: owner.principal, p_agent: agent, p_envelope: envelope, p_admission: admission,
          p_signature_valid: signature.valid,
        }));
        if (committed.outcome !== "accepted") refused(String(committed.reason ?? "binding_invalid"),
          committed.reason === "replayed_import_id" ? 409 : 403);
        return cloudReply({ importId: envelope.authenticatedData.importId }, 202);
      }

      if (resource.action === "browser-import-removals") {
        const body = await cloudBody(request, 1_500_000, "payload_too_large");
        const ciphertext = (body.scope as { encryptedSites?: { ciphertext?: unknown } } | undefined)
          ?.encryptedSites?.ciphertext;
        if (typeof ciphertext === "string" && Math.floor(ciphertext.length * 3 / 4) > MAX_REMOVAL_CIPHERTEXT_BYTES) {
          refused("payload_too_large", 400);
        }
        const input = removalInputSchema.parse(body);
        return cloudReply(await rpc("browser_session_removal_request", {
          p_owner: owner.principal, p_agent: agent, p_input: input,
        }), 202);
      }
      if (resource.action === "browser-import-erases") {
        const input = eraseInputSchema.parse(await cloudBody(request, 16_384));
        const contextValue = await rpc("browser_import_erase_context", {
          p_owner: owner.principal, p_agent: agent,
          p_device: input.signer.deviceServiceId, p_approval_key_id: input.signer.approvalKeyId,
        });
        if (contextValue === null) return cloudReply({ error: "matrix_404" }, 404);
        const context = eraseContextSchema.parse(contextValue);
        if (context.signerState === "unknown") refused("unknown_signer");
        if (context.signerState === "revoked") refused("revoked_signer");
        const signatureValid = context.ownerUserId === context.signerOwnerUserId
          && context.signerOwnerPrincipal === owner.principal
          && context.deviceServiceId === input.signer.deviceServiceId
          && context.approvalKeyId === input.signer.approvalKeyId
          && p256SignatureValid(context.approvalPublicKey,
            browserImportApprovalSignedBytes("browser.erase.request", input), input.signature);
        if (!signatureValid) refused("forged_sender");
        return cloudReply(await rpc("browser_erase_request", {
          p_owner: owner.principal, p_agent: agent, p_input: input, p_signature_valid: true,
        }), 202);
      }

      const erase = resource.action === "browser-import-erase-acknowledgements";
      const acknowledgement = erase
        ? BrowserEraseAcknowledgementSchema.parse(await cloudBody(request, 16_384))
        : BrowserSessionRemovalAcknowledgementSchema.parse(await cloudBody(request, 16_384));
      const subject = erase
        ? (acknowledgement as z.infer<typeof BrowserEraseAcknowledgementSchema>).erasureId
        : (acknowledgement as z.infer<typeof BrowserSessionRemovalAcknowledgementSchema>).removalId;
      const context = ackContextSchema.parse(await rpc("browser_import_ack_context", {
        p_owner: owner.principal, p_agent: agent, p_kind: erase ? "erase" : "removal",
        p_subject: subject, p_device: acknowledgement.deviceId,
      }));
      const message = erase ? "browser.erase.acknowledgement" : "browser.session.removal.acknowledgement";
      const signatureValid = p256SignatureValid(context.signerPublicKey,
        browserImportDeviceSignedBytes(message, acknowledgement), acknowledgement.meta.signature);
      const verifiedSignature = {
        valid: signatureValid && context.ownerMatches === true,
        signerState: context.signerState,
        deviceServiceId: acknowledgement.deviceId,
        signerKeyId: context.signerKeyId,
      };
      if (erase) {
        const ack = acknowledgement as z.infer<typeof BrowserEraseAcknowledgementSchema>;
        const decision = decideBrowserEraseAcknowledgement(ack, {
          erasureId: subject, eraseEpoch: context.eraseEpoch ?? 0,
          pendingAcknowledgements: context.pending ? [ack.deviceId] : [],
          pendingScopes: context.pendingScopes as Parameters<typeof decideBrowserEraseAcknowledgement>[1]["pendingScopes"],
          ackSequenceFloors: [{ deviceId: ack.deviceId, sequence: context.nextSequenceFloor }], verifiedSignature,
        });
        if (decision.outcome !== "accepted") refused(decision.reason, decision.reason === "ack_sequence_replay" ? 409 : 403);
      } else {
        const ack = acknowledgement as z.infer<typeof BrowserSessionRemovalAcknowledgementSchema>;
        const scope = BrowserSessionRemovalAcknowledgementSchema.shape.scope.parse(context.scope);
        const decision = decideBrowserSessionRemovalAcknowledgement(ack, {
          removalId: subject, scope, pendingAcknowledgements: context.pending ? [ack.deviceId] : [],
          ackSequenceFloors: [{ deviceId: ack.deviceId, sequence: context.nextSequenceFloor }], verifiedSignature,
        });
        if (decision.outcome !== "accepted") refused(decision.reason, decision.reason === "ack_sequence_replay" ? 409 : 403);
      }
      return cloudReply(await rpc("browser_import_ack_commit", {
        p_owner: owner.principal, p_agent: agent, p_kind: erase ? "erase" : "removal",
        p_ack: acknowledgement, p_signature_valid: verifiedSignature.valid,
      }));
    } catch (error) {
      if (error instanceof z.ZodError) return cloudFailure(new CloudAuthorityError(400, "invalid"));
      return cloudFailure(error);
    }
  };
}

export async function controllerBrowserImport(input: {
  rpc: Rpc; controller: string; digest: string; executor: string; request: Request; action: "recipient-key" | "commands";
}): Promise<Response> {
  try {
    if (input.request.method !== "POST" || new URL(input.request.url).search
      || input.request.headers.get("content-type") !== "application/json") refused("invalid", 400);
    const body = await cloudBody(input.request, 65_536);
    if (input.action === "recipient-key") {
      const record = BrowserImportRecipientKeyRecordSchema.parse(body);
      const context = publishContextSchema.parse(await input.rpc("browser_import_recipient_publish_context", {
        p_controller: input.controller, p_credential_digest: input.digest, p_executor: input.executor,
        p_signer_key_id: record.meta.signerKeyId,
      }));
      const valid = context.computerId === input.executor && context.agentPrincipal === record.binding.agentPrincipal
        && context.ownerUserId === record.binding.ownerUserId && context.controllerKeyId === record.meta.signerKeyId
        && ed25519SignatureValid(context.controllerPublicKey,
          browserImportDeviceSignedBytes("browser.import.recipient-key", record), record.meta.signature);
      return cloudReply(BrowserImportRecipientKeyRecordSchema.parse(await input.rpc("browser_import_recipient_publish", {
        p_controller: input.controller, p_credential_digest: input.digest, p_executor: input.executor,
        p_record: record, p_signature_valid: valid,
      })), 201);
    }
    if (body.operation === "take" && Object.keys(body).every((key) => ["operation", "limit"].includes(key))) {
      const limit = body.limit === undefined ? 16 : Number(body.limit);
      if (!Number.isSafeInteger(limit) || limit < 1 || limit > 32) refused("invalid", 400);
      return cloudReply(await input.rpc("browser_import_command_take", {
        p_controller: input.controller, p_credential_digest: input.digest, p_executor: input.executor, p_limit: limit,
      }));
    }
    if (body.operation === "complete" && Object.keys(body).sort().join(",") === "commandId,leaseToken,operation,result"
      && UUID.test(String(body.commandId)) && UUID.test(String(body.leaseToken))
      && body.result && typeof body.result === "object" && !Array.isArray(body.result)) {
      return cloudReply(await input.rpc("browser_import_command_complete", {
        p_controller: input.controller, p_credential_digest: input.digest, p_executor: input.executor, p_input: body,
      }));
    }
    refused("invalid", 400);
  } catch (error) {
    if (error instanceof z.ZodError) return cloudFailure(new CloudAuthorityError(400, "invalid"), true);
    return cloudFailure(error, true);
  }
}

export interface FakeBrowserImportCommand {
  commandId: string;
  kind: "load" | "removal" | "erase";
  payload: Record<string, unknown>;
}

/** In-memory controller-side fake for the cloud lane while its polling consumer is assembled. */
export function fakeBrowserImportCommandQueue(seed: readonly FakeBrowserImportCommand[] = []) {
  const queued = seed.map((command) => structuredClone(command));
  const completed = new Map<string, Record<string, unknown>>();
  return {
    take(limit = 16): FakeBrowserImportCommand[] { return queued.splice(0, limit); },
    complete(commandId: string, result: Record<string, unknown>): void { completed.set(commandId, structuredClone(result)); },
    result(commandId: string): Record<string, unknown> | undefined { return completed.get(commandId); },
  };
}
