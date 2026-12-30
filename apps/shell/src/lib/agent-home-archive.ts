import "server-only";

import { createHash, hkdfSync } from "node:crypto";
import { z } from "zod";
import { CloudAuthorityError } from "./cloud-execution-authority.ts";
import { MatrixAuthorityError, type Rpc } from "./matrix-authority.ts";
import { createServiceRoleClient } from "./supabase/service.ts";

export const AGENT_HOME_ARCHIVE_BUCKET = "atum-messaging-v1";
export const AGENT_HOME_ARCHIVE_MAX_BYTES = 2_147_483_648;
export const AGENT_HOME_ARCHIVE_UPLOAD_TTL_SECONDS = 90;
export const AGENT_HOME_ARCHIVE_DOWNLOAD_TTL_SECONDS = 90;
export const AGENT_HOME_SEALING_ROOT_VERSION = 1;
export const AGENT_HOME_TUS_CHUNK_BYTES = 6 * 1024 * 1024;

const uuid = z.string().uuid();
const sha256 = z.string().regex(/^[a-f0-9]{64}$/u);
const storagePath = z.string().regex(/^agent-home\/v2[.]1\/[0-9a-f-]{36}\/[0-9a-f-]{36}\/[0-9a-f-]{36}\/generations\/[1-9][0-9]{0,15}\/[0-9a-f-]{36}[.][0-9a-f-]{36}[.]sealed$/u);

const uploadBindingSchema = z.discriminatedUnion("outcome", [
  z.object({
    outcome: z.literal("upload"), homeId: uuid, checkpointId: uuid,
    generation: z.number().int().positive(), bucket: z.literal(AGENT_HOME_ARCHIVE_BUCKET),
    path: storagePath, uploadToken: uuid, uploadExpiresAt: z.number().int().positive(),
    rootVersion: z.literal(AGENT_HOME_SEALING_ROOT_VERSION),
  }).strict(),
  z.object({
    outcome: z.literal("stored"), homeId: uuid, checkpointId: uuid,
    generation: z.number().int().positive(), bucket: z.literal(AGENT_HOME_ARCHIVE_BUCKET),
    path: storagePath, bytes: z.number().int().positive().max(AGENT_HOME_ARCHIVE_MAX_BYTES),
    sha256, manifestSha256: sha256.optional(), rootVersion: z.literal(AGENT_HOME_SEALING_ROOT_VERSION),
  }).strict(),
  z.object({ outcome: z.literal("busy"),
    retryAfterSeconds: z.number().int().min(1).max(AGENT_HOME_ARCHIVE_UPLOAD_TTL_SECONDS) }).strict(),
  z.object({ outcome: z.literal("conflict") }).strict(),
]);

const finalizedSchema = z.object({
  outcome: z.literal("stored"), bytes: z.number().int().positive().max(AGENT_HOME_ARCHIVE_MAX_BYTES),
  sha256, rootVersion: z.literal(AGENT_HOME_SEALING_ROOT_VERSION),
}).strict();

const readBindingSchema = z.object({
  homeId: uuid, checkpointId: uuid, generation: z.number().int().positive(),
  bucket: z.literal(AGENT_HOME_ARCHIVE_BUCKET), path: storagePath,
  bytes: z.number().int().positive().max(AGENT_HOME_ARCHIVE_MAX_BYTES),
  sha256, manifestSha256: sha256, rootVersion: z.literal(AGENT_HOME_SEALING_ROOT_VERSION),
}).strict();

interface StorageBucket {
  createSignedUploadUrl(path: string, options: { upsert: boolean }): Promise<{
    data: { signedUrl: string; token: string; path: string } | null; error: unknown | null;
  }>;
  createSignedUrl(path: string, expiresIn: number, options: { download: boolean }): Promise<{
    data: { signedUrl: string } | null; error: unknown | null;
  }>;
  info(path: string): Promise<{ data: { size?: number } | null; error: unknown | null }>;
}

interface StorageClient { storage: { from(bucket: string): StorageBucket } }

export interface AgentHomeArchiveOptions {
  rpc: Rpc;
  createClient?: () => StorageClient | null;
  sealingRoot?: () => string | undefined;
  storageOrigin?: () => string | undefined;
}

export interface AgentHomeArchiveBegin { checkpointId: string; byteSize: number }
export interface AgentHomeArchiveFinalize extends AgentHomeArchiveBegin {
  uploadToken: string;
  archiveSha256: string;
}

export interface AgentHomeArchive {
  key(owner: string, agent: string, homeId: string): Promise<{
    v: 1; rootVersion: 1; homeId: string; keyId: string; key: string;
  }>;
  begin(owner: string, agent: string, deviceServiceId: string, generation: number,
    input: AgentHomeArchiveBegin): Promise<Record<string, unknown>>;
  finalize(owner: string, agent: string, deviceServiceId: string, generation: number,
    input: AgentHomeArchiveFinalize): Promise<{ outcome: "stored"; bytes: number; sha256: string; rootVersion: 1 }>;
  download(owner: string, agent: string, deviceServiceId: string, generation: number): Promise<{
    url: string; expiresAt: number; bytes: number; sha256: string; manifestSha256: string; rootVersion: 1;
  }>;
}

export interface AgentHomeCloudArchive extends AgentHomeArchive {
  cloudCheckpointBegin(owner: string, agent: string, checkpointId: string, generation: number,
    byteSize: number): Promise<Record<string, unknown>>;
  cloudCheckpointFinalize(owner: string, agent: string, checkpointId: string, generation: number,
    input: { uploadToken: string; byteSize: number; archiveSha256: string }): Promise<{
      outcome: "stored"; bytes: number; sha256: string; rootVersion: 1;
    }>;
  cloudBegin(owner: string, agent: string, moveId: string, generation: number,
    byteSize: number): Promise<Record<string, unknown>>;
  cloudFinalize(owner: string, agent: string, moveId: string, generation: number,
    input: { uploadToken: string; byteSize: number; archiveSha256: string }): Promise<{
      outcome: "stored"; bytes: number; sha256: string; manifestSha256: string; rootVersion: 1;
    }>;
  cloudDownload(owner: string, agent: string, moveId: string, generation: number): Promise<{
    url: string; expiresAt: number; bytes: number; sha256: string; manifestSha256: string; rootVersion: 1;
  }>;
}

function service(options: AgentHomeArchiveOptions): StorageClient {
  const client = (options.createClient ?? createServiceRoleClient)();
  if (!client) throw new CloudAuthorityError(503, "not_configured");
  return client;
}

function rootKey(options: AgentHomeArchiveOptions): { version: 1; material: Buffer } {
  const encoded = (options.sealingRoot ?? (() => process.env.ATUM_AGENT_HOME_SEALING_ROOT))();
  if (!encoded || !/^[A-Za-z0-9_-]{44}$/u.test(encoded)) throw new CloudAuthorityError(503, "not_configured");
  const material = Buffer.from(encoded, "base64url");
  if (material.byteLength !== 33 || material[0] !== AGENT_HOME_SEALING_ROOT_VERSION) {
    throw new CloudAuthorityError(503, "not_configured");
  }
  return { version: AGENT_HOME_SEALING_ROOT_VERSION, material };
}

export function deriveAgentHomeSealKey(rootMaterial: Uint8Array, owner: string, agent: string, homeId: string): Buffer {
  if (rootMaterial.byteLength !== 33 || rootMaterial[0] !== AGENT_HOME_SEALING_ROOT_VERSION
    || !uuid.safeParse(owner).success || !uuid.safeParse(agent).success || !uuid.safeParse(homeId).success) {
    throw new CloudAuthorityError(503, "binding_invalid");
  }
  const root = Buffer.from(rootMaterial).subarray(1);
  const salt = Buffer.from(`atum.agent-home/2.1\0seal-root\0${rootMaterial[0]}\0${homeId}`, "utf8");
  const info = Buffer.from(`owner_agent_home\0${rootMaterial[0]}\0${owner}\0${agent}\0${homeId}`, "utf8");
  return Buffer.from(hkdfSync("sha256", root, salt, info, 32));
}

export function agentHomeSealKeyId(rootVersion: number, owner: string, agent: string, homeId: string): string {
  if (rootVersion !== AGENT_HOME_SEALING_ROOT_VERSION
    || !uuid.safeParse(owner).success || !uuid.safeParse(agent).success || !uuid.safeParse(homeId).success) {
    throw new CloudAuthorityError(503, "binding_invalid");
  }
  return createHash("sha256").update(Buffer.from([rootVersion]))
    .update(`atum.agent-home/2.1\0owner_agent_home\0${owner}\0${agent}\0${homeId}`, "utf8").digest("base64url");
}

function conflict(reason: string, retryAfterSeconds = 1): MatrixAuthorityError {
  return new MatrixAuthorityError(409, undefined, retryAfterSeconds, undefined, reason as never);
}

function tusEndpoint(options: AgentHomeArchiveOptions, signedUrl: string): string {
  const configured = options.storageOrigin?.();
  const origin = new URL(configured || signedUrl);
  if (!configured && /[.]supabase[.]co$/u.test(origin.hostname) && !/[.]storage[.]supabase[.]co$/u.test(origin.hostname)) {
    origin.hostname = origin.hostname.replace(/[.]supabase[.]co$/u, ".storage.supabase.co");
  }
  origin.pathname = "/storage/v1/upload/resumable/sign";
  origin.search = "";
  origin.hash = "";
  return origin.toString();
}

export function agentHomeArchive(options: AgentHomeArchiveOptions): AgentHomeCloudArchive {
  return {
    async key(owner, agent, homeId) {
      const root = rootKey(options);
      const key = deriveAgentHomeSealKey(root.material, owner, agent, homeId);
      return { v: 1, rootVersion: root.version, homeId,
        keyId: agentHomeSealKeyId(root.version, owner, agent, homeId), key: key.toString("base64url") };
    },

    async begin(owner, agent, deviceServiceId, generation, input) {
      const binding = uploadBindingSchema.safeParse(await options.rpc("agent_home_checkpoint_archive_upload_begin", {
        p_owner: owner, p_agent: agent, p_device_service: deviceServiceId, p_generation: generation,
        p_checkpoint: input.checkpointId, p_byte_size: input.byteSize,
      }));
      if (!binding.success) throw new CloudAuthorityError(503, "binding_invalid");
      if (binding.data.outcome === "busy") throw conflict("agent_home_archive_upload_busy", binding.data.retryAfterSeconds);
      if (binding.data.outcome === "conflict") throw conflict("agent_home_archive_conflict");
      if (binding.data.outcome === "stored") return { outcome: "stored", checkpointId: binding.data.checkpointId,
        generation: binding.data.generation, bytes: binding.data.bytes, sha256: binding.data.sha256,
        rootVersion: binding.data.rootVersion };

      const minted = await service(options).storage.from(binding.data.bucket)
        .createSignedUploadUrl(binding.data.path, { upsert: false });
      if (minted.error || !minted.data?.token) throw new CloudAuthorityError(503, "archive_store_unavailable");
      return { outcome: "upload", checkpointId: binding.data.checkpointId, generation: binding.data.generation,
        rootVersion: binding.data.rootVersion, upload: { protocol: "tus", endpoint: tusEndpoint(options, minted.data.signedUrl),
          bucket: binding.data.bucket, path: binding.data.path, token: minted.data.token,
          attemptId: binding.data.uploadToken, expiresAt: binding.data.uploadExpiresAt,
          chunkBytes: AGENT_HOME_TUS_CHUNK_BYTES,
          headers: { "x-signature": minted.data.token, "x-upsert": "false" } } };
    },

    async finalize(owner, agent, deviceServiceId, generation, input) {
      const binding = uploadBindingSchema.safeParse(await options.rpc("agent_home_checkpoint_archive_upload_check", {
        p_owner: owner, p_agent: agent, p_device_service: deviceServiceId, p_generation: generation,
        p_checkpoint: input.checkpointId, p_upload_token: input.uploadToken, p_byte_size: input.byteSize,
      }));
      if (!binding.success) throw new CloudAuthorityError(503, "binding_invalid");
      if (binding.data.outcome === "busy") throw conflict("agent_home_archive_upload_busy", binding.data.retryAfterSeconds);
      if (binding.data.outcome === "conflict") throw conflict("agent_home_archive_conflict");
      if (binding.data.outcome === "stored") {
        if (binding.data.bytes !== input.byteSize || binding.data.sha256 !== input.archiveSha256) {
          throw conflict("agent_home_archive_changed_replay");
        }
        return { outcome: "stored", bytes: binding.data.bytes, sha256: binding.data.sha256,
          rootVersion: binding.data.rootVersion };
      }
      if (binding.data.outcome !== "upload" || binding.data.uploadToken !== input.uploadToken) {
        throw conflict("agent_home_archive_conflict");
      }
      const info = await service(options).storage.from(binding.data.bucket).info(binding.data.path);
      if (info.error || !info.data) throw conflict("agent_home_archive_upload_incomplete", 2);
      if (!Number.isSafeInteger(info.data.size) || info.data.size !== input.byteSize) {
        throw conflict("agent_home_archive_size_mismatch", 2);
      }
      const finalized = finalizedSchema.safeParse(await options.rpc("agent_home_checkpoint_archive_upload_complete", {
        p_owner: owner, p_agent: agent, p_device_service: deviceServiceId, p_generation: generation,
        p_checkpoint: input.checkpointId, p_upload_token: input.uploadToken,
        p_byte_size: input.byteSize, p_archive_sha256: input.archiveSha256,
      }));
      if (!finalized.success || finalized.data.bytes !== input.byteSize
        || finalized.data.sha256 !== input.archiveSha256) throw new CloudAuthorityError(503, "binding_invalid");
      return finalized.data;
    },

    async download(owner, agent, deviceServiceId, generation) {
      const binding = readBindingSchema.safeParse(await options.rpc("agent_home_checkpoint_archive_read", {
        p_owner: owner, p_agent: agent, p_device_service: deviceServiceId, p_generation: generation,
      }));
      if (!binding.success) throw new MatrixAuthorityError(404);
      const signed = await service(options).storage.from(binding.data.bucket)
        .createSignedUrl(binding.data.path, AGENT_HOME_ARCHIVE_DOWNLOAD_TTL_SECONDS, { download: true });
      if (signed.error || !signed.data?.signedUrl) throw new CloudAuthorityError(503, "archive_store_unavailable");
      return { url: signed.data.signedUrl, expiresAt: Date.now() + AGENT_HOME_ARCHIVE_DOWNLOAD_TTL_SECONDS * 1000,
        bytes: binding.data.bytes, sha256: binding.data.sha256, manifestSha256: binding.data.manifestSha256,
        rootVersion: binding.data.rootVersion };
    },

    async cloudBegin(owner, agent, moveId, generation, byteSize) {
      const binding = uploadBindingSchema.safeParse(await options.rpc("agent_home_cloud_archive_upload_begin", {
        p_owner: owner, p_agent: agent, p_move: moveId, p_generation: generation, p_byte_size: byteSize,
      }));
      if (!binding.success) throw new CloudAuthorityError(503, "binding_invalid");
      if (binding.data.outcome === "busy") throw conflict("agent_home_archive_upload_busy", binding.data.retryAfterSeconds);
      if (binding.data.outcome === "conflict") throw conflict("agent_home_archive_conflict");
      if (binding.data.outcome === "stored") return { outcome: "stored", checkpointId: binding.data.checkpointId,
        generation: binding.data.generation, bytes: binding.data.bytes, sha256: binding.data.sha256,
        rootVersion: binding.data.rootVersion };
      const minted = await service(options).storage.from(binding.data.bucket)
        .createSignedUploadUrl(binding.data.path, { upsert: false });
      if (minted.error || !minted.data?.token) throw new CloudAuthorityError(503, "archive_store_unavailable");
      return { outcome: "upload", checkpointId: binding.data.checkpointId, generation: binding.data.generation,
        rootVersion: binding.data.rootVersion, upload: { protocol: "tus", endpoint: tusEndpoint(options, minted.data.signedUrl),
          bucket: binding.data.bucket, path: binding.data.path, token: minted.data.token,
          attemptId: binding.data.uploadToken, expiresAt: binding.data.uploadExpiresAt,
          chunkBytes: AGENT_HOME_TUS_CHUNK_BYTES,
          headers: { "x-signature": minted.data.token, "x-upsert": "false" } } };
    },

    async cloudCheckpointBegin(owner, agent, checkpointId, generation, byteSize) {
      const binding = uploadBindingSchema.safeParse(await options.rpc("agent_home_cloud_checkpoint_archive_upload_begin", {
        p_owner: owner, p_agent: agent, p_checkpoint: checkpointId, p_generation: generation, p_byte_size: byteSize,
      }));
      if (!binding.success) throw new CloudAuthorityError(503, "binding_invalid");
      if (binding.data.outcome === "busy") throw conflict("agent_home_archive_upload_busy", binding.data.retryAfterSeconds);
      if (binding.data.outcome === "conflict") throw conflict("agent_home_archive_conflict");
      if (binding.data.outcome === "stored") return { outcome: "stored", checkpointId: binding.data.checkpointId,
        generation: binding.data.generation, bytes: binding.data.bytes, sha256: binding.data.sha256,
        rootVersion: binding.data.rootVersion };
      const minted = await service(options).storage.from(binding.data.bucket)
        .createSignedUploadUrl(binding.data.path, { upsert: false });
      if (minted.error || !minted.data?.token) throw new CloudAuthorityError(503, "archive_store_unavailable");
      return { outcome: "upload", checkpointId: binding.data.checkpointId, generation: binding.data.generation,
        rootVersion: binding.data.rootVersion, upload: { protocol: "tus", endpoint: tusEndpoint(options, minted.data.signedUrl),
          bucket: binding.data.bucket, path: binding.data.path, token: minted.data.token,
          attemptId: binding.data.uploadToken, expiresAt: binding.data.uploadExpiresAt,
          chunkBytes: AGENT_HOME_TUS_CHUNK_BYTES,
          headers: { "x-signature": minted.data.token, "x-upsert": "false" } } };
    },

    async cloudCheckpointFinalize(owner, agent, checkpointId, generation, input) {
      const binding = uploadBindingSchema.safeParse(await options.rpc("agent_home_cloud_checkpoint_archive_upload_check", {
        p_owner: owner, p_agent: agent, p_checkpoint: checkpointId, p_generation: generation,
        p_upload_token: input.uploadToken, p_byte_size: input.byteSize,
      }));
      if (!binding.success) throw new CloudAuthorityError(503, "binding_invalid");
      if (binding.data.outcome === "busy") throw conflict("agent_home_archive_upload_busy", binding.data.retryAfterSeconds);
      if (binding.data.outcome === "conflict") throw conflict("agent_home_archive_conflict");
      if (binding.data.outcome === "stored") {
        if (binding.data.bytes !== input.byteSize || binding.data.sha256 !== input.archiveSha256) {
          throw conflict("agent_home_archive_changed_replay");
        }
        return { outcome: "stored" as const, bytes: binding.data.bytes, sha256: binding.data.sha256,
          rootVersion: binding.data.rootVersion };
      }
      const info = await service(options).storage.from(binding.data.bucket).info(binding.data.path);
      if (info.error || !info.data || info.data.size !== input.byteSize) {
        throw conflict("agent_home_archive_upload_incomplete", 2);
      }
      const finalized = finalizedSchema.safeParse(
        await options.rpc("agent_home_cloud_checkpoint_archive_upload_complete", {
          p_owner: owner, p_agent: agent, p_checkpoint: checkpointId, p_generation: generation,
          p_upload_token: input.uploadToken, p_byte_size: input.byteSize, p_archive_sha256: input.archiveSha256,
        }),
      );
      if (!finalized.success || finalized.data.sha256 !== input.archiveSha256) {
        throw new CloudAuthorityError(503, "binding_invalid");
      }
      return finalized.data;
    },

    async cloudFinalize(owner, agent, moveId, generation, input) {
      const binding = uploadBindingSchema.safeParse(await options.rpc("agent_home_cloud_archive_upload_check", {
        p_owner: owner, p_agent: agent, p_move: moveId, p_generation: generation,
        p_upload_token: input.uploadToken, p_byte_size: input.byteSize,
      }));
      if (!binding.success) throw new CloudAuthorityError(503, "binding_invalid");
      if (binding.data.outcome === "busy") throw conflict("agent_home_archive_upload_busy", binding.data.retryAfterSeconds);
      if (binding.data.outcome === "conflict") throw conflict("agent_home_archive_conflict");
      if (binding.data.outcome === "stored") {
        if (binding.data.bytes !== input.byteSize || binding.data.sha256 !== input.archiveSha256) {
          throw conflict("agent_home_archive_changed_replay");
        }
        if (!binding.data.manifestSha256) throw new CloudAuthorityError(503, "binding_invalid");
        return { outcome: "stored" as const, bytes: binding.data.bytes, sha256: binding.data.sha256,
          manifestSha256: binding.data.manifestSha256, rootVersion: binding.data.rootVersion };
      }
      const info = await service(options).storage.from(binding.data.bucket).info(binding.data.path);
      if (info.error || !info.data || info.data.size !== input.byteSize) {
        throw conflict("agent_home_archive_upload_incomplete", 2);
      }
      const finalized = z.object({ outcome: z.literal("stored"),
        bytes: z.number().int().positive().max(AGENT_HOME_ARCHIVE_MAX_BYTES), sha256,
        manifestSha256: sha256, rootVersion: z.literal(AGENT_HOME_SEALING_ROOT_VERSION) }).strict().safeParse(
        await options.rpc("agent_home_cloud_archive_upload_complete", {
          p_owner: owner, p_agent: agent, p_move: moveId, p_generation: generation,
          p_upload_token: input.uploadToken, p_byte_size: input.byteSize, p_archive_sha256: input.archiveSha256,
        }),
      );
      if (!finalized.success || finalized.data.sha256 !== input.archiveSha256) {
        throw new CloudAuthorityError(503, "binding_invalid");
      }
      return finalized.data;
    },

    async cloudDownload(owner, agent, moveId, generation) {
      const binding = readBindingSchema.safeParse(await options.rpc("agent_home_cloud_archive_read", {
        p_owner: owner, p_agent: agent, p_move: moveId, p_generation: generation,
      }));
      if (!binding.success) throw new MatrixAuthorityError(404);
      const signed = await service(options).storage.from(binding.data.bucket)
        .createSignedUrl(binding.data.path, AGENT_HOME_ARCHIVE_DOWNLOAD_TTL_SECONDS, { download: true });
      if (signed.error || !signed.data?.signedUrl) throw new CloudAuthorityError(503, "archive_store_unavailable");
      return { url: signed.data.signedUrl, expiresAt: Date.now() + AGENT_HOME_ARCHIVE_DOWNLOAD_TTL_SECONDS * 1000,
        bytes: binding.data.bytes, sha256: binding.data.sha256, manifestSha256: binding.data.manifestSha256,
        rootVersion: binding.data.rootVersion };
    },
  };
}
