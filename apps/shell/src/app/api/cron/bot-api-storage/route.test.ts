// @vitest-environment node
import { beforeEach, describe, expect, it, vi } from "vitest";

const state = vi.hoisted(() => ({
  authorized: true,
  sweepCalls: 0,
  receiptCalls: 0,
  sweepFails: false,
  receiptFails: false,
}));

vi.mock("server-only", () => ({}));
vi.mock("@/lib/cron-auth", () => ({ isAuthorizedCronRequest: () => state.authorized }));
vi.mock("@/lib/bot-api/storage-sweeper", () => ({
  runBotApiStorageSweep: async () => {
    state.sweepCalls += 1;
    if (state.sweepFails) throw new Error("unavailable");
    return { candidates: 7, deleted: 6 };
  },
  readBotApiStorageRetentionReceipt: async () => {
    state.receiptCalls += 1;
    if (state.receiptFails) throw new Error("unavailable");
    return {
      bucket: "atum-messaging-v1",
      "bot-api-objects/": 31,
      "bot-api-ingress/": 31,
      batch_limit: 1000,
      schedule_utc: "17 3 * * *",
      mechanism: "vercel-cron-storage-api",
      migration: "0349",
    };
  },
}));

import { GET, POST } from "./route";

describe("Bot API storage retention cron", () => {
  beforeEach(() => {
    state.authorized = true;
    state.sweepCalls = 0;
    state.receiptCalls = 0;
    state.sweepFails = false;
    state.receiptFails = false;
  });

  it("does no work without the cron bearer", async () => {
    state.authorized = false;
    expect((await GET(new Request("https://atum.test/api/cron/bot-api-storage"))).status).toBe(401);
    expect((await POST(new Request("https://atum.test/api/cron/bot-api-storage"))).status).toBe(401);
    expect((await GET(new Request("https://atum.test/api/cron/bot-api-storage?receipt=1"))).status).toBe(401);
    expect(state.sweepCalls).toBe(0);
    expect(state.receiptCalls).toBe(0);
  });

  it("runs the same bounded sweep under Vercel GET and operator POST", async () => {
    expect(await (await GET(new Request("https://atum.test/api/cron/bot-api-storage"))).json())
      .toEqual({ candidates: 7, deleted: 6 });
    expect(await (await POST(new Request("https://atum.test/api/cron/bot-api-storage", { method: "POST" }))).json())
      .toEqual({ candidates: 7, deleted: 6 });
    expect(state.sweepCalls).toBe(2);
    expect(state.receiptCalls).toBe(0);
  });

  it("returns a read-only production receipt without starting a sweep", async () => {
    const response = await GET(new Request("https://atum.test/api/cron/bot-api-storage?receipt=1"));
    expect(response.status).toBe(200);
    expect(await response.json()).toEqual({
      bucket: "atum-messaging-v1",
      "bot-api-objects/": 31,
      "bot-api-ingress/": 31,
      batch_limit: 1000,
      schedule_utc: "17 3 * * *",
      mechanism: "vercel-cron-storage-api",
      migration: "0349",
    });
    expect(state.sweepCalls).toBe(0);
    expect(state.receiptCalls).toBe(1);
  });

  it("rejects every other query shape without doing work", async () => {
    expect((await GET(new Request("https://atum.test/api/cron/bot-api-storage?receipt=0"))).status).toBe(400);
    expect((await GET(new Request("https://atum.test/api/cron/bot-api-storage?receipt=1&extra=1"))).status).toBe(400);
    expect((await POST(new Request("https://atum.test/api/cron/bot-api-storage?receipt=1", { method: "POST" }))).status)
      .toBe(400);
    expect(state.sweepCalls).toBe(0);
    expect(state.receiptCalls).toBe(0);
  });

  it("fails closed with identifier-free errors", async () => {
    state.sweepFails = true;
    const sweep = await GET(new Request("https://atum.test/api/cron/bot-api-storage"));
    expect(sweep.status).toBe(503);
    expect(await sweep.json()).toEqual({ error: "storage_retention_unavailable" });
    state.receiptFails = true;
    const receipt = await GET(new Request("https://atum.test/api/cron/bot-api-storage?receipt=1"));
    expect(receipt.status).toBe(503);
    expect(await receipt.json()).toEqual({ error: "storage_retention_unavailable" });
  });
});
