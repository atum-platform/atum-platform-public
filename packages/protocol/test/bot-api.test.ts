import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";
import {
  BOT_API_IMAGE_MAX_BYTES, BOT_API_IMAGE_MAX_PIXELS, BOT_API_INGRESS_UPLOAD_TTL_SECONDS,
  BOT_API_PAIRWISE_ID_MAX, BOT_API_SIGNED_MEDIA_URL_TTL_SECONDS, BOT_API_SUPPORTED_METHODS,
  BOT_API_VERSION, BotApiAdminRotateTokenSchema, BotApiFileSchema, BotApiHostIngressAdmitRequestSchema,
  BotApiHostIngressPhotoUploadRequestSchema, BotApiHostIngressPhotoUploadResponseSchema,
  BotApiHostOutboundClaimRequestSchema, BotApiHostOutboundCompleteRequestSchema,
  BotApiHostOutboundPhotoSchema,
  BotApiHostWebhookClaimRequestSchema, BotApiHostWebhookCompleteRequestSchema, BotApiIdempotencyKeySchema,
  BotApiIngressAdmitRequestSchema, BotApiInlineKeyboardMarkupSchema, BotApiInternalOperationSchema, BotApiMethodRequestSchemas,
  BotApiOutboundPhotoInputSchema, BotApiOutboundPublishResponseSchema, BotApiOutboundReserveRequestSchema,
  BotApiSetWebhookRequestSchema, BotApiUpdateSchema,
  BotApiWebhookLeaseSchema, findForbiddenBotApiPublicKeys, findForbiddenBotApiPublicValues,
} from "../src/bot-api.js";

const vectors = JSON.parse(readFileSync(new URL("../conformance/bot-api-v1.json", import.meta.url), "utf8"));

describe("Atum Bot API v1.1", () => {
  it("freezes v1.1 and the callback-free public method set", () => {
    expect(BOT_API_VERSION).toBe("atum.bot-api/1.1");
    expect(BOT_API_SUPPORTED_METHODS).toEqual(["getMe","setWebhook","deleteWebhook","getWebhookInfo","sendMessage","sendPhoto","getFile","sendChatAction"]);
    expect(BOT_API_SUPPORTED_METHODS).not.toContain("answerCallbackQuery");
  });

  it.each(["text_update", "photo_update"])("accepts %s", (name) => {
    expect(BotApiUpdateSchema.parse(vectors[name])).toEqual(vectors[name]);
  });

  it("keeps IDs in range and proves same-person app unlinkability", () => {
    expect(BOT_API_PAIRWISE_ID_MAX).toBe(2 ** 52 - 1);
    const [a,b] = vectors.same_person_different_apps;
    expect(a.person_id).not.toBe(b.person_id);
    expect(a.username).not.toBe(b.username);
    expect(a.file_unique_id).not.toBe(b.file_unique_id);
  });

  it("accepts decimal chat ids, URL fragments, benign no-op fields, and period file paths", () => {
    expect(BotApiMethodRequestSchemas.sendMessage.parse(vectors.method_requests.sendMessage).chat_id).toBe(281474976710901);
    expect(BotApiMethodRequestSchemas.sendMessage.parse({chat_id:1,text:"x",disable_notification:true}).disable_notification).toBe(true);
    expect(BotApiFileSchema.parse(vectors.file).file_path).toBe("media/abc/photo.jpg");
  });

  it("requires webhook secrets only for non-empty URLs and accepts 1..8 connections", () => {
    expect(BotApiSetWebhookRequestSchema.parse(vectors.method_requests.setWebhook).max_connections).toBe(8);
    expect(BotApiSetWebhookRequestSchema.parse({url:""}).url).toBe("");
    expect(() => BotApiSetWebhookRequestSchema.parse({url:"https://app.example/hook"})).toThrow();
    expect(() => BotApiSetWebhookRequestSchema.parse({url:"https://app.example/hook",secret_token:"ok",max_connections:9})).toThrow();
  });

  it("cuts callbacks and file-id reuse", () => {
    expect(() => BotApiInlineKeyboardMarkupSchema.parse({inline_keyboard:[[{text:"x",callback_data:"x"}]]})).toThrow();
    expect(() => BotApiMethodRequestSchemas.sendPhoto.parse({chat_id:1,photo:"file_Q7wX2mN9kL4pR8sT"})).toThrow();
  });

  it("uses relaxed stable idempotency keys", () => {
    expect(BotApiIdempotencyKeySchema.parse("103:0")).toBe("103:0");
    expect(() => BotApiIdempotencyKeySchema.parse("space is invalid")).toThrow();
    expect(() => BotApiIdempotencyKeySchema.parse("a".repeat(129))).toThrow();
  });

  it("omits message identity for chat-action publication", () => {
    expect(BotApiOutboundPublishResponseSchema.parse({ state: "failed" })).toEqual({ state: "failed" });
  });

  it("freezes internal requests around actual P1 SQL names", () => {
    expect(BotApiIngressAdmitRequestSchema.parse(vectors.ingress_admit)).toEqual(vectors.ingress_admit);
    expect(BotApiInternalOperationSchema.parse(vectors.ingress_admit).operation).toBe("atum.bot_api_ingress_admit");
    expect(BotApiOutboundReserveRequestSchema.parse(vectors.outbound_reserve).bot_id).toBe("33333333-3333-4333-8333-333333333333");
    for (const name of ["ingress_photo_admit","webhook_info_read","chat_resolve","outbound_photo_reserve",
      "outbound_claim","outbound_idempotency_lookup","media_resolve_path","failed_token_rate_limit"] as const) {
      expect(BotApiInternalOperationSchema.parse(vectors[name]).operation).toBe(vectors[name].operation);
    }
    expect(BotApiOutboundPhotoInputSchema.parse(vectors.outbound_photo_reserve.request.photo_sizes[0]))
      .toEqual(vectors.outbound_photo_reserve.request.photo_sizes[0]);
  });

  it("freezes the slug-scoped host bridge without caller-supplied app authority", () => {
    expect(BotApiHostIngressAdmitRequestSchema.parse(vectors.host_bridge.ingress_admit))
      .toEqual(vectors.host_bridge.ingress_admit);
    expect(BotApiHostIngressPhotoUploadRequestSchema.parse(vectors.host_bridge.ingress_photo_upload_request))
      .toEqual(vectors.host_bridge.ingress_photo_upload_request);
    expect(BotApiHostIngressPhotoUploadResponseSchema.parse(vectors.host_bridge.ingress_photo_upload_response))
      .toEqual(vectors.host_bridge.ingress_photo_upload_response);
    expect(vectors.host_bridge.ingress_admit.photo[0]).not.toHaveProperty("bytes_base64");
    expect(BotApiHostWebhookClaimRequestSchema.parse(vectors.host_bridge.webhook_claim))
      .toEqual(vectors.host_bridge.webhook_claim);
    expect(BotApiHostWebhookCompleteRequestSchema.parse(vectors.host_bridge.webhook_complete))
      .toEqual(vectors.host_bridge.webhook_complete);
    expect(BotApiHostOutboundClaimRequestSchema.parse(vectors.host_bridge.outbound_claim))
      .toEqual(vectors.host_bridge.outbound_claim);
    expect(BotApiHostOutboundCompleteRequestSchema.parse(vectors.host_bridge.outbound_complete))
      .toEqual(vectors.host_bridge.outbound_complete);
    expect(BotApiHostOutboundPhotoSchema.parse(vectors.host_bridge.outbound_photo))
      .toEqual(vectors.host_bridge.outbound_photo);
    expect(vectors.host_bridge.outbound_photo).not.toHaveProperty("bytes_base64");
    expect(() => BotApiHostWebhookClaimRequestSchema.parse({ ...vectors.host_bridge.webhook_claim, app_id: "spoofed" })).toThrow();
  });

  it("keeps a one-second safety margin in the default rotation overlap", () => {
    expect(BotApiAdminRotateTokenSchema.parse({ app_id: "22222222-2222-4222-8222-222222222222",
      predecessor_key_id: "ABCDEFGHIJKL" }).overlap_seconds).toBe(86399);
    expect(() => BotApiAdminRotateTokenSchema.parse({ app_id: "22222222-2222-4222-8222-222222222222",
      predecessor_key_id: "ABCDEFGHIJKL", overlap_seconds: 86400 })).toThrow();
  });

  it("requires webhook endpoint, secret, exact body and lease fields", () => {
    expect(BotApiWebhookLeaseSchema.parse(vectors.webhook_claim)).toEqual(vectors.webhook_claim);
    const legacy = structuredClone(vectors.webhook_claim); delete legacy.allowed_hosts;
    expect(BotApiWebhookLeaseSchema.parse(legacy).allowed_hosts).toEqual([]);
    expect(() => BotApiWebhookLeaseSchema.parse({ ...vectors.webhook_claim,
      allowed_hosts: ["*.atumplatform.com"] })).toThrow();
    const missing = structuredClone(vectors.webhook_claim); delete missing.exact_body;
    expect(() => BotApiWebhookLeaseSchema.parse(missing)).toThrow();
  });

  it("accepts the optional 0628 seen refs only as a Matrix room ref and event id", () => {
    const seen = { ...vectors.webhook_claim, read_room_ref: "!room:atum.test", read_event_ref: "$event-1" };
    expect(BotApiWebhookLeaseSchema.parse(seen)).toEqual(seen);
    expect(BotApiWebhookLeaseSchema.parse(vectors.webhook_claim)).not.toHaveProperty("read_event_ref");
    expect(() => BotApiWebhookLeaseSchema.parse({ ...seen, read_event_ref: "start:first:abc" })).toThrow();
    expect(() => BotApiWebhookLeaseSchema.parse({ ...seen, read_room_ref: "" })).toThrow();
  });

  it("publishes at least 20 Moon/Andy parse-mode cases", () => {
    expect(vectors.parse_mode_cases).toHaveLength(24);
    expect(new Set(vectors.parse_mode_cases.map((v:{mode:string})=>v.mode))).toEqual(new Set(["HTML","Markdown","MarkdownV2"]));
    expect(vectors.parse_mode_cases.filter((v:{error?:string})=>v.error)).toHaveLength(2);
  });

  it("freezes negative HTTP ordering and errors", () => {
    expect(vectors.negative_http).toHaveLength(6);
    expect(vectors.negative_http[0]).toMatchObject({name:"auth_before_unknown_method",status:401,description:"Unauthorized"});
    expect(vectors.negative_http.map((v:{name:string})=>v.name)).toContain("non_json");
    expect(vectors.negative_http.map((v:{name:string})=>v.name)).toContain("unknown_field");
  });

  it("rejects forbidden keys and Matrix value patterns", () => {
    expect(findForbiddenBotApiPublicKeys(vectors.text_update)).toEqual([]);
    expect(findForbiddenBotApiPublicKeys(vectors.forbidden_public_payload)).toEqual(["matrix_room_id","memory","room_history"]);
    for (const vector of vectors.value_pattern_leaks) expect(findForbiddenBotApiPublicValues(vector.value).length > 0).toBe(vector.leak);
  });

  it("freezes image bounds", () => {
    expect(BOT_API_IMAGE_MAX_BYTES).toBe(10 * 1024 * 1024);
    expect(BOT_API_IMAGE_MAX_PIXELS).toBe(40_000_000);
    expect(BOT_API_INGRESS_UPLOAD_TTL_SECONDS).toBe(600);
    expect(BOT_API_SIGNED_MEDIA_URL_TTL_SECONDS).toBe(600);
    const upload = { mime: "image/jpeg", size: BOT_API_IMAGE_MAX_BYTES, sha256: "a".repeat(64) };
    expect(BotApiHostIngressPhotoUploadRequestSchema.parse(upload)).toEqual(upload);
    expect(() => BotApiHostIngressPhotoUploadRequestSchema.parse({ ...upload, size: BOT_API_IMAGE_MAX_BYTES + 1 })).toThrow();
    expect(() => BotApiHostIngressPhotoUploadRequestSchema.parse({ ...upload, mime: "image/gif" })).toThrow();
  });
});
