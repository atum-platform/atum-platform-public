// @vitest-environment node
import { readFileSync } from "node:fs";
import { describe, expect, it, vi } from "vitest";

vi.mock("server-only", () => ({}));
vi.mock("@/lib/supabase/service", () => ({ createServiceRoleClient: () => null }));

import {
  BOT_API_STORAGE_BUCKET,
  BOT_API_STORAGE_RETENTION_RECEIPT,
  BOT_API_STORAGE_SWEEP_BATCH_LIMIT,
  BOT_API_STORAGE_SWEEP_SCHEDULE_UTC,
  readBotApiStorageRetentionReceipt,
  runBotApiStorageSweep,
  type BotApiStorageSweepClient,
} from "./storage-sweeper";

function client(options: {
  paths?: string[];
  selectError?: unknown;
  removeError?: unknown;
  removed?: unknown;
  receipt?: unknown;
  receiptError?: unknown;
  onRemove?: (bucket: string, paths: string[]) => void;
} = {}): BotApiStorageSweepClient {
  return {
    schema: () => ({ rpc: async (name) => name === "bot_api_storage_retention_receipt"
      ? { data: options.receipt ?? BOT_API_STORAGE_RETENTION_RECEIPT, error: options.receiptError ?? null }
      : { data: options.paths ?? [], error: options.selectError ?? null } }),
    storage: { from: (bucket) => ({ remove: async (paths) => {
      options.onRemove?.(bucket, paths);
      return { data: options.removed ?? paths.map((name) => ({ name })), error: options.removeError ?? null };
    } }) },
  };
}

describe("Bot API storage sweeper", () => {
  it("uses one bounded Storage API removal and returns counts only", async () => {
    const calls: Array<{ bucket: string; paths: string[] }> = [];
    const paths = ["bot-api-objects/app/photo.jpg", "bot-api-ingress/app/upload.jpg"];
    const result = await runBotApiStorageSweep(client({
      paths,
      onRemove: (bucket, removed) => calls.push({ bucket, paths: removed }),
    }));
    expect(result).toEqual({ candidates: 2, deleted: 2 });
    expect(calls).toEqual([{ bucket: BOT_API_STORAGE_BUCKET, paths }]);
    expect(JSON.stringify(result)).not.toContain("photo.jpg");
  });

  it("refuses an unexpected prefix before any destructive call", async () => {
    let removeCalls = 0;
    await expect(runBotApiStorageSweep(client({
      paths: ["agent-home/do-not-delete.bin"],
      onRemove: () => { removeCalls += 1; },
    }))).rejects.toThrow("unexpected Bot API storage prefix");
    expect(removeCalls).toBe(0);
  });

  it("enforces the documented Storage API batch ceiling", async () => {
    const paths = Array.from({ length: BOT_API_STORAGE_SWEEP_BATCH_LIMIT + 1 }, (_, index) =>
      `bot-api-objects/app/${index}.jpg`);
    await expect(runBotApiStorageSweep(client({ paths }))).rejects.toThrow();
  });

  it("is idempotently empty after a successful pass", async () => {
    const remaining = new Set(["bot-api-objects/app/old.jpg"]);
    const stateful: BotApiStorageSweepClient = {
      schema: () => ({ rpc: async () => ({ data: [...remaining], error: null }) }),
      storage: { from: () => ({ remove: async (paths) => {
        paths.forEach((path) => remaining.delete(path));
        return { data: paths.map((name) => ({ name })), error: null };
      } }) },
    };
    await expect(runBotApiStorageSweep(stateful)).resolves.toEqual({ candidates: 1, deleted: 1 });
    await expect(runBotApiStorageSweep(stateful)).resolves.toEqual({ candidates: 0, deleted: 0 });
  });

  it("fails closed on selection, deletion, or missing configuration", async () => {
    await expect(runBotApiStorageSweep(client({ selectError: new Error("db") })))
      .rejects.toThrow("bot_api_storage_sweep_select_failed");
    await expect(runBotApiStorageSweep(client({ paths: ["bot-api-objects/a.jpg"], removeError: new Error("storage") })))
      .rejects.toThrow("bot_api_storage_sweep_delete_failed");
    await expect(runBotApiStorageSweep(null)).rejects.toThrow("bot_api_storage_sweeper_not_configured");
  });

  it("accepts only the exact database-backed receipt", async () => {
    await expect(readBotApiStorageRetentionReceipt(client())).resolves.toEqual(BOT_API_STORAGE_RETENTION_RECEIPT);
    await expect(readBotApiStorageRetentionReceipt(client({
      receipt: { ...BOT_API_STORAGE_RETENTION_RECEIPT, "bot-api-objects/": 30 },
    }))).rejects.toThrow();
  });

  it("keeps the Vercel schedule aligned with the receipt", () => {
    const config = JSON.parse(readFileSync(new URL("../../../vercel.json", import.meta.url), "utf8"));
    expect(config.crons).toContainEqual({
      path: "/api/cron/bot-api-storage",
      schedule: BOT_API_STORAGE_SWEEP_SCHEDULE_UTC,
    });
  });
});
