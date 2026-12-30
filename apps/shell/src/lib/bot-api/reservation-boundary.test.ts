import { createHash } from "node:crypto";

import { describe, expect, it, vi } from "vitest";

vi.mock("server-only", () => ({}));

import { handleBotMethod } from "./handlers";
import { createBotApiRpcAdapter, type BotApiRpcClient } from "./rpc";
import { createBotApiService, type BotApiServiceBindings } from "./service";

const APP = "22222222-2222-4222-8222-222222222222";
const BOT = "33333333-3333-4333-8333-333333333333";
const OUTBOUND = "77777777-7777-4777-8777-777777777777";
const TOKEN = `atum_ABCDEFGHIJKL_${"x".repeat(43)}`;
const photoBytes = Uint8Array.from([0xff, 0xd8, 0xff, 0xd9]);
const photoSha = createHash("sha256").update(photoBytes).digest("hex");
const photoMessage = {
  message_id: 44,
  date: 1792980003,
  chat: { id: 101, type: "private", first_name: "Mai" },
  from: { id: 202, is_bot: true, first_name: "Moon" },
  photo: [{ file_id: "file_0123456789abcdef", file_unique_id: "fu_0123456789abcdef",
    width: 1, height: 1, file_size: photoBytes.byteLength }],
};

type FailureMode = "commit-then-throw" | "commit-then-malformed" | "pre-commit-refusal";

function boundary(mode: FailureMode) {
  const objects = new Map<string, Uint8Array>();
  const deleted: string[] = [];
  let stored: Record<string, unknown> | null = null;
  let storedRequest: unknown;
  let reserveAttempts = 0;
  const client: BotApiRpcClient = {
    schema: () => ({ rpc: async (name, args) => {
      if (name === "bot_api_token_authenticate") return { data: {
        app_id: APP, bot_id: BOT, key_id: "ABCDEFGHIJKL", access_epoch: 3,
      }, error: null };
      if (name === "bot_api_ratelimit_check") {
        return { data: { allowed: true, retry_after: 0, remaining: 29 }, error: null };
      }
      if (name === "bot_api_outbound_idempotency_lookup") {
        return { data: stored ? { ...stored, duplicate: true } : null, error: null };
      }
      if (name === "bot_api_chat_resolve") return { data: {
        app_id: APP, bot_id: BOT, chat_id: 101, room_ref: "!room:example.test", device_generation: 4,
      }, error: null };
      if (name === "bot_api_outbound_reserve") {
        reserveAttempts += 1;
        if (mode === "pre-commit-refusal") {
          return { data: null, error: { code: "22023", message: "bot_api_invalid" } };
        }
        stored = {
          outbound_id: OUTBOUND,
          bot_id: BOT,
          message: photoMessage,
          state: "reserved",
          duplicate: false,
          matrix_txn_id: "atum-bot-0123456789abcdef",
        };
        storedRequest = args.p_request;
        if (mode === "commit-then-throw") throw new Error("lost PostgREST acknowledgement");
        return { data: { malformed: true }, error: null };
      }
      throw new Error(`unexpected RPC ${name}`);
    } }),
  };
  const bindings: BotApiServiceBindings = {
    uploadPhoto: async (path, photo) => { objects.set(path, photo.bytes); },
    deletePhoto: async (path) => { deleted.push(path); objects.delete(path); },
    signPhoto: async () => "https://storage.example.test/photo.jpg?token=signed",
  };
  return {
    objects,
    deleted,
    reserveAttempts: () => reserveAttempts,
    stored: () => ({ ...stored, request: storedRequest }),
    service: createBotApiService(createBotApiRpcAdapter(client), bindings),
  };
}

function request(): Request {
  return new Request(`https://api.atumplatform.com/bot${TOKEN}/sendPhoto`, {
    method: "POST",
    headers: { "content-type": "application/json", "x-atum-idempotency-key": "103:photo" },
    body: JSON.stringify({ chat_id: 101, photo: "https://cdn.example/photo.jpg", caption: "Report" }),
  });
}

const fetchPhoto = vi.fn(async () => ({ bytes: photoBytes, mimeType: "image/jpeg" as const,
  extension: "jpg" as const, width: 1, height: 1, sha256: photoSha }));

describe("Bot API outbound reservation boundary", () => {
  it.each([
    ["commit-then-throw", 500],
    ["commit-then-malformed", 503],
  ] as const)("preserves committed photo bytes after %s and reconciles the retry", async (mode, firstStatus) => {
    if (mode === "commit-then-throw") vi.spyOn(console, "error").mockImplementation(() => undefined);
    fetchPhoto.mockClear();
    const harness = boundary(mode);

    const first = await handleBotMethod(request(), TOKEN, "sendPhoto", harness.service, fetchPhoto);
    expect(first.status).toBe(firstStatus);
    expect(harness.reserveAttempts()).toBe(1);
    expect(harness.objects.size).toBe(1);
    expect(harness.deleted).toEqual([]);
    const [objectRef] = harness.objects.keys();
    expect(harness.stored()).toMatchObject({ request: { photo_sizes: [{ object_ref: objectRef }] } });

    const retry = await handleBotMethod(request(), TOKEN, "sendPhoto", harness.service, fetchPhoto);
    expect(retry.status).toBe(200);
    expect(await retry.json()).toMatchObject({ ok: true, result: photoMessage });
    expect(harness.reserveAttempts()).toBe(1);
    expect(fetchPhoto).toHaveBeenCalledOnce();
    expect(harness.objects.has(objectRef!)).toBe(true);
  });

  it("deletes staged bytes after a typed pre-commit SQL refusal", async () => {
    fetchPhoto.mockClear();
    const harness = boundary("pre-commit-refusal");

    const response = await handleBotMethod(request(), TOKEN, "sendPhoto", harness.service, fetchPhoto);
    expect(response.status).toBe(400);
    expect(harness.reserveAttempts()).toBe(1);
    expect(harness.objects.size).toBe(0);
    expect(harness.deleted).toHaveLength(1);
  });
});
