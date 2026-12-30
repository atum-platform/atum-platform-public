import { describe, expect, it, vi } from "vitest";

vi.mock("server-only", () => ({}));

import { createBotApiRpcAdapter, type BotApiRpcClient } from "./rpc";

const APP = "22222222-2222-4222-8222-222222222222";
const BOT = "33333333-3333-4333-8333-333333333333";
const DELIVERY = "66666666-6666-4666-8666-666666666666";
const OUTBOUND = "77777777-7777-4777-8777-777777777777";
const ADMISSION = "88888888-8888-4888-8888-888888888888";
const ISO = "2026-10-26T14:00:30.000Z";

describe("P1 Bot API RPC adapter", () => {
  it("uses every actual v1.1 SQL name and argument", async () => {
    const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
    const responses: Record<string, unknown> = {
      bot_api_app_register: { app_id: APP, bot_id: BOT, mode: "legacy_turn" },
      bot_api_token_put: { key_id: "ABCDEFGHIJKL", app_id: APP, bot_id: BOT, sha256_digest: "a".repeat(64),
        prefix: "atum_ABCDEFGHIJKL", created_at: ISO, expires_at: null, revoked_at: null, last_used_at: null },
      bot_api_token_authenticate: { app_id: APP, bot_id: BOT, key_id: "ABCDEFGHIJKL", access_epoch: 3 },
      bot_api_token_revoke: true,
      bot_api_pairwise_id: 101,
      bot_api_ingress_admit: { admission_id: ADMISSION, app_id: APP, bot_id: BOT, mode: "legacy_turn", update: null, duplicate: false },
      bot_api_webhook_info: { config_epoch: 1, info: { url: "", has_custom_certificate: false,
        pending_update_count: 0, allowed_updates: ["message"], max_connections: 8 } },
      bot_api_webhook_set: { config_epoch: 2, dropped: 0, resumed: false },
      bot_api_webhook_claim: [],
      bot_api_webhook_complete: { state: "accepted", update_id: 7 },
      bot_api_chat_resolve: { app_id: APP, bot_id: BOT, chat_id: 101,
        room_ref: "!room:example.test", device_generation: 1 },
      bot_api_outbound_reserve: { outbound_id: OUTBOUND, bot_id: BOT, state: "reserved", duplicate: false,
        matrix_txn_id: "atum-bot-0123456789abcdef" },
      bot_api_outbound_idempotency_lookup: null,
      bot_api_outbound_lease: { outbound_id: OUTBOUND, app_id: APP, bot_id: BOT, chat_id: 101,
        admitted_room_ref: "!room:example.test", method: "sendChatAction", request: { chat_id: 101, action: "typing" },
        matrix_transaction_id: "atum-bot-0123456789abcdef", device_generation: 1, lease_owner: "host-a",
        lease_fence: 2, lease_expires_at: ISO },
      bot_api_outbound_claim: [],
      bot_api_outbound_publish: { state: "confirmed", message_id: 44 },
      bot_api_media_fetch: { app_id: APP, chat_id: 101, file_id: "file_0123456789abcdef", file_unique_id: "fu_0123456789abcdef",
        file_path: "media/photo.final.jpg", file_size: 3, object_ref: "media/photo.final.jpg",
        mime_type: "image/jpeg", bot_id: BOT, expires_at: ISO },
      bot_api_media_resolve_path: { app_id: APP, chat_id: 101, file_id: "file_0123456789abcdef", file_unique_id: "fu_0123456789abcdef",
        file_path: "media/photo.final.jpg", file_size: 3, object_ref: "bot-api-objects/photo.final.jpg",
        mime_type: "image/jpeg", bot_id: BOT, expires_at: ISO },
      bot_api_ratelimit_check: { allowed: true, retry_after: 0, remaining: 29 },
      bot_api_failed_token_ratelimit_check: { allowed: true, retry_after: 0, remaining: 9 },
      bot_api_operator_pause: { config_epoch: 3, state: "paused" },
      bot_api_operator_resume: { config_epoch: 4, state: "active" },
      bot_api_operator_drop: { state: "dead_letter", update_id: 7 },
      bot_api_operator_replay: { state: "retry", update_id: 7 },
      bot_api_operator_set_mode: { app_id: APP, bot_id: BOT, mode: "bot_api" },
      bot_api_health: { bot_id: BOT, pending_count: 0, oldest_pending_age_s: null, dead_letter_count: 0,
        last_2xx_at: null, endpoint_state: "unset" },
      bot_api_access_revoke: { app_id: APP, access_epoch: 4, revoked: true },
      bot_api_prune: { updates_cleared: 0 },
    };
    const client: BotApiRpcClient = {
      schema: (schema) => {
        expect(schema).toBe("atum");
        return { rpc: async (name, args) => {
          calls.push({ name, args });
          return { data: responses[name], error: null };
        } };
      },
    };
    const rpc = createBotApiRpcAdapter(client);

    await rpc.appRegister(APP);
    await rpc.tokenPut({ appId: APP, keyId: "ABCDEFGHIJKL", digest: "a".repeat(64), expiresAt: null,
      predecessorKeyId: "MNOPQRSTUVWX", revokePredecessorAt: ISO });
    await rpc.tokenAuthenticate("ABCDEFGHIJKL", "a".repeat(64));
    await rpc.tokenRevoke(APP, "ABCDEFGHIJKL");
    await rpc.pairwiseId(APP, "bot", `bot:${BOT}`);
    await rpc.ingressAdmit({ appId: APP, sourceTransport: "client_sync", roomRef: "room", eventRef: "event",
      sourceKind: "message", admittedRoomRef: "room", draft: null });
    await rpc.webhookInfo(APP);
    await rpc.webhookSet({ appId: APP, expectedEpoch: 1, url: "https://moon.example/hook", secretToken: "secret",
      allowedUpdates: ["message"], dropPending: false, maxConnections: 8 });
    await rpc.webhookClaim(APP, "host-a", 8);
    await rpc.webhookComplete({ appId: APP, deliveryId: DELIVERY, leaseOwner: "host-a", leaseFence: 2,
      configEpoch: 1, outcome: "accepted", retryAt: null, reason: null, httpStatus: 204 });
    await rpc.chatResolve(APP, 101);
    await rpc.outboundReserve({ appId: APP, botId: BOT, chatId: 101, roomRef: "!room:example.test",
      method: "sendChatAction", request: { chat_id: 101, action: "typing" }, requestSha256: "b".repeat(64),
      idempotencyKey: "103:0", deviceGeneration: 1 });
    await rpc.outboundIdempotencyLookup(APP, "103:0", "b".repeat(64));
    await rpc.outboundLease(APP, OUTBOUND, "host-a");
    await rpc.outboundClaim(APP, "host-a", 25);
    await rpc.outboundPublish({ appId: APP, botId: BOT, outboundId: OUTBOUND, owner: "host-a", fence: 2,
      outcome: "confirmed", matrixEventRef: "$event" });
    await rpc.mediaFetch(APP, "file_0123456789abcdef");
    await rpc.mediaResolvePath("media/photo.final.jpg");
    await rpc.rateLimitCheck(APP, "chat_send", "101", 1);
    await rpc.failedTokenRateLimitCheck("failed_token_key", "ABCDEFGHIJKL", 1);
    await rpc.operatorPause(APP, "maintenance");
    await rpc.operatorResume(APP, "recovered");
    await rpc.operatorDrop(APP, DELIVERY, "poison update");
    await rpc.operatorReplay(APP, DELIVERY, "operator retry");
    await rpc.operatorSetMode(APP, "bot_api", "Moon cutover");
    await rpc.health(APP);
    await rpc.accessRevoke(APP);
    await rpc.prune(ISO, 5000);

    expect(calls).toEqual([
      { name: "bot_api_app_register", args: { p_app: APP } },
      { name: "bot_api_token_put", args: { p_app: APP, p_key_id: "ABCDEFGHIJKL", p_digest: "a".repeat(64),
        p_expires_at: null, p_predecessor_key_id: "MNOPQRSTUVWX", p_revoke_predecessor_at: ISO } },
      { name: "bot_api_token_authenticate", args: { p_key_id: "ABCDEFGHIJKL", p_digest: "a".repeat(64) } },
      { name: "bot_api_token_revoke", args: { p_app: APP, p_key_id: "ABCDEFGHIJKL" } },
      { name: "bot_api_pairwise_id", args: { p_app: APP, p_kind: "bot", p_principal_ref: `bot:${BOT}` } },
      { name: "bot_api_ingress_admit", args: { p_app: APP, p_source_transport: "client_sync", p_room_ref: "room",
        p_event_ref: "event", p_source_kind: "message", p_admitted_room_ref: "room", p_draft: null } },
      { name: "bot_api_webhook_info", args: { p_app: APP } },
      { name: "bot_api_webhook_set", args: { p_app: APP, p_expected_epoch: 1, p_url: "https://moon.example/hook",
        p_secret_token: "secret", p_allowed_updates: ["message"], p_drop_pending: false, p_max_connections: 8 } },
      { name: "bot_api_webhook_claim", args: { p_app: APP, p_lease_owner: "host-a", p_limit: 8 } },
      { name: "bot_api_webhook_complete", args: { p_app: APP, p_delivery: DELIVERY, p_lease_owner: "host-a",
        p_lease_fence: 2, p_config_epoch: 1, p_outcome: "accepted", p_retry_at: null, p_reason: null, p_http_status: 204 } },
      { name: "bot_api_chat_resolve", args: { p_app: APP, p_chat_id: 101 } },
      { name: "bot_api_outbound_reserve", args: { p_app: APP, p_bot_id: BOT, p_chat_id: 101,
        p_room_ref: "!room:example.test", p_method: "sendChatAction", p_request: { chat_id: 101, action: "typing" },
        p_request_sha256: "b".repeat(64), p_idempotency_key: "103:0", p_device_generation: 1 } },
      { name: "bot_api_outbound_idempotency_lookup", args: { p_app: APP, p_idempotency_key: "103:0",
        p_request_sha256: "b".repeat(64) } },
      { name: "bot_api_outbound_lease", args: { p_app: APP, p_outbound: OUTBOUND, p_owner: "host-a" } },
      { name: "bot_api_outbound_claim", args: { p_app: APP, p_owner: "host-a", p_limit: 25 } },
      { name: "bot_api_outbound_publish", args: { p_app: APP, p_bot_id: BOT, p_outbound: OUTBOUND,
        p_owner: "host-a", p_fence: 2, p_outcome: "confirmed", p_matrix_event_ref: "$event" } },
      { name: "bot_api_media_fetch", args: { p_app: APP, p_file_id: "file_0123456789abcdef" } },
      { name: "bot_api_media_resolve_path", args: { p_file_path: "media/photo.final.jpg" } },
      { name: "bot_api_ratelimit_check", args: { p_app: APP, p_bucket: "chat_send", p_subject: "101", p_cost: 1 } },
      { name: "bot_api_failed_token_ratelimit_check", args: { p_bucket: "failed_token_key", p_subject: "ABCDEFGHIJKL", p_cost: 1 } },
      { name: "bot_api_operator_pause", args: { p_app: APP, p_reason: "maintenance" } },
      { name: "bot_api_operator_resume", args: { p_app: APP, p_reason: "recovered" } },
      { name: "bot_api_operator_drop", args: { p_app: APP, p_delivery: DELIVERY, p_reason: "poison update" } },
      { name: "bot_api_operator_replay", args: { p_app: APP, p_delivery: DELIVERY, p_reason: "operator retry" } },
      { name: "bot_api_operator_set_mode", args: { p_app: APP, p_mode: "bot_api", p_reason: "Moon cutover" } },
      { name: "bot_api_health", args: { p_app: APP } },
      { name: "bot_api_access_revoke", args: { p_app: APP } },
      { name: "bot_api_prune", args: { p_now: ISO, p_limit: 5000 } },
    ]);
  });
});

it("selects full webhook info only under both flags and checks the source result", async () => {
  const rpc = vi.fn().mockResolvedValue({ data: { config_epoch: 1, info: { url: "", has_custom_certificate: false,
    pending_update_count: 0, allowed_updates: ["message"] } }, error: null });
  const adapter = createBotApiRpcAdapter({ schema: () => ({ rpc }) });
  try {
    vi.stubEnv("BOT_API_CHIPS_EMIT", "true");
    vi.stubEnv("BOT_API_CHIP_REFRESH_EMIT", "true");
    await adapter.webhookInfo(APP);
    expect(rpc).toHaveBeenLastCalledWith("bot_api_webhook_info", { p_app: APP, p_include_refresh: true });
    vi.stubEnv("BOT_API_CHIP_REFRESH_EMIT", "false");
    await adapter.webhookInfo(APP);
    expect(rpc).toHaveBeenLastCalledWith("bot_api_webhook_info", { p_app: APP });
    rpc.mockResolvedValue({ data: { revision: 1, binding_revision: 2, source: "set" }, error: null });
    await adapter.chatChipsRevisionSource!(APP, BOT, 123);
    expect(rpc).toHaveBeenLastCalledWith("bot_api_chat_chips_revision_source",
      { p_app: APP, p_expected_app_version_id: BOT, p_chat_id: 123 });
  } finally { vi.unstubAllEnvs(); }
});
