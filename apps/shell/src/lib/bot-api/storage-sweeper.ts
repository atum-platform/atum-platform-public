import "server-only";

import { z } from "zod";

import { createServiceRoleClient } from "@/lib/supabase/service";

export const BOT_API_STORAGE_BUCKET = "atum-messaging-v1";
export const BOT_API_STORAGE_SWEEP_BATCH_LIMIT = 1000;
export const BOT_API_STORAGE_SWEEP_SCHEDULE_UTC = "17 3 * * *";
export const BOT_API_STORAGE_RETENTION_DAYS = 31;

export const BOT_API_STORAGE_RETENTION_RECEIPT = Object.freeze({
  bucket: BOT_API_STORAGE_BUCKET,
  "bot-api-objects/": BOT_API_STORAGE_RETENTION_DAYS,
  "bot-api-ingress/": BOT_API_STORAGE_RETENTION_DAYS,
  batch_limit: BOT_API_STORAGE_SWEEP_BATCH_LIMIT,
  schedule_utc: BOT_API_STORAGE_SWEEP_SCHEDULE_UTC,
  mechanism: "vercel-cron-storage-api",
  migration: "0349",
} as const);

interface SupabaseResult<T> { data: T | null; error: unknown | null }

export interface BotApiStorageSweepClient {
  schema(name: "atum"): {
    rpc(name: string, args?: Record<string, unknown>): PromiseLike<SupabaseResult<unknown>>;
  };
  storage: {
    from(bucket: string): {
      remove(paths: string[]): PromiseLike<SupabaseResult<unknown>>;
    };
  };
}

const allowedPath = z.string().min(1).max(1024).refine(
  (path) => path.startsWith("bot-api-objects/") || path.startsWith("bot-api-ingress/"),
  "unexpected Bot API storage prefix",
);
const candidatePaths = z.array(allowedPath).max(BOT_API_STORAGE_SWEEP_BATCH_LIMIT);
const receipt = z.object({
  bucket: z.literal(BOT_API_STORAGE_RETENTION_RECEIPT.bucket),
  "bot-api-objects/": z.literal(BOT_API_STORAGE_RETENTION_RECEIPT["bot-api-objects/"]),
  "bot-api-ingress/": z.literal(BOT_API_STORAGE_RETENTION_RECEIPT["bot-api-ingress/"]),
  batch_limit: z.literal(BOT_API_STORAGE_RETENTION_RECEIPT.batch_limit),
  schedule_utc: z.literal(BOT_API_STORAGE_RETENTION_RECEIPT.schedule_utc),
  mechanism: z.literal(BOT_API_STORAGE_RETENTION_RECEIPT.mechanism),
  migration: z.literal(BOT_API_STORAGE_RETENTION_RECEIPT.migration),
}).strict();

function configuredClient(client?: BotApiStorageSweepClient | null): BotApiStorageSweepClient {
  const configured = client === undefined
    ? createServiceRoleClient() as unknown as BotApiStorageSweepClient | null
    : client;
  if (!configured) throw new Error("bot_api_storage_sweeper_not_configured");
  return configured;
}

export async function runBotApiStorageSweep(client?: BotApiStorageSweepClient | null) {
  const service = configuredClient(client);
  const selected = await service.schema("atum").rpc("bot_api_storage_sweep_candidates", {
    p_limit: BOT_API_STORAGE_SWEEP_BATCH_LIMIT,
  });
  if (selected.error) throw new Error("bot_api_storage_sweep_select_failed");
  const paths = candidatePaths.parse(selected.data);
  if (paths.length === 0) return { candidates: 0, deleted: 0 };

  // Supabase documents remove() as the supported blob + metadata deletion path. A direct delete
  // from storage.objects would orphan the underlying object and is intentionally never used here.
  const removed = await service.storage.from(BOT_API_STORAGE_BUCKET).remove(paths);
  if (removed.error || !Array.isArray(removed.data)) {
    throw new Error("bot_api_storage_sweep_delete_failed");
  }
  return { candidates: paths.length, deleted: removed.data.length };
}

export async function readBotApiStorageRetentionReceipt(client?: BotApiStorageSweepClient | null) {
  const service = configuredClient(client);
  const result = await service.schema("atum").rpc("bot_api_storage_retention_receipt");
  if (result.error) throw new Error("bot_api_storage_receipt_failed");
  return receipt.parse(result.data);
}
