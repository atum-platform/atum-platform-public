import { readFileSync } from "node:fs";

import { beforeEach, describe, expect, it, vi } from "vitest";

import type { BotApiService } from "./service";

const state = vi.hoisted(() => ({ user: { id: "11111111-1111-4111-8111-111111111111" } as { id: string } | null }));
vi.mock("server-only", () => ({}));
vi.mock("@/lib/supabase/server", () => ({
  createClient: async () => ({ auth: { getUser: async () => ({ data: { user: state.user } }) } }),
}));
vi.mock("@/lib/admin", () => ({ isAdminUser: (id: string) => id === "11111111-1111-4111-8111-111111111111" }));

import {
  handleAdminHealth,
  handleAdminDeliveryAction,
  handleAdminEndpointAction,
  handleAdminTokens,
  handleBotCapabilityFile,
  handleBotFile,
  handleBotMethod,
} from "./handlers";
import { BotApiHttpError } from "./errors";
import { formatBotApiText } from "./formatting";
import { constantTimeDigestEqual } from "./security";

const fixture = JSON.parse(readFileSync("../../packages/protocol/conformance/bot-api-v1.json", "utf8"));
interface NegativeHttpVector {
  name: string;
  request: { token: string; method: string; content_type: string; body: unknown };
  status: number;
  description: string;
}
interface ParseModeVector { mode: "HTML" | "Markdown" | "MarkdownV2"; input: string; body?: string; formatted_body?: string; error?: string }
const negativeHttpVectors = fixture.negative_http as NegativeHttpVector[];
const parseModeVectors = fixture.parse_mode_cases as ParseModeVector[];
const TOKEN = `atum_ABCDEFGHIJKL_${"x".repeat(43)}`;
const APP = "22222222-2222-4222-8222-222222222222";
const BOT = "33333333-3333-4333-8333-333333333333";
const DELIVERY = "66666666-6666-4666-8666-666666666666";
const auth = { app_id: APP, bot_id: BOT, key_id: "ABCDEFGHIJKL", access_epoch: 3 };
const bot = { id: 202, is_bot: true as const, first_name: "Moon", username: "atum_bot_moon_001" };
const chat = { id: 101, type: "private" as const, first_name: "Mai" };
const message = { message_id: 44, date: 1792980003, chat, from: bot, text: "ok" };
const file = { file_id: "file_0123456789abcdef", file_unique_id: "fu_0123456789abcdef", file_size: 3, file_path: "media/photo.final.jpg" };
const health = { bot_id: BOT, pending_count: 2, oldest_pending_age_s: 12, dead_letter_count: 0,
  last_2xx_at: null, endpoint_state: "active" as const };

function mockService(overrides: Partial<BotApiService> = {}): BotApiService {
  return {
    authenticate: vi.fn(async () => auth),
    botUser: vi.fn(async () => bot),
    setWebhook: vi.fn(async () => true),
    getWebhookInfo: vi.fn(async () => ({ url: "", has_custom_certificate: false as const, pending_update_count: 0,
      allowed_updates: ["message"] as ["message"] })),
    preflightSend: vi.fn(async (_auth, method, chatId, idempotencyKey, _fingerprintInput, beforeRateCharge) => {
      beforeRateCharge?.();
      return { method, chatId, idempotencyKey, requestSha256: "a".repeat(64), duplicate: null,
        roomRef: "!room:example.test", deviceGeneration: 4 };
    }),
    reserve: vi.fn(async (_auth, method) => ({ result: method === "sendChatAction" ? true as const : message,
      duplicate: false })),
    preparePhoto: vi.fn(async () => ({ descriptor: { object_ref: "bot-api-objects/photo.final.jpg",
      sha256: "a".repeat(64), mime: "image/jpeg" as const, size: 4, width: 1, height: 1 },
      storagePath: "bot-api-objects/photo.final.jpg" })),
    discardPhoto: vi.fn(async () => undefined),
    getFile: vi.fn(async () => file),
    signedPhotoUrl: vi.fn(async () => "https://storage.example.test/photo.final.jpg?token=signed"),
    issueToken: vi.fn(async () => ({})),
    rotateToken: vi.fn(async () => ({})),
    revokeToken: vi.fn(async () => true),
    pauseEndpoint: vi.fn(async () => ({ config_epoch: 2, state: "paused" })),
    resumeEndpoint: vi.fn(async () => ({ config_epoch: 3, state: "active" })),
    dropDelivery: vi.fn(async () => ({ state: "dead_letter", update_id: 7 })),
    replayDelivery: vi.fn(async () => ({ state: "retry", update_id: 7 })),
    healthSummary: vi.fn(async () => health),
    ...overrides,
  };
}

function post(method: string, body: unknown, headers: Record<string, string> = {}): Request {
  return new Request(`https://api.atumplatform.com/bot${TOKEN}/${method}`, {
    method: "POST",
    headers: { "content-type": "application/json", ...headers },
    body: JSON.stringify(body),
  });
}

describe("Bot API v1.1 HTTP boundary", () => {
  beforeEach(() => { state.user = { id: "11111111-1111-4111-8111-111111111111" }; });

  it("passes a trusted edge client IP into failed-token authentication accounting", async () => {
    const service = mockService();
    const request = new Request(`https://api.atumplatform.com/bot${TOKEN}/getMe`, {
      headers: { "x-vercel-forwarded-for": "203.0.113.9, 10.0.0.1" },
    });
    expect((await handleBotMethod(request, TOKEN, "getMe", service)).status).toBe(200);
    expect(service.authenticate).toHaveBeenCalledWith(expect.objectContaining({ keyId: "ABCDEFGHIJKL" }), "203.0.113.9");
  });

  it.each(negativeHttpVectors)("enforces conformance negative $name", async (vector) => {
    const service = mockService();
    const token = vector.request.token === "valid" ? TOKEN : vector.request.token;
    const request = new Request(`https://api.atumplatform.com/bot${token}/${vector.request.method}`, {
      method: "POST",
      headers: { "content-type": vector.request.content_type },
      body: vector.request.content_type === "application/json"
        ? JSON.stringify(vector.request.body)
        : String(vector.request.body),
    });
    const response = await handleBotMethod(request, token, vector.request.method, service);
    expect(response.status).toBe(vector.status);
    expect(await response.json()).toMatchObject({ ok: false, error_code: vector.status, description: vector.description });
    expect(service.reserve).not.toHaveBeenCalled();
  });

  it("normalizes decimal chat ids and preserves relaxed idempotency keys", async () => {
    const service = mockService();
    const response = await handleBotMethod(post("sendMessage", fixture.method_requests.sendMessage,
      { "x-atum-idempotency-key": "103:0" }), TOKEN, "sendMessage", service);
    expect(response.status).toBe(200);
    expect(await response.json()).toEqual({ ok: true, result: message });
    expect(service.reserve).toHaveBeenCalledWith(auth, "sendMessage", expect.objectContaining({
      chat_id: 281474976710901,
      text: "Ready",
      rendered: { body: "Ready", formattedBody: "<strong>Ready</strong>" },
      fallback_text: "Sign in: https://moon.example/sign-in#continue",
    }), "103:0", { ...fixture.method_requests.sendMessage, chat_id: 281474976710901 }, expect.objectContaining({
      method: "sendMessage", chatId: 281474976710901, idempotencyKey: "103:0",
    }));
  });

  it("returns the durable reserved Message without waiting for publication", async () => {
    const service = mockService({ reserve: vi.fn(async () => ({ result: message, duplicate: false })) });
    const response = await handleBotMethod(post("sendMessage", { chat_id: 101, text: "Hello" }), TOKEN, "sendMessage", service);
    expect(response.status).toBe(200);
    expect((await response.json()).result).toEqual(message);
    expect(service.reserve).toHaveBeenCalledOnce();
  });

  it("does not spend the chat send bucket on malformed Markdown and admits the plain fallback", async () => {
    let chatTokens = 1;
    const service = mockService({
      preflightSend: vi.fn(async (_auth, method, chatId, idempotencyKey, _fingerprintInput,
        beforeRateCharge) => {
        beforeRateCharge?.();
        if (chatTokens < 1) throw new BotApiHttpError(429, "Too Many Requests", 1);
        chatTokens -= 1;
        return { method, chatId, idempotencyKey, requestSha256: "a".repeat(64), duplicate: null,
          roomRef: "!room:example.test", deviceGeneration: 4 };
      }),
    });

    const malformed = await handleBotMethod(post("sendMessage", {
      chat_id: 101,
      text: "bad_unescaped",
      parse_mode: "MarkdownV2",
    }), TOKEN, "sendMessage", service);
    expect(malformed.status).toBe(400);
    expect(await malformed.json()).toMatchObject({ description: "Bad Request: can't parse entities" });
    expect(chatTokens).toBe(1);
    expect(service.reserve).not.toHaveBeenCalled();

    const fallback = await handleBotMethod(post("sendMessage", {
      chat_id: 101,
      text: "plain fallback",
    }), TOKEN, "sendMessage", service);
    expect(fallback.status).toBe(200);
    expect(chatTokens).toBe(0);
    expect(service.reserve).toHaveBeenCalledOnce();
  });

  it("fetches and uploads a normalized remote photo before SQL reserves its public media ids", async () => {
    const order: string[] = [];
    const service = mockService({
      preflightSend: vi.fn(async (_auth, method, chatId, idempotencyKey, _fingerprintInput,
        beforeRateCharge) => { beforeRateCharge?.(); order.push("preflight"); return {
        method, chatId, idempotencyKey, requestSha256: "a".repeat(64), duplicate: null,
        roomRef: "!room:example.test", deviceGeneration: 4,
      }; }),
      preparePhoto: vi.fn(async () => { order.push("upload"); return {
        descriptor: { object_ref: "bot-api-objects/photo.final.jpg", sha256: "a".repeat(64),
          mime: "image/jpeg" as const, size: 1, width: 1, height: 1 },
        storagePath: "bot-api-objects/photo.final.jpg",
      }; }),
      reserve: vi.fn(async () => { order.push("reserve"); return { result: message, duplicate: false }; }),
    });
    const fetchPhoto = vi.fn(async () => {
      order.push("fetch");
      return { bytes: Uint8Array.from([1]), mimeType: "image/jpeg" as const, extension: "jpg" as const,
        width: 1, height: 1, sha256: "a".repeat(64) };
    });
    const response = await handleBotMethod(post("sendPhoto", fixture.method_requests.sendPhoto), TOKEN, "sendPhoto", service, fetchPhoto);
    expect(response.status).toBe(200);
    expect(order).toEqual(["preflight", "fetch", "upload", "reserve"]);
    expect(fetchPhoto).toHaveBeenCalledWith("https://cdn.example/photo.jpg", new Set(["api.atumplatform.com"]));
    expect(service.reserve).toHaveBeenCalledWith(auth, "sendPhoto", expect.objectContaining({
      caption: "Report",
      photo_sizes: [{ object_ref: "bot-api-objects/photo.final.jpg", sha256: "a".repeat(64),
        mime: "image/jpeg", size: 1, width: 1, height: 1 }],
      rendered_caption: { body: "Report", formattedBody: "Report" },
    }), undefined, fixture.method_requests.sendPhoto, expect.objectContaining({ method: "sendPhoto" }));
    expect((vi.mocked(service.reserve).mock.calls[0]![2] as Record<string, unknown>).photo).toBeUndefined();
  });

  it("validates a photo caption before charging or fetching the remote photo", async () => {
    let charges = 0;
    const service = mockService({
      preflightSend: vi.fn(async (_auth, method, chatId, idempotencyKey, _fingerprintInput,
        beforeRateCharge) => {
        beforeRateCharge?.();
        charges += 1;
        return { method, chatId, idempotencyKey, requestSha256: "a".repeat(64), duplicate: null,
          roomRef: "!room:example.test", deviceGeneration: 4 };
      }),
    });
    const fetchPhoto = vi.fn();
    const response = await handleBotMethod(post("sendPhoto", {
      chat_id: 101,
      photo: "https://cdn.example/photo.jpg",
      caption: "bad_unescaped",
      parse_mode: "MarkdownV2",
    }), TOKEN, "sendPhoto", service, fetchPhoto);
    expect(response.status).toBe(400);
    expect(charges).toBe(0);
    expect(fetchPhoto).not.toHaveBeenCalled();
    expect(service.reserve).not.toHaveBeenCalled();
  });

  it("never reserves when remote-photo validation fails", async () => {
    const service = mockService();
    const fetchPhoto = vi.fn(async () => { throw new BotApiHttpError(400, "Bad Request: invalid photo URL"); });
    const response = await handleBotMethod(post("sendPhoto", fixture.method_requests.sendPhoto), TOKEN, "sendPhoto", service, fetchPhoto);
    expect(response.status).toBe(400);
    expect(service.preparePhoto).not.toHaveBeenCalled();
    expect(service.reserve).not.toHaveBeenCalled();
  });

  it("cleans newly uploaded bytes when an idempotent photo replay returns the prior reservation", async () => {
    const service = mockService({ reserve: vi.fn(async () => ({ result: message, duplicate: true,
      discardPreparedPhoto: true as const })) });
    const fetchPhoto = vi.fn(async () => ({ bytes: Uint8Array.from([1]), mimeType: "image/jpeg" as const,
      extension: "jpg" as const, width: 1, height: 1, sha256: "a".repeat(64) }));
    const response = await handleBotMethod(post("sendPhoto", fixture.method_requests.sendPhoto,
      { "x-atum-idempotency-key": "103:0" }), TOKEN, "sendPhoto", service, fetchPhoto);
    expect(response.status).toBe(200);
    expect(service.discardPhoto).toHaveBeenCalledWith(await vi.mocked(service.preparePhoto).mock.results[0]!.value);
  });

  it("returns a known photo reservation before fetching the remote URL", async () => {
    const service = mockService({ preflightSend: vi.fn(async (_auth, method, chatId, idempotencyKey) => ({
      method, chatId, idempotencyKey, requestSha256: "a".repeat(64),
      duplicate: { result: message, duplicate: true },
    })) });
    const fetchPhoto = vi.fn();
    const response = await handleBotMethod(post("sendPhoto", fixture.method_requests.sendPhoto,
      { "x-atum-idempotency-key": "103:0" }), TOKEN, "sendPhoto", service, fetchPhoto);
    expect(response.status).toBe(200);
    expect(fetchPhoto).not.toHaveBeenCalled();
    expect(service.preparePhoto).not.toHaveBeenCalled();
    expect(service.reserve).not.toHaveBeenCalled();
  });

  it.each(parseModeVectors)("implements parse vector $mode $input", (vector) => {
    if (vector.error) expect(() => formatBotApiText(vector.input, vector.mode)).toThrow(vector.error);
    else expect(formatBotApiText(vector.input, vector.mode)).toEqual({ body: vector.body, formattedBody: vector.formatted_body });
  });

  it("accepts GET only for getMe and getWebhookInfo", async () => {
    const service = mockService();
    expect((await handleBotMethod(new Request(`https://api.atumplatform.com/bot${TOKEN}/getMe`), TOKEN, "getMe", service)).status).toBe(200);
    expect((await handleBotMethod(new Request(`https://api.atumplatform.com/bot${TOKEN}/getWebhookInfo`), TOKEN, "getWebhookInfo", service)).status).toBe(200);
    for (const method of ["getFile", "setWebhook", "deleteWebhook", "sendMessage"]) {
      expect((await handleBotMethod(new Request(`https://api.atumplatform.com/bot${TOKEN}/${method}`), TOKEN, method, service)).status).toBe(405);
    }
  });

  it("maps retry_after without admitting work", async () => {
    const service = mockService({ reserve: vi.fn(async () => { throw new BotApiHttpError(429, "Too Many Requests", 3); }) });
    const response = await handleBotMethod(post("sendMessage", { chat_id: 101, text: "x" }), TOKEN, "sendMessage", service);
    expect(await response.json()).toMatchObject({ error_code: 429, parameters: { retry_after: 3 } });
  });

  it("rejects malformed JSON and invalid idempotency headers without reserving", async () => {
    const service = mockService();
    const malformed = new Request(`https://api.atumplatform.com/bot${TOKEN}/sendMessage`, {
      method: "POST", headers: { "content-type": "application/json" }, body: "{",
    });
    expect(await (await handleBotMethod(malformed, TOKEN, "sendMessage", service)).json()).toMatchObject({
      error_code: 400, description: "Bad Request: invalid JSON",
    });
    expect((await handleBotMethod(post("sendMessage", { chat_id: 101, text: "x" }, {
      "x-atum-idempotency-key": "contains spaces",
    }), TOKEN, "sendMessage", service)).status).toBe(400);
    expect(service.reserve).not.toHaveBeenCalled();
  });

  it("contains unexpected failures and applies private no-store response headers", async () => {
    vi.spyOn(console, "error").mockImplementation(() => undefined);
    const service = mockService({ reserve: vi.fn(async () => { throw new Error("database secret detail"); }) });
    const response = await handleBotMethod(post("sendMessage", { chat_id: 101, text: "x" }), TOKEN, "sendMessage", service);
    expect(response.status).toBe(500);
    expect(response.headers.get("cache-control")).toBe("private, no-store");
    expect(response.headers.get("x-content-type-options")).toBe("nosniff");
    expect(await response.json()).toEqual({ ok: false, error_code: 500, description: "Internal Server Error" });
  });

  it("checks webhook network policy before mutation", async () => {
    const service = mockService();
    const validate = vi.fn(async () => undefined);
    const response = await handleBotMethod(post("setWebhook", fixture.method_requests.setWebhook), TOKEN,
      "setWebhook", service, undefined, validate);
    expect(response.status).toBe(200);
    expect(validate).toHaveBeenCalledWith("https://moon.example/api/webhook", new Set(["api.atumplatform.com"]));
    expect(service.setWebhook).toHaveBeenCalledOnce();
  });
});

describe("token and capability file routes", () => {
  it("accepts period-capable paths, authenticates legacy URLs, and redirects to private storage", async () => {
    const service = mockService();
    const request = new Request(`https://api.atumplatform.com/file/bot${TOKEN}/media/${APP}/101/photo.final.jpg`, {
      headers: { range: "bytes=1-2" },
    });
    const response = await handleBotFile(request, TOKEN, ["media", APP, "101", "photo.final.jpg"], service);
    expect(response.status).toBe(302);
    expect(response.headers.get("location")).toBe("https://storage.example.test/photo.final.jpg?token=signed");
    expect(await response.text()).toBe("");
    expect(service.authenticate).toHaveBeenCalledOnce();
    expect(service.signedPhotoUrl).toHaveBeenCalledWith(`media/${APP}/101/photo.final.jpg`, APP);
  });

  it("keeps compatible token-bearing file URLs scoped to the authenticated app", async () => {
    const response = await handleBotFile(new Request(`https://api.atumplatform.com/file/bot${TOKEN}/media/other/photo.jpg`),
      TOKEN, ["media", "other", "photo.jpg"], mockService());
    expect(response.status).toBe(404);
  });

  it("serves the preferred tokenless capability route", async () => {
    const service = mockService();
    const response = await handleBotCapabilityFile(new Request("https://api.atumplatform.com/file/media/abc/photo.final.jpg"),
      ["media", "abc", "photo.final.jpg"], service);
    expect(response.status).toBe(302);
    expect(service.authenticate).not.toHaveBeenCalled();
    expect(service.signedPhotoUrl).toHaveBeenCalledWith("media/abc/photo.final.jpg");
  });

  it.each([["media", "..", "x"], ["media", ".", "x"], ["media", "bad\\name"]])("rejects path traversal %j", async (...parts) => {
    expect((await handleBotCapabilityFile(new Request("https://api.test/file"), parts, mockService())).status).toBe(404);
  });

  it("does not buffer or parse range bodies before redirecting", async () => {
    const service = mockService();
    const response = await handleBotCapabilityFile(new Request("https://api.test/file", { headers: { range: "bytes=9-10" } }),
      ["media", "x.jpg"], service);
    expect(response.status).toBe(302);
    expect(await response.text()).toBe("");
  });
});

describe("minimal operator endpoints", () => {
  beforeEach(() => { state.user = { id: "11111111-1111-4111-8111-111111111111" }; });

  it("issues, rotates and revokes one-time credentials through token_put/token_revoke semantics", async () => {
    const service = mockService();
    const issue = await handleAdminTokens(post("ignored", { app_id: APP }), service);
    expect(issue.status).toBe(201);
    const issued = (await issue.json()).result;
    expect(issued.token).toMatch(/^atum_[a-f0-9]{12}_[A-Za-z0-9_-]{43}$/u);
    expect(service.issueToken).toHaveBeenCalledWith(expect.objectContaining({
      appId: APP, keyId: issued.key_id, digest: expect.stringMatching(/^[a-f0-9]{64}$/u), expiresAt: null,
    }));
    expect(JSON.stringify(vi.mocked(service.issueToken).mock.calls)).not.toContain(issued.token);

    const rotate = new Request("https://api.test/api/admin/bot-api/tokens", {
      method: "PATCH", headers: { "content-type": "application/json" },
      body: JSON.stringify({ app_id: APP, predecessor_key_id: issued.key_id, overlap_seconds: 3600 }),
    });
    const rotated = await handleAdminTokens(rotate, service);
    expect(rotated.status).toBe(201);
    expect(service.rotateToken).toHaveBeenCalledWith(expect.objectContaining({ appId: APP,
      predecessorKeyId: issued.key_id, revokePredecessorAt: expect.any(String) }));

    const revoke = new Request("https://api.test/api/admin/bot-api/tokens", {
      method: "DELETE", headers: { "content-type": "application/json" },
      body: JSON.stringify({ app_id: APP, key_id: issued.key_id }),
    });
    expect((await handleAdminTokens(revoke, service)).status).toBe(200);
    expect(service.revokeToken).toHaveBeenCalledWith(APP, issued.key_id);
  });

  it("returns only the frozen counts health schema", async () => {
    const service = mockService();
    const response = await handleAdminHealth(new Request(`https://api.test/api/admin/bot-api/health?app_id=${APP}`), service);
    expect(response.status).toBe(200);
    expect((await response.json()).result).toEqual(health);

    const leaking = mockService({ healthSummary: vi.fn(async () => ({ ...health, token: "no" } as any)) });
    expect((await handleAdminHealth(new Request(`https://api.test/api/admin/bot-api/health?app_id=${APP}`), leaking)).status).toBe(503);
  });

  it("maps pause/resume/drop/replay to the P1 operator actions", async () => {
    const service = mockService();
    const endpointBody = { app_id: APP, reason: "operator recovery" };
    const deliveryBody = { ...endpointBody, delivery_id: DELIVERY };
    const adminPost = (body: unknown) => new Request("https://api.test/api/admin/bot-api/action", {
      method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(body),
    });

    expect((await handleAdminEndpointAction(adminPost(endpointBody), "pause", service)).status).toBe(200);
    expect((await handleAdminEndpointAction(adminPost(endpointBody), "resume", service)).status).toBe(200);
    expect((await handleAdminDeliveryAction(adminPost(deliveryBody), "drop", service)).status).toBe(200);
    expect((await handleAdminDeliveryAction(adminPost(deliveryBody), "replay", service)).status).toBe(200);
    expect(service.pauseEndpoint).toHaveBeenCalledWith(APP, endpointBody.reason);
    expect(service.resumeEndpoint).toHaveBeenCalledWith(APP, endpointBody.reason);
    expect(service.dropDelivery).toHaveBeenCalledWith(APP, DELIVERY, endpointBody.reason);
    expect(service.replayDelivery).toHaveBeenCalledWith(APP, DELIVERY, endpointBody.reason);
  });
});

describe("security helpers", () => {
  it("compares only fixed-width credential digests", () => {
    expect(constantTimeDigestEqual("ab".repeat(32), "ab".repeat(32))).toBe(true);
    expect(constantTimeDigestEqual("ab".repeat(32), "ac".repeat(32))).toBe(false);
    expect(constantTimeDigestEqual("ab", "ab")).toBe(false);
  });
});

it("authenticates reportBinding even with refresh off and rejects missing sequence or supplied revision", async () => {
  const service = mockService();
  const report = { user_id: 42, state: "linked", report_id: "synthetic-report" };
  for (const body of [report, { ...report, report_seq: 1, binding_revision: 99 }]) {
    const response = await handleBotMethod(post("reportBinding", body), TOKEN, "reportBinding", service);
    expect(response.status).toBe(400);
  }
  expect(service.authenticate).toHaveBeenCalledTimes(2);
});
