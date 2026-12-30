import { createHash, randomUUID } from "node:crypto";
import type { SupabaseClient } from "@supabase/supabase-js";
import {
  LookPackGallerySchema,
  LookPackPublishedSchema,
  decodeLookPack,
  type LookPackPublished,
} from "@atum/protocol";
import type { BuildLookPackOptions, BuildLookPackResult, LookPackBlob, LookPackUpload } from "./pipeline.ts";

export const LOOK_ASSET_BUCKET = "look-assets";
const SHA256 = /^[a-f0-9]{64}$/u;

interface LookPackStatus {
  pack_id: string;
  next_version: number;
  published: LookPackPublished | null;
  pending: { version: number; state: "pending_review" | "rejected"; problems: unknown[] } | null;
}

function dataObject(value: unknown): Record<string, unknown> | null {
  return value !== null && typeof value === "object" && !Array.isArray(value) ? value as Record<string, unknown> : null;
}

async function verifiedExistingBlob(client: SupabaseClient, blob: LookPackBlob): Promise<boolean> {
  const { data, error } = await client.storage.from(LOOK_ASSET_BUCKET).download(blob.sha256);
  if (error || !data) return false;
  const bytes = Buffer.from(await data.arrayBuffer());
  return bytes.byteLength === blob.bytes.byteLength && createHash("sha256").update(bytes).digest("hex") === blob.sha256;
}

async function storeBlob(client: SupabaseClient, blob: LookPackBlob) {
  const { error } = await client.storage.from(LOOK_ASSET_BUCKET).upload(blob.sha256, Buffer.from(blob.bytes), {
    upsert: false,
    contentType: blob.mime,
    cacheControl: "31536000",
  });
  if (error && !await verifiedExistingBlob(client, blob)) throw new Error("look_asset_store_failed");
}

async function registerBlob(client: SupabaseClient, actor: string,
  publisher: { kind: "atum" } | { kind: "app"; app_id: string }, blob: LookPackBlob) {
  const { error } = await client.schema("atum").rpc("look_asset_register", {
    p_operator: actor,
    p_asset: {
      sha256: blob.sha256,
      canonical_sha256: blob.canonicalSha256,
      kind: blob.kind,
      mime: blob.mime,
      bytes: blob.bytes.byteLength,
      width: blob.width,
      height: blob.height,
      use: blob.use,
      publisher,
    },
  });
  if (error) throw new Error("look_asset_register_failed");
}

export async function readLookPackStatus(client: SupabaseClient,
  publisher: { kind: "atum" } | { kind: "app"; app_id: string }, key: string): Promise<LookPackStatus | null> {
  const { data, error } = await client.schema("atum").rpc("look_pack_status", {
    p_publisher_kind: publisher.kind,
    p_app_id: publisher.kind === "app" ? publisher.app_id : null,
    p_pack_key: key,
  });
  if (error) throw new Error("look_pack_status_failed");
  if (data === null) return null;
  const raw = dataObject(data);
  if (!raw || typeof raw.pack_id !== "string" || typeof raw.next_version !== "number") throw new Error("look_pack_status_invalid");
  const published = raw.published === null ? null : decodeLookPack(raw.published);
  if (raw.published !== null && !published) throw new Error("look_pack_status_invalid");
  return { pack_id: raw.pack_id, next_version: raw.next_version, published,
    pending: raw.pending && typeof raw.pending === "object" ? raw.pending as LookPackStatus["pending"] : null };
}

export interface ImportLookPackOptions {
  registration?: BuildLookPackOptions["registration"];
  key: string;
  actor: string;
  publisher: { kind: "atum" } | { kind: "app"; app_id: string };
  submission: unknown;
  assets: Readonly<Record<string, LookPackUpload>>;
  replacementPending?: boolean;
  apply?: boolean;
}

export type ImportLookPackResult = BuildLookPackResult & { applied?: unknown };

/** The operator path is dry-run by default; `apply` uploads exact bytes, registers them, then submits one version. */
export async function importLookPack(client: SupabaseClient | null, options: ImportLookPackOptions): Promise<ImportLookPackResult> {
  const status = client ? await readLookPackStatus(client, options.publisher, options.key) : null;
  const packId = status?.pack_id ?? randomUUID();
  const version = status?.next_version ?? 1;
  const { buildLookPackPublished } = await import("./pipeline.ts");
  const built = await buildLookPackPublished(options.submission, {
    packId, version, registration: options.registration, publisher: options.publisher, assets: options.assets,
  });
  if (!built.success || !options.apply) return built;
  if (!client) throw new Error("look_pack_apply_requires_service");
  for (let i = 0; i < built.blobs.length; i += 4) {
    await Promise.all(built.blobs.slice(i, i + 4).map((blob) => storeBlob(client, blob)));
  }
  for (let i = 0; i < built.blobs.length; i += 4) {
    await Promise.all(built.blobs.slice(i, i + 4).map((blob) => registerBlob(client, options.actor, options.publisher, blob)));
  }
  const blobDigests = built.blobs.map(blob => blob.sha256).sort();
  const { data, error } = await client.schema("atum").rpc("look_pack_submit", {
    p_operator: options.actor,
    p_publisher_kind: options.publisher.kind,
    p_app_id: options.publisher.kind === "app" ? options.publisher.app_id : null,
    p_pack_key: options.key,
    p_submission: options.submission,
    p_published: built.published,
    p_asset_digests: [...built.canonicalAssetDigests],
    p_blob_digests: blobDigests,
    p_replacement_pending: options.replacementPending ?? false,
  });
  if (error) throw new Error("look_pack_submit_failed");
  return { ...built, applied: data };
}

export async function readAppLooks(client: SupabaseClient, appIds: readonly string[],
  onInvalid: (appId: string | null) => void = () => {}): Promise<Map<string, LookPackPublished>> {
  const ids = [...new Set(appIds)].sort();
  if (ids.length === 0) return new Map();
  const { data, error } = await client.schema("atum").rpc("look_pack_for_apps", { p_app_ids: ids });
  if (error) throw new Error("look_pack_catalog_unavailable");
  const result = new Map<string, LookPackPublished>();
  if (!Array.isArray(data)) {
    for (const appId of ids) onInvalid(appId);
    return result;
  }
  const requested = new Set(ids);
  for (const row of data) {
    const raw = dataObject(row);
    const look = decodeLookPack(raw?.look);
    const appId = typeof raw?.app_id === "string" ? raw.app_id : null;
    if (!appId || !requested.has(appId) || !look || look.publisher.kind !== "app" || look.publisher.app_id !== appId) {
      onInvalid(appId);
      continue;
    }
    result.set(appId, look);
  }
  return result;
}

export async function readLookGallery(client: SupabaseClient) {
  const { data, error } = await client.schema("atum").rpc("look_gallery");
  if (error) throw new Error("look_gallery_unavailable");
  const raw = dataObject(data);
  if (!raw || !Array.isArray(raw.items)) throw new Error("look_gallery_invalid");
  const items: LookPackPublished[] = [];
  for (const item of raw.items) {
    const parsed = LookPackPublishedSchema.safeParse(item);
    if (parsed.success) {
      items.push(parsed.data);
      continue;
    }
    const pack = dataObject(item)?.pack_id;
    const safePack = typeof pack === "string" && /^[a-f0-9-]{36}$/iu.test(pack) ? pack : "unknown";
    console.warn(`[looks] gallery_omitted pack=${safePack} reason=look_invalid`);
  }
  return LookPackGallerySchema.parse({ profile: raw.profile, items });
}

export async function resolveLookAsset(client: SupabaseClient, sha256: string) {
  if (!SHA256.test(sha256)) return null;
  const { data, error } = await client.schema("atum").rpc("look_asset_resolve", { p_sha256: sha256 });
  if (error) throw new Error("look_asset_unavailable");
  const raw = dataObject(data);
  if (!raw || raw.sha256 !== sha256 || typeof raw.mime !== "string" || typeof raw.bytes !== "number"
    || typeof raw.storage_path !== "string" || raw.storage_path !== sha256) return null;
  return raw as { sha256: string; mime: "image/svg+xml" | "image/webp" | "image/png"; bytes: number;
    width: number; height: number; storage_path: string };
}

export async function readStoredLookAsset(client: SupabaseClient, sha256: string) {
  const metadata = await resolveLookAsset(client, sha256);
  if (!metadata) return null;
  const { data, error } = await client.storage.from(LOOK_ASSET_BUCKET).download(metadata.storage_path);
  if (error || !data) throw new Error("look_asset_unavailable");
  const bytes = Buffer.from(await data.arrayBuffer());
  const actualSha256 = createHash("sha256").update(bytes).digest("hex");
  if (bytes.byteLength !== metadata.bytes || actualSha256 !== sha256) {
    console.error(`[looks] asset_integrity_failed sha256=${sha256} expected_bytes=${metadata.bytes} actual_bytes=${bytes.byteLength}`);
    throw new Error("look_asset_digest_mismatch");
  }
  return { metadata, bytes };
}

export async function reviewLookPack(client: SupabaseClient, actor: string, input: {
  packId: string; version: number; decision: "approve" | "reject"; reason?: "imagery_not_allowed" | "imagery_misleading" | "imagery_quality";
}) {
  const { data, error } = await client.schema("atum").rpc("look_pack_review", {
    p_operator: actor, p_pack_id: input.packId, p_version: input.version, p_decision: input.decision,
    p_reason: input.decision === "reject" ? input.reason ?? null : null,
  });
  if (error) throw rpcFailure("look_pack_review_failed", error);
  return data;
}

export async function withdrawLookPack(client: SupabaseClient, actor: string, packId: string) {
  const { data, error } = await client.schema("atum").rpc("look_pack_withdraw", { p_operator: actor, p_pack_id: packId });
  if (error) throw rpcFailure("look_pack_withdraw_failed", error);
  return data;
}

export async function readPendingLookPackReviews(client: SupabaseClient) {
  const { data, error } = await client.schema("atum").rpc("look_pack_pending_reviews");
  if (error || !Array.isArray(data)) throw new Error("look_pack_reviews_unavailable");
  return data;
}

function rpcFailure(message: string, error: { code?: string }) {
  const failure = new Error(message) as Error & { code?: string };
  if (typeof error.code === "string") failure.code = error.code;
  return failure;
}

export function assertPublishedLook(value: unknown): LookPackPublished { return LookPackPublishedSchema.parse(value); }
