import "server-only";
import { isBotApiChipRefreshEmitEnabled } from "./chips";

import { createHash, randomBytes } from "node:crypto";

import {
  BOT_API_SIGNED_MEDIA_URL_TTL_SECONDS,
  BotApiFileSchema,
  BotApiHealthSummarySchema,
  BotApiMessageSchema,
  BotApiOutboundPhotoInputSchema,
  BotApiWebhookInfoSchema,
} from "@atum/protocol/bot-api";
import type { z } from "zod";

import { createServiceRoleClient } from "@/lib/supabase/service";
import { BotApiHttpError } from "./errors";
import type { NormalizedBotApiPhoto } from "./media";
import {
  createBotApiRpcAdapter,
  type BotApiAuthentication,
  type BotApiRpcAdapter,
} from "./rpc";
import type { ParsedBotToken } from "./security";

type BotApiMessage = z.infer<typeof BotApiMessageSchema>;
type BotApiFile = z.infer<typeof BotApiFileSchema>;
type BotApiOutboundPhotoInput = z.infer<typeof BotApiOutboundPhotoInputSchema>;
type BotApiWebhookInfo = z.infer<typeof BotApiWebhookInfoSchema>;
type BotApiHealthSummary = z.infer<typeof BotApiHealthSummarySchema>;

export interface BotApiFileBytes {
  bytes: Uint8Array;
  contentType: "image/jpeg" | "image/png" | "image/webp";
  fileName: string;
}

export interface PreparedBotApiPhoto {
  descriptor: BotApiOutboundPhotoInput;
  storagePath: string;
}

export interface BotApiReservation {
  result: BotApiMessage | true;
  duplicate: boolean;
  discardPreparedPhoto?: true;
}

export interface BotApiSendPreflight {
  method: "sendMessage" | "sendPhoto" | "sendChatAction";
  chatId: number;
  idempotencyKey: string | undefined;
  requestSha256: string;
  duplicate: BotApiReservation | null;
  roomRef?: string;
  deviceGeneration?: number;
}

export interface BotApiServiceBindings {
  uploadPhoto(path: string, photo: NormalizedBotApiPhoto): Promise<void>;
  deletePhoto(path: string): Promise<void>;
  signPhoto(path: string, expiresIn: number): Promise<string>;
}

export interface BotApiObjectStore {
  upload(path: string, bytes: Uint8Array, contentType: "image/jpeg" | "image/png" | "image/webp"): Promise<void>;
  delete(path: string): Promise<void>;
  download(path: string): Promise<BotApiFileBytes>;
  signUrl(path: string, expiresIn: number): Promise<string>;
  signUploadUrl(path: string): Promise<string>;
}

const unavailable = async (): Promise<never> => {
  throw new BotApiHttpError(503, "Service Unavailable: bot API unavailable");
};

// Reuse the lineage-provisioned private messaging bucket. P2 must not depend on
// an undeclared bucket or create a public storage policy for capability bytes.
const BOT_API_MEDIA_BUCKET = "atum-messaging-v1";

async function uploadObject(
  path: string,
  bytes: Uint8Array,
  contentType: "image/jpeg" | "image/png" | "image/webp",
): Promise<void> {
  const client = createServiceRoleClient();
  if (!client) return unavailable();
  const { error } = await client.storage.from(BOT_API_MEDIA_BUCKET).upload(path, bytes, {
    contentType,
    upsert: false,
  });
  if (error) throw new BotApiHttpError(503, "Service Unavailable: bot API unavailable");
}

async function deletePhoto(path: string): Promise<void> {
  const client = createServiceRoleClient();
  if (!client) return;
  await client.storage.from(BOT_API_MEDIA_BUCKET).remove([path]);
}

function storageStatus(error: unknown): number | null {
  if (!error || typeof error !== "object") return null;
  const candidate = error as { status?: unknown; statusCode?: unknown };
  const value = candidate.statusCode ?? candidate.status;
  const numeric = typeof value === "string" || typeof value === "number" ? Number(value) : NaN;
  return Number.isInteger(numeric) ? numeric : null;
}

async function downloadPhoto(path: string): Promise<BotApiFileBytes> {
  const client = createServiceRoleClient();
  if (!client) return unavailable();
  const { data, error } = await client.storage.from(BOT_API_MEDIA_BUCKET).download(path);
  if (error || !data) {
    if (storageStatus(error) === 404) throw new BotApiHttpError(404, "Not Found");
    throw new BotApiHttpError(503, "Service Unavailable: bot API unavailable");
  }
  const contentType = data.type;
  if (contentType !== "image/jpeg" && contentType !== "image/png" && contentType !== "image/webp") {
    throw new BotApiHttpError(503, "Service Unavailable: bot API unavailable");
  }
  const bytes = new Uint8Array(await data.arrayBuffer());
  if (!bytes.byteLength || bytes.byteLength > 10 * 1024 * 1024) {
    throw new BotApiHttpError(503, "Service Unavailable: bot API unavailable");
  }
  return { bytes, contentType, fileName: path.split("/").at(-1) ?? "photo" };
}

function validatedSignedStorageUrl(signedUrl: unknown): string {
  if (typeof signedUrl !== "string") throw new BotApiHttpError(503, "Service Unavailable: bot API unavailable");
  let parsed: URL;
  try { parsed = new URL(signedUrl); } catch {
    throw new BotApiHttpError(503, "Service Unavailable: bot API unavailable");
  }
  if (parsed.protocol !== "https:" || parsed.username || parsed.password || parsed.hash) {
    throw new BotApiHttpError(503, "Service Unavailable: bot API unavailable");
  }
  return parsed.href;
}

async function signedPhotoUrl(path: string, expiresIn: number): Promise<string> {
  const client = createServiceRoleClient();
  if (!client) return unavailable();
  const { data, error } = await client.storage.from(BOT_API_MEDIA_BUCKET).createSignedUrl(path, expiresIn);
  if (error) {
    if (storageStatus(error) === 404) throw new BotApiHttpError(404, "Not Found");
    throw new BotApiHttpError(503, "Service Unavailable: bot API unavailable");
  }
  return validatedSignedStorageUrl(data?.signedUrl);
}

async function signedPhotoUploadUrl(path: string): Promise<string> {
  const client = createServiceRoleClient();
  if (!client) return unavailable();
  const { data, error } = await client.storage.from(BOT_API_MEDIA_BUCKET)
    .createSignedUploadUrl(path, { upsert: false });
  if (error) throw new BotApiHttpError(503, "Service Unavailable: bot API unavailable");
  return validatedSignedStorageUrl(data?.signedUrl);
}

const defaultBindings: BotApiServiceBindings = {
  uploadPhoto: (path, photo) => uploadObject(path, photo.bytes, photo.mimeType),
  deletePhoto,
  signPhoto: signedPhotoUrl,
};

export const defaultBotApiObjectStore: BotApiObjectStore = {
  upload: uploadObject,
  delete: deletePhoto,
  download: downloadPhoto,
  signUrl: signedPhotoUrl,
  signUploadUrl: signedPhotoUploadUrl,
};

function canonical(value: unknown): string {
  if (value === null || typeof value === "boolean" || typeof value === "string") return JSON.stringify(value);
  if (typeof value === "number") {
    if (!Number.isSafeInteger(value)) throw new BotApiHttpError(400, "Bad Request: invalid parameters");
    return JSON.stringify(value);
  }
  if (Array.isArray(value)) return `[${value.map(canonical).join(",")}]`;
  if (typeof value === "object") {
    return `{${Object.entries(value as Record<string, unknown>)
      .filter(([, child]) => child !== undefined)
      .sort(([left], [right]) => left < right ? -1 : left > right ? 1 : 0)
      .map(([key, child]) => `${JSON.stringify(key)}:${canonical(child)}`)
      .join(",")}}`;
  }
  throw new BotApiHttpError(400, "Bad Request: invalid parameters");
}

export interface BotApiService {
  authenticate(token: ParsedBotToken, clientIp?: string): Promise<BotApiAuthentication>;
  botUser(auth: BotApiAuthentication): Promise<unknown>;
  setWebhook(auth: BotApiAuthentication, input: {
    url: string;
    secret_token?: string;
    allowed_updates: readonly string[];
    drop_pending_updates?: boolean;
    max_connections: number;
  }): Promise<boolean>;
  getWebhookInfo(auth: BotApiAuthentication): Promise<BotApiWebhookInfo>;
  setChatChips?(auth: BotApiAuthentication, input: {
    expectedAppVersionId: string;
    chatId: number;
    chips: readonly Record<string, unknown>[];
    contentSha256: string;
    expectedRevision: number | null;
    expectedBindingRevision?: number | null;
    expiresAt: string | null;
  }): Promise<{ revision: number; unchanged: boolean }>;
  preflightSend(auth: BotApiAuthentication, method: "sendMessage" | "sendPhoto" | "sendChatAction",
    chatId: number, idempotencyKey: string | undefined,
    fingerprintInput: Record<string, unknown>, beforeRateCharge?: () => void): Promise<BotApiSendPreflight>;
  reserve(auth: BotApiAuthentication, method: "sendMessage" | "sendPhoto" | "sendChatAction",
    input: Record<string, unknown>, idempotencyKey: string | undefined,
    fingerprintInput: Record<string, unknown>, preflight?: BotApiSendPreflight): Promise<BotApiReservation>;
  preparePhoto(auth: BotApiAuthentication, chatId: number, photo: NormalizedBotApiPhoto): Promise<PreparedBotApiPhoto>;
  discardPhoto(photo: PreparedBotApiPhoto): Promise<void>;
  getFile(auth: BotApiAuthentication, fileId: string): Promise<BotApiFile>;
  signedPhotoUrl(path: string, expectedAppId?: string): Promise<string>;
  issueToken(input: { appId: string; expiresAt: string | null; keyId: string; digest: string }): Promise<unknown>;
  rotateToken(input: {
    appId: string;
    predecessorKeyId: string;
    keyId: string;
    digest: string;
    expiresAt: string | null;
    revokePredecessorAt: string | null;
  }): Promise<unknown>;
  revokeToken(appId: string, keyId: string): Promise<boolean>;
  pauseEndpoint(appId: string, reason: string): Promise<unknown>;
  resumeEndpoint(appId: string, reason: string): Promise<unknown>;
  dropDelivery(appId: string, deliveryId: string, reason: string): Promise<unknown>;
  replayDelivery(appId: string, deliveryId: string, reason: string): Promise<unknown>;
  healthSummary(appId: string): Promise<BotApiHealthSummary>;
}

async function enforceRateLimit(
  rpc: BotApiRpcAdapter,
  appId: string,
  bucket: "token_api" | "chat_send" | "chat_action" | "chat_chips" | "webhook_config",
  subject: string,
): Promise<void> {
  const result = await rpc.rateLimitCheck(appId, bucket, subject, 1);
  if (!result.allowed) throw new BotApiHttpError(429, "Too Many Requests", Math.max(1, result.retry_after));
}

function publicReservation(
  method: "sendMessage" | "sendPhoto" | "sendChatAction",
  reservation: { message?: unknown; duplicate: boolean },
): BotApiReservation {
  if (method === "sendChatAction") return { result: true, duplicate: reservation.duplicate };
  const message = BotApiMessageSchema.safeParse(reservation.message);
  if (!message.success) throw new BotApiHttpError(503, "Service Unavailable: bot API unavailable");
  return { result: message.data, duplicate: reservation.duplicate };
}

async function duplicateRetainsDifferentPhoto(
  rpc: BotApiRpcAdapter,
  appId: string,
  reservation: BotApiReservation,
  input: Record<string, unknown>,
): Promise<boolean> {
  const result = reservation.result;
  if (!reservation.duplicate || result === true || !result.photo) return false;
  const prepared = BotApiOutboundPhotoInputSchema.array().min(1).max(4).safeParse(input.photo_sizes);
  if (!prepared.success) return false;
  try {
    const retained = await Promise.all(result.photo.map(photo => rpc.mediaFetch(appId, photo.file_id)));
    if (retained.some(photo => photo.app_id !== appId)) return false;
    const retainedRefs = new Set(retained.map(photo => photo.object_ref));
    return prepared.data.every(photo => !retainedRefs.has(photo.object_ref));
  } catch {
    // The duplicate is durable, but an ambiguous media read cannot prove which
    // object it retained. Preserve the upload for the orphan sweeper.
    return false;
  }
}

export function createBotApiService(
  rpc: BotApiRpcAdapter = createBotApiRpcAdapter(),
  bindings: BotApiServiceBindings = defaultBindings,
): BotApiService {
  const preflightSend: BotApiService["preflightSend"] = async (
    auth,
    method,
    chatId,
    idempotencyKey,
    fingerprintInput,
    beforeRateCharge,
  ) => {
    if (typeof chatId !== "number") throw new BotApiHttpError(400, "Bad Request: chat not found");
    const requestSha256 = createHash("sha256").update(canonical(fingerprintInput)).digest("hex");
    if (idempotencyKey) {
      const existing = await rpc.outboundIdempotencyLookup(auth.app_id, idempotencyKey, requestSha256);
      if (existing) {
        return { method, chatId, idempotencyKey, requestSha256,
          duplicate: publicReservation(method, existing) };
      }
    }
    beforeRateCharge?.();
    const context = await rpc.chatResolve(auth.app_id, chatId);
    await enforceRateLimit(rpc, auth.app_id, method === "sendChatAction" ? "chat_action" : "chat_send", String(chatId));
    return { method, chatId, idempotencyKey, requestSha256, duplicate: null,
      roomRef: context.room_ref, deviceGeneration: context.device_generation };
  };
  return {
    async authenticate(token, clientIp) {
      let auth: BotApiAuthentication;
      try {
        auth = await rpc.tokenAuthenticate(token.keyId, token.digest);
      } catch (error) {
        if (!(error instanceof BotApiHttpError) || error.status !== 401) throw error;
        // Charge the source bucket before creating a key-id row. This caps an
        // attacker's distinct-key writes per trusted IP; direct traffic shares
        // the conservative "unknown" source bucket instead of bypassing it.
        const ip = await rpc.failedTokenRateLimitCheck("failed_token_ip", clientIp ?? "unknown", 1);
        if (!ip.allowed) throw new BotApiHttpError(429, "Too Many Requests", Math.max(1, ip.retry_after));
        const key = await rpc.failedTokenRateLimitCheck("failed_token_key", token.keyId, 1);
        if (!key.allowed) throw new BotApiHttpError(429, "Too Many Requests", Math.max(1, key.retry_after));
        throw error;
      }
      await enforceRateLimit(rpc, auth.app_id, "token_api", auth.key_id);
      return auth;
    },
    async botUser(auth) {
      const id = await rpc.pairwiseId(auth.app_id, "bot", `bot:${auth.bot_id}`);
      return { id, is_bot: true, first_name: "Atum bot" };
    },
    async setWebhook(auth, input) {
      await enforceRateLimit(rpc, auth.app_id, "webhook_config", auth.key_id);
      const context = await rpc.webhookInfo(auth.app_id);
      const removing = input.url === "";
      await rpc.webhookSet({
        appId: auth.app_id,
        expectedEpoch: context.config_epoch,
        url: removing ? null : input.url,
        secretToken: removing ? null : input.secret_token!,
        allowedUpdates: input.allowed_updates,
        dropPending: input.drop_pending_updates ?? false,
        maxConnections: input.max_connections,
      });
      return true;
    },
    async getWebhookInfo(auth) {
      const read = await rpc.webhookInfo(auth.app_id);
      const parsed = BotApiWebhookInfoSchema.safeParse(read.info);
      if (!parsed.success) throw new BotApiHttpError(503, "Service Unavailable: bot API unavailable");
      return parsed.data;
    },
    async setChatChips(auth, input) {
      if (!rpc.chatChipsSet) throw new BotApiHttpError(503, "Service Unavailable: bot API unavailable");
      await enforceRateLimit(rpc, auth.app_id, "chat_chips", String(input.chatId));
      const committed = await rpc.chatChipsSet({
        appId: auth.app_id,
        expectedAppVersionId: input.expectedAppVersionId,
        chatId: input.chatId,
        chips: input.chips,
        contentSha256: input.contentSha256,
        expectedRevision: input.expectedRevision,
        expectedBindingRevision: input.expectedBindingRevision ?? null,
        expiresAt: input.expiresAt,
      });
      if (committed.conflict) {
        const description = committed.conflict_reason === "binding_revision_mismatch"
          ? "Conflict: binding_revision_mismatch"
          : "Conflict: revision_mismatch";
        let source: "set" | "dismiss" | undefined;
        if (committed.conflict_reason === "revision_mismatch" && committed.revision > 0
          && isBotApiChipRefreshEmitEnabled() && rpc.chatChipsRevisionSource) {
          try {
            const { info } = await rpc.webhookInfo(auth.app_id);
            if (info.allowed_updates.some(kind => kind === "chip_refresh")) {
              const current = await rpc.chatChipsRevisionSource(auth.app_id, input.expectedAppVersionId, input.chatId);
              if (current.revision === committed.revision && current.binding_revision === committed.binding_revision
                && (current.source === "set" || current.source === "dismiss")) source = current.source;
            }
          } catch {
            // The original conflict remains authoritative if attribution is unavailable.
          }
        }
        throw new BotApiHttpError(409, description, undefined, committed.revision, committed.binding_revision, source);
      }
      return { revision: committed.revision, unchanged: committed.unchanged };
    },
    preflightSend,
    async reserve(auth, method, input, idempotencyKey, fingerprintInput, suppliedPreflight) {
      const chatId = input.chat_id;
      if (typeof chatId !== "number") throw new BotApiHttpError(400, "Bad Request: chat not found");
      const prepared = suppliedPreflight ?? await preflightSend(auth, method, chatId, idempotencyKey, fingerprintInput);
      if (prepared.method !== method || prepared.chatId !== chatId || prepared.idempotencyKey !== idempotencyKey
        || !prepared.roomRef || !prepared.deviceGeneration) {
        if (prepared.duplicate) return prepared.duplicate;
        throw new BotApiHttpError(503, "Service Unavailable: bot API unavailable");
      }
      const reservation = await rpc.outboundReserve({
        appId: auth.app_id,
        botId: auth.bot_id,
        chatId,
        roomRef: prepared.roomRef,
        method,
        request: input,
        requestSha256: prepared.requestSha256,
        idempotencyKey: idempotencyKey ?? null,
        deviceGeneration: prepared.deviceGeneration,
      });
      const result = publicReservation(method, reservation);
      if (method === "sendPhoto" && await duplicateRetainsDifferentPhoto(rpc, auth.app_id, result, input)) {
        return { ...result, discardPreparedPhoto: true };
      }
      return result;
    },
    async preparePhoto(auth, chatId, photo) {
      const path = `bot-api-objects/${auth.app_id}/${chatId}/${randomBytes(24).toString("base64url")}.${photo.extension}`;
      await bindings.uploadPhoto(path, photo);
      const descriptor = BotApiOutboundPhotoInputSchema.safeParse({
        object_ref: path,
        sha256: photo.sha256,
        mime: photo.mimeType,
        size: photo.bytes.byteLength,
        width: photo.width,
        height: photo.height,
      });
      if (!descriptor.success) {
        await bindings.deletePhoto(path).catch(() => undefined);
        throw new BotApiHttpError(503, "Service Unavailable: bot API unavailable");
      }
      return { descriptor: descriptor.data, storagePath: path };
    },
    discardPhoto: (photo) => bindings.deletePhoto(photo.storagePath),
    async getFile(auth, fileId) {
      const media = await rpc.mediaFetch(auth.app_id, fileId);
      const parsed = BotApiFileSchema.safeParse({
        file_id: media.file_id,
        file_unique_id: media.file_unique_id,
        file_size: media.file_size,
        file_path: media.file_path,
      });
      if (!parsed.success) throw new BotApiHttpError(503, "Service Unavailable: bot API unavailable");
      return parsed.data;
    },
    async signedPhotoUrl(path, expectedAppId) {
      const media = await rpc.mediaResolvePath(path);
      if (expectedAppId && media.app_id !== expectedAppId) throw new BotApiHttpError(404, "Not Found");
      return bindings.signPhoto(media.object_ref, BOT_API_SIGNED_MEDIA_URL_TTL_SECONDS);
    },
    async issueToken(input) {
      await rpc.appRegister(input.appId);
      return rpc.tokenPut({
        appId: input.appId,
        keyId: input.keyId,
        digest: input.digest,
        expiresAt: input.expiresAt,
        predecessorKeyId: null,
        revokePredecessorAt: null,
      });
    },
    async rotateToken(input) {
      return rpc.tokenPut({
        appId: input.appId,
        keyId: input.keyId,
        digest: input.digest,
        expiresAt: input.expiresAt,
        predecessorKeyId: input.predecessorKeyId,
        revokePredecessorAt: input.revokePredecessorAt,
      });
    },
    revokeToken: (appId, keyId) => rpc.tokenRevoke(appId, keyId),
    pauseEndpoint: (appId, reason) => rpc.operatorPause(appId, reason),
    resumeEndpoint: (appId, reason) => rpc.operatorResume(appId, reason),
    dropDelivery: (appId, deliveryId, reason) => rpc.operatorDrop(appId, deliveryId, reason),
    replayDelivery: (appId, deliveryId, reason) => rpc.operatorReplay(appId, deliveryId, reason),
    async healthSummary(appId) {
      const summary = await rpc.health(appId);
      const parsed = BotApiHealthSummarySchema.safeParse(summary);
      if (!parsed.success) throw new BotApiHttpError(503, "Service Unavailable: bot API unavailable");
      return parsed.data;
    },
  };
}
