import { createHash } from "node:crypto";

import { describe, expect, it, vi } from "vitest";

vi.mock("server-only", () => ({}));
// Tests inject their RPC boundary; never construct a live database client.
vi.mock("@/lib/supabase/service", () => ({ createServiceRoleClient: () => { throw new Error("unexpected database access"); } }));

import { botApiToken } from "./auth";
import { parseBotToken } from "./security";
import { BotApiHttpError } from "./errors";
import { createBotApiService, type BotApiServiceBindings } from "./service";
import type { BotApiRpcAdapter } from "./rpc";

const APP = "22222222-2222-4222-8222-222222222222";
const BOT = "33333333-3333-4333-8333-333333333333";
const auth = { app_id: APP, bot_id: BOT, key_id: "ABCDEFGHIJKL", access_epoch: 3 };
const bot = { id: 202, is_bot: true as const, first_name: "Moon" };
const chat = { id: 101, type: "private" as const, first_name: "Mai" };
const message = { message_id: 44, date: 1792980003, chat, from: bot, text: "ok" };
const photoMessage = { message_id: 45, date: 1792980004, chat, from: bot, photo: [{
  file_id: "file_0123456789abcdef", file_unique_id: "fu_0123456789abcdef", width: 1, height: 1, file_size: 3,
}] };

function rpc(overrides: Partial<BotApiRpcAdapter> = {}): BotApiRpcAdapter {
  return {
    appRegister: vi.fn(async () => ({ app_id: APP, bot_id: BOT, mode: "legacy_turn" as const })),
    tokenPut: vi.fn(async (input) => ({ key_id: input.keyId, app_id: APP, bot_id: BOT,
      sha256_digest: input.digest, prefix: `atum_${input.keyId}`, created_at: "2026-10-26T00:00:00.000Z",
      expires_at: input.expiresAt, revoked_at: null, last_used_at: null })),
    tokenAuthenticate: vi.fn(async () => auth),
    tokenRevoke: vi.fn(async () => true),
    pairwiseId: vi.fn(async () => 202),
    ingressAdmit: vi.fn(),
    webhookInfo: vi.fn(async () => ({ config_epoch: 1, info: { url: "", has_custom_certificate: false as const,
      pending_update_count: 0, allowed_updates: ["message"] as ["message"], max_connections: 8 } })),
    webhookSet: vi.fn(async () => ({ config_epoch: 2, dropped: 0, resumed: false })),
    webhookClaim: vi.fn(), webhookComplete: vi.fn(),
    chatResolve: vi.fn(async () => ({ app_id: APP, bot_id: BOT, chat_id: 101,
      room_ref: "!room:example.test", device_generation: 4 })),
    outboundReserve: vi.fn(async () => ({ outbound_id: "77777777-7777-4777-8777-777777777777", bot_id: BOT,
      message, state: "reserved" as const, duplicate: false, matrix_txn_id: "atum-bot-0123456789abcdef" })),
    outboundIdempotencyLookup: vi.fn(async () => null),
    outboundLease: vi.fn(), outboundClaim: vi.fn(), outboundPublish: vi.fn(),
    mediaFetch: vi.fn(async () => ({ app_id: APP, chat_id: 101, file_id: "file_0123456789abcdef", file_unique_id: "fu_0123456789abcdef",
      file_path: "media/photo.final.jpg", file_size: 3, object_ref: "media/photo.final.jpg",
      mime_type: "image/jpeg" as const, bot_id: BOT, expires_at: "2026-10-26T14:00:30.000Z" })),
    mediaResolvePath: vi.fn(async () => ({ app_id: APP, chat_id: 101, file_id: "file_0123456789abcdef",
      file_unique_id: "fu_0123456789abcdef", file_path: "media/photo.final.jpg", file_size: 3,
      object_ref: "bot-api-objects/photo.final.jpg", mime_type: "image/jpeg" as const, bot_id: BOT,
      expires_at: "2026-10-26T14:00:30.000Z" })),
    rateLimitCheck: vi.fn(async () => ({ allowed: true, retry_after: 0, remaining: 29 })),
    failedTokenRateLimitCheck: vi.fn(async () => ({ allowed: true, retry_after: 0, remaining: 9 })),
    operatorPause: vi.fn(async () => ({ config_epoch: 2, state: "paused" as const })),
    operatorResume: vi.fn(async () => ({ config_epoch: 3, state: "active" as const })),
    operatorDrop: vi.fn(async () => ({ state: "dead_letter" as const, update_id: 7 })),
    operatorReplay: vi.fn(async () => ({ state: "retry" as const, update_id: 7 })),
    operatorSetMode: vi.fn(async () => ({ app_id: APP, bot_id: BOT, mode: "bot_api" as const })),
    health: vi.fn(async () => ({ bot_id: BOT, pending_count: 0, oldest_pending_age_s: null,
      dead_letter_count: 0, last_2xx_at: null, endpoint_state: "unset" as const })),
    accessRevoke: vi.fn(), prune: vi.fn(),
    ...overrides,
  } as BotApiRpcAdapter;
}

function bindings(overrides: Partial<BotApiServiceBindings> = {}): BotApiServiceBindings {
  return {
    uploadPhoto: vi.fn(async () => undefined),
    deletePhoto: vi.fn(async () => undefined),
    signPhoto: vi.fn(async (path) => `https://storage.example.test/${path}?token=signed`),
    ...overrides,
  };
}

describe("Bot API service", () => {
  it("passes a header token through the real parser and authentication service", async () => {
    const adapter = rpc();
    const raw = `atum_ABCDEFGHIJKL_${"x".repeat(43)}`;
    const request = new Request("https://api.test/api/bot-api/_/getMe", {
      headers: { authorization: `Bearer ${raw}` },
    });
    const service = createBotApiService(adapter, bindings());
    await expect(service.authenticate(parseBotToken(botApiToken(request, "_")))).resolves.toEqual(auth);
    expect(adapter.tokenAuthenticate).toHaveBeenCalledWith(auth.key_id, createHash("sha256").update(raw).digest("hex"));
  });
  it("authenticates through P1 and applies the token bucket", async () => {
    const adapter = rpc();
    const service = createBotApiService(adapter, bindings());
    await expect(service.authenticate({ token: "unused", keyId: auth.key_id, digest: "a".repeat(64) })).resolves.toEqual(auth);
    expect(adapter.tokenAuthenticate).toHaveBeenCalledWith(auth.key_id, "a".repeat(64));
    expect(adapter.rateLimitCheck).toHaveBeenCalledWith(APP, "token_api", auth.key_id, 1);
  });

  it("returns a Telegram-shaped retry_after when a bucket is empty", async () => {
    const adapter = rpc({ rateLimitCheck: vi.fn(async () => ({ allowed: false, retry_after: 3, remaining: 0 })) });
    const service = createBotApiService(adapter, bindings());
    await expect(service.authenticate({ token: "unused", keyId: auth.key_id, digest: "a".repeat(64) }))
      .rejects.toEqual(new BotApiHttpError(429, "Too Many Requests", 3));
  });

  it("registers the app before issuing its first token", async () => {
    const adapter = rpc();
    const service = createBotApiService(adapter, bindings());
    await service.issueToken({ appId: APP, keyId: auth.key_id, digest: "a".repeat(64), expiresAt: null });
    expect(adapter.appRegister).toHaveBeenCalledWith(APP);
    expect(adapter.tokenPut).toHaveBeenCalledWith({ appId: APP, keyId: auth.key_id, digest: "a".repeat(64),
      expiresAt: null, predecessorKeyId: null, revokePredecessorAt: null });
  });

  it("charges the source bucket before allowing a failed key-id row", async () => {
    const adapter = rpc({
      tokenAuthenticate: vi.fn(async () => { throw new BotApiHttpError(401, "Unauthorized"); }),
      failedTokenRateLimitCheck: vi.fn(async (bucket) => ({ allowed: bucket === "failed_token_key",
        retry_after: bucket === "failed_token_ip" ? 11 : 0, remaining: 0 })),
    });
    const service = createBotApiService(adapter, bindings());
    await expect(service.authenticate({ token: "unused", keyId: auth.key_id, digest: "b".repeat(64) }, "203.0.113.9"))
      .rejects.toEqual(new BotApiHttpError(429, "Too Many Requests", 11));
    expect(adapter.failedTokenRateLimitCheck).toHaveBeenCalledTimes(1);
    expect(adapter.failedTokenRateLimitCheck).toHaveBeenCalledWith("failed_token_ip", "203.0.113.9", 1);
  });

  it("stores webhook secrets as plaintext through the private service-role RPC", async () => {
    const adapter = rpc();
    const service = createBotApiService(adapter, bindings());
    await service.setWebhook(auth, { url: "https://moon.example/hook", secret_token: "plain_secret",
      allowed_updates: ["message"], max_connections: 4 });
    expect(adapter.webhookInfo).toHaveBeenCalledWith(APP);
    expect(adapter.webhookSet).toHaveBeenCalledWith(expect.objectContaining({ expectedEpoch: 1,
      secretToken: "plain_secret" }));
  });

  it("implements zero-overlap rotation atomically against the named predecessor", async () => {
    const adapter = rpc();
    const service = createBotApiService(adapter, bindings());
    await service.rotateToken({ appId: APP, predecessorKeyId: "MNOPQRSTUVWX", keyId: auth.key_id,
      digest: "a".repeat(64), expiresAt: null, revokePredecessorAt: null });
    expect(adapter.tokenPut).toHaveBeenCalledWith(expect.objectContaining({ predecessorKeyId: "MNOPQRSTUVWX",
      revokePredecessorAt: null }));
    expect(adapter.tokenRevoke).not.toHaveBeenCalled();
  });

  it("schedules overlap for only the named predecessor", async () => {
    const adapter = rpc();
    const service = createBotApiService(adapter, bindings());
    await service.rotateToken({ appId: APP, predecessorKeyId: "MNOPQRSTUVWX", keyId: auth.key_id,
      digest: "a".repeat(64), expiresAt: null, revokePredecessorAt: "2026-10-26T14:00:30.000Z" });
    expect(adapter.tokenPut).toHaveBeenCalledWith(expect.objectContaining({ predecessorKeyId: "MNOPQRSTUVWX",
      revokePredecessorAt: "2026-10-26T14:00:30.000Z" }));
    expect(adapter.tokenRevoke).not.toHaveBeenCalled();
  });

  it("reserves against the authoritative room/device context and canonical parsed request digest", async () => {
    const adapter = rpc();
    const service = createBotApiService(adapter, bindings());
    const request = { text: "Ready", chat_id: 101 };
    await expect(service.reserve(auth, "sendMessage", { ...request, rendered: { body: "Ready" } }, "103:0", request))
      .resolves.toEqual({ result: message, duplicate: false });
    const expectedDigest = createHash("sha256").update('{"chat_id":101,"text":"Ready"}').digest("hex");
    expect(adapter.outboundIdempotencyLookup).toHaveBeenCalledWith(APP, "103:0", expectedDigest);
    expect(adapter.rateLimitCheck).toHaveBeenCalledWith(APP, "chat_send", "101", 1);
    expect(adapter.chatResolve).toHaveBeenCalledWith(APP, 101);
    expect(adapter.outboundReserve).toHaveBeenCalledWith({ appId: APP, botId: BOT, chatId: 101,
      roomRef: "!room:example.test", method: "sendMessage", request: { ...request, rendered: { body: "Ready" } },
      requestSha256: expectedDigest,
      idempotencyKey: "103:0", deviceGeneration: 4 });
  });

  it("runs deterministic validation after duplicate lookup and before the send charge", async () => {
    const order: string[] = [];
    const adapter = rpc({
      outboundIdempotencyLookup: vi.fn(async () => { order.push("lookup"); return null; }),
      chatResolve: vi.fn(async () => { order.push("resolve"); return { app_id: APP, bot_id: BOT, chat_id: 101,
        room_ref: "!room:example.test", device_generation: 4 }; }),
      rateLimitCheck: vi.fn(async () => { order.push("charge"); return { allowed: true, retry_after: 0, remaining: 2 }; }),
    });
    const service = createBotApiService(adapter, bindings());
    await service.preflightSend(auth, "sendMessage", 101, "103:0", { chat_id: 101, text: "Ready" },
      () => order.push("validate"));
    expect(order).toEqual(["lookup", "validate", "resolve", "charge"]);
  });

  it("returns an idempotent reservation before chat resolution or charging", async () => {
    const existing = { outbound_id: "77777777-7777-4777-8777-777777777777", bot_id: BOT,
      message, state: "reserved" as const, duplicate: true, matrix_txn_id: "atum-bot-0123456789abcdef" };
    const adapter = rpc({ outboundIdempotencyLookup: vi.fn(async () => existing) });
    const service = createBotApiService(adapter, bindings());
    await expect(service.reserve(auth, "sendMessage", { chat_id: 101, text: "Ready" }, "103:0",
      { chat_id: 101, text: "Ready" })).resolves.toEqual({ result: message, duplicate: true });
    expect(adapter.chatResolve).not.toHaveBeenCalled();
    expect(adapter.rateLimitCheck).not.toHaveBeenCalled();
    expect(adapter.outboundReserve).not.toHaveBeenCalled();

    const validate = vi.fn();
    await expect(service.preflightSend(auth, "sendMessage", 101, "103:0",
      { chat_id: 101, text: "Ready" }, validate)).resolves.toMatchObject({ duplicate: { duplicate: true } });
    expect(validate).not.toHaveBeenCalled();
  });

  it("gives typing its independent one-per-three-seconds bucket", async () => {
    const adapter = rpc({ outboundReserve: vi.fn(async () => ({
      outbound_id: "77777777-7777-4777-8777-777777777777", bot_id: BOT,
      state: "reserved" as const, duplicate: false, matrix_txn_id: "atum-bot-0123456789abcdef",
    })) });
    const service = createBotApiService(adapter, bindings());
    await expect(service.reserve(auth, "sendChatAction", { chat_id: 101, action: "typing" }, undefined,
      { chat_id: 101, action: "typing" })).resolves.toEqual({ result: true, duplicate: false });
    expect(adapter.rateLimitCheck).toHaveBeenCalledWith(APP, "chat_action", "101", 1);
  });

  it("uploads normalized bytes but leaves public media IDs to outbound_reserve", async () => {
    const adapter = rpc();
    const bound = bindings();
    const service = createBotApiService(adapter, bound);
    const result = await service.preparePhoto(auth, 101, { bytes: Uint8Array.from([1, 2, 3]), mimeType: "image/jpeg",
      extension: "jpg", width: 1, height: 1, sha256: "c".repeat(64) });
    expect(result.descriptor).toEqual({ object_ref: result.storagePath, sha256: "c".repeat(64),
      mime: "image/jpeg", size: 3, width: 1, height: 1 });
    expect(result.storagePath).toMatch(new RegExp(`^bot-api-objects/${APP}/101/[A-Za-z0-9_-]{32}\\.jpg$`, "u"));
    expect(bound.uploadPhoto).toHaveBeenCalledOnce();
  });

  it("marks a duplicate photo upload disposable only after resolving a different retained object", async () => {
    const adapter = rpc({
      outboundReserve: vi.fn(async () => ({
        outbound_id: "77777777-7777-4777-8777-777777777777", bot_id: BOT, message: photoMessage,
        state: "reserved" as const, duplicate: true, matrix_txn_id: "atum-bot-0123456789abcdef",
      })),
      mediaFetch: vi.fn(async () => ({ app_id: APP, bot_id: BOT, chat_id: 101,
        file_id: "file_0123456789abcdef", file_unique_id: "fu_0123456789abcdef",
        file_path: "media/retained.jpg", file_size: 3, object_ref: "bot-api-objects/retained.jpg",
        mime_type: "image/jpeg" as const, expires_at: "2026-10-26T14:00:30.000Z" })),
    });
    const service = createBotApiService(adapter, bindings());
    const input = { chat_id: 101, photo_sizes: [{ object_ref: "bot-api-objects/race-loser.jpg",
      sha256: "c".repeat(64), mime: "image/jpeg", size: 3, width: 1, height: 1 }] };

    await expect(service.reserve(auth, "sendPhoto", input, "103:photo", { chat_id: 101,
      photo: "https://cdn.example/photo.jpg" })).resolves.toMatchObject({
      result: photoMessage, duplicate: true, discardPreparedPhoto: true,
    });
  });

  it("preserves a duplicate upload when the retained object is the same or cannot be resolved", async () => {
    const duplicate = {
      outbound_id: "77777777-7777-4777-8777-777777777777", bot_id: BOT, message: photoMessage,
      state: "reserved" as const, duplicate: true, matrix_txn_id: "atum-bot-0123456789abcdef",
    };
    const input = { chat_id: 101, photo_sizes: [{ object_ref: "bot-api-objects/prepared.jpg",
      sha256: "c".repeat(64), mime: "image/jpeg", size: 3, width: 1, height: 1 }] };
    const same = createBotApiService(rpc({ outboundReserve: vi.fn(async () => duplicate),
      mediaFetch: vi.fn(async () => ({ app_id: APP, bot_id: BOT, chat_id: 101,
        file_id: "file_0123456789abcdef", file_unique_id: "fu_0123456789abcdef",
        file_path: "media/prepared.jpg", file_size: 3, object_ref: "bot-api-objects/prepared.jpg",
        mime_type: "image/jpeg" as const, expires_at: "2026-10-26T14:00:30.000Z" })) }), bindings());
    const ambiguous = createBotApiService(rpc({ outboundReserve: vi.fn(async () => duplicate),
      mediaFetch: vi.fn(async () => { throw new Error("lost media lookup response"); }) }), bindings());

    await expect(same.reserve(auth, "sendPhoto", input, "103:photo", { chat_id: 101,
      photo: "https://cdn.example/photo.jpg" })).resolves.toEqual({ result: photoMessage, duplicate: true });
    await expect(ambiguous.reserve(auth, "sendPhoto", input, "103:photo", { chat_id: 101,
      photo: "https://cdn.example/photo.jpg" })).resolves.toEqual({ result: photoMessage, duplicate: true });
  });

  it("reauthorizes file paths and signs storage directly for ten minutes", async () => {
    const bound = bindings();
    const service = createBotApiService(rpc(), bound);
    await expect(service.signedPhotoUrl("media/photo.final.jpg", APP))
      .resolves.toBe("https://storage.example.test/bot-api-objects/photo.final.jpg?token=signed");
    expect(bound.signPhoto).toHaveBeenCalledWith("bot-api-objects/photo.final.jpg", 600);
  });

  it("uses the actual P1 health and operator RPCs", async () => {
    const adapter = rpc();
    const service = createBotApiService(adapter, bindings());
    await service.pauseEndpoint(APP, "maintenance");
    await service.resumeEndpoint(APP, "recovered");
    await service.dropDelivery(APP, "66666666-6666-4666-8666-666666666666", "poison");
    await service.replayDelivery(APP, "66666666-6666-4666-8666-666666666666", "retry");
    await service.healthSummary(APP);
    expect(adapter.operatorPause).toHaveBeenCalledWith(APP, "maintenance");
    expect(adapter.operatorResume).toHaveBeenCalledWith(APP, "recovered");
    expect(adapter.health).toHaveBeenCalledWith(APP);
  });
});
