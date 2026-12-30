import { createHash } from "node:crypto";

import { expect, it, vi } from "vitest";
import { BotApiReportBindingResultSchema, BotApiUpdateSchema } from "@atum/protocol/bot-api";

// pg is already present in the repository install for integration tooling, but
// this no-install worktree does not carry its optional declaration package.
// @ts-ignore -- runtime dependency is verified by the native harness.
import { Client } from "pg";

vi.mock("server-only", () => ({}));

import { appBotsHost } from "../app-bots/host";
import type { MasAuthority, Rpc } from "../matrix-authority";
import { handleBotMethod } from "./handlers";
import { createBotApiRpcAdapter, type BotApiRpcClient } from "./rpc";
import {
  createBotApiService,
  type BotApiObjectStore,
  type BotApiServiceBindings,
} from "./service";

const APP = "00000000-0000-4000-8000-000000000002";
const HOST = "31500000-0000-4000-8000-000000000001";
const HOST_TOKEN = "h".repeat(43);
const TOKEN = `atum_E2ETOKEN0001_${"x".repeat(43)}`;
const KEY_ID = "E2ETOKEN0001";

const calls = {
  app_bot_host_bots: ["select atum.app_bot_host_bots($1::uuid,$2::text) data", ["p_host", "p_digest"]],
  bot_api_app_register: ["select atum.bot_api_app_register($1::uuid) data", ["p_app"]],
  bot_api_operator_set_mode: ["select atum.bot_api_operator_set_mode($1::uuid,$2::text,$3::text) data",
    ["p_app", "p_mode", "p_reason"]],
  bot_api_token_put: ["select atum.bot_api_token_put($1::uuid,$2::text,$3::text,$4::timestamptz,$5::text,$6::timestamptz) data",
    ["p_app", "p_key_id", "p_digest", "p_expires_at", "p_predecessor_key_id", "p_revoke_predecessor_at"]],
  bot_api_token_authenticate: ["select atum.bot_api_token_authenticate($1::text,$2::text) data", ["p_key_id", "p_digest"]],
  bot_api_pairwise_id: ["select atum.bot_api_pairwise_id($1::uuid,$2::text,$3::text) data", ["p_app", "p_kind", "p_principal_ref"]],
  bot_api_ingress_admit: ["select atum.bot_api_ingress_admit($1::uuid,$2::text,$3::text,$4::text,$5::text,$6::text,$7::jsonb) data",
    ["p_app", "p_source_transport", "p_room_ref", "p_event_ref", "p_source_kind", "p_admitted_room_ref", "p_draft"]],
  bot_api_webhook_info: ["select atum.bot_api_webhook_info($1::uuid) data", ["p_app"]],
  bot_api_webhook_set: ["select atum.bot_api_webhook_set($1::uuid,$2::bigint,$3::text,$4::text,$5::text[],$6::boolean,$7::integer) data",
    ["p_app", "p_expected_epoch", "p_url", "p_secret_token", "p_allowed_updates", "p_drop_pending", "p_max_connections"]],
  bot_api_webhook_claim: ["select atum.bot_api_webhook_claim($1::uuid,$2::text,$3::integer) data", ["p_app", "p_lease_owner", "p_limit"]],
  bot_api_webhook_complete: ["select atum.bot_api_webhook_complete($1::uuid,$2::uuid,$3::text,$4::bigint,$5::bigint,$6::text,$7::timestamptz,$8::text,$9::integer) data",
    ["p_app", "p_delivery", "p_lease_owner", "p_lease_fence", "p_config_epoch", "p_outcome", "p_retry_at", "p_reason", "p_http_status"]],
  bot_api_chat_resolve: ["select atum.bot_api_chat_resolve($1::uuid,$2::bigint) data", ["p_app", "p_chat_id"]],
  bot_api_outbound_idempotency_lookup: ["select atum.bot_api_outbound_idempotency_lookup($1::uuid,$2::text,$3::text) data",
    ["p_app", "p_idempotency_key", "p_request_sha256"]],
  bot_api_outbound_reserve: ["select atum.bot_api_outbound_reserve($1::uuid,$2::uuid,$3::bigint,$4::text,$5::text,$6::jsonb,$7::text,$8::text,$9::integer) data",
    ["p_app", "p_bot_id", "p_chat_id", "p_room_ref", "p_method", "p_request", "p_request_sha256", "p_idempotency_key", "p_device_generation"]],
  bot_api_outbound_claim: ["select atum.bot_api_outbound_claim($1::uuid,$2::text,$3::integer) data", ["p_app", "p_owner", "p_limit"]],
  bot_api_outbound_publish: ["select atum.bot_api_outbound_publish($1::uuid,$2::uuid,$3::uuid,$4::text,$5::bigint,$6::text,$7::text) data",
    ["p_app", "p_bot_id", "p_outbound", "p_owner", "p_fence", "p_outcome", "p_matrix_event_ref"]],
  bot_api_ratelimit_check: ["select atum.bot_api_ratelimit_check($1::uuid,$2::text,$3::text,$4::integer) data",
    ["p_app", "p_bucket", "p_subject", "p_cost"]],
} as const;

it.runIf(Boolean(process.env.ATUM_BOT_API_DB_E2E_URL))(
  "runs direct photo upload -> ingress -> webhook stub -> signed-URL outbound publish through the host bridge",
  async () => {
  const connectionString = process.env.ATUM_BOT_API_DB_E2E_URL;
  if (!connectionString) throw new Error("ATUM_BOT_API_DB_E2E_URL is required");
  const database = new Client({ connectionString });
  await database.connect();
  await database.query("begin");
  try {
    const invoke = async (name: string, args: Record<string, unknown>) => {
      if (name === "bot_api_webhook_info" && "p_include_refresh" in args) {
        return (await database.query("select atum.bot_api_webhook_info($1::uuid,$2::boolean) data",
          [args.p_app, args.p_include_refresh])).rows[0].data;
      }
      const definition = calls[name as keyof typeof calls];
      if (!definition) throw new Error(`unexpected RPC ${name}`);
      const [sql, names] = definition;
      return (await database.query(sql, names.map(key => args[key]))).rows[0]?.data;
    };
    const client: BotApiRpcClient = {
      schema: (schema) => {
        expect(schema).toBe("atum");
        return { rpc: async (name, args) => {
          try { return { data: await invoke(name, args), error: null }; }
          catch (error) {
            const pgError = error as { code?: string; message?: string; detail?: string; hint?: string };
            return { data: null, error: { code: pgError.code, message: pgError.message,
              details: pgError.detail, hint: pgError.hint } };
          }
        } };
      },
    };
    const rpc = createBotApiRpcAdapter(client);
    const objects = new Map<string, { bytes: Uint8Array; contentType: "image/jpeg" | "image/png" | "image/webp" }>();
    const objectStore: BotApiObjectStore = {
      upload: async (path, bytes, contentType) => { objects.set(path, { bytes, contentType }); },
      delete: async (path) => { objects.delete(path); },
      download: async (path) => {
        const value = objects.get(path); if (!value) throw new Error(`missing object ${path}`);
        return { ...value, fileName: path.split("/").at(-1) ?? "photo" };
      },
      signUrl: async (path, expiresIn) => `https://storage.example.test/${path}?expires=${expiresIn}&token=signed`,
      signUploadUrl: async (path) => `https://storage.example.test/upload/${path}?token=signed`,
    };
    const bindings: BotApiServiceBindings = {
      uploadPhoto: (path, photo) => objectStore.upload(path, photo.bytes, photo.mimeType),
      deletePhoto: (path) => objectStore.delete(path),
      signPhoto: (path, expiresIn) => objectStore.signUrl(path, expiresIn),
    };
    const service = createBotApiService(rpc, bindings);
    const bridge = appBotsHost({ issuer: "https://mas.test/" }, {} as MasAuthority, {
      rpc: invoke as Rpc, enabled: () => true, publicOrigin: () => "https://api.atumplatform.com",
      conversationKey: () => null, botApiObjects: objectStore,
    });
    const bridgePost = (path: string[], body: unknown) => bridge(new Request(
      `https://api.atumplatform.com/api/matrix/v1/app-bots/host/${path.join("/")}`,
      { method: "POST", headers: { "content-type": "application/json", authorization: `Bearer ${HOST_TOKEN}`,
        "x-atum-bot-host": HOST }, body: JSON.stringify(body) }), path);

    await database.query("select atum.app_bot_host_add('0315 e2e',$1,$2)", [HOST,
      createHash("sha256").update(HOST_TOKEN).digest("hex")]);
    // A pristine native replay has no active runtime. Give this transaction an
    // approved remote version so the webhook host check runs against real data.
    await database.query(`with v as (
      insert into atum.app_versions(id,app_id,version,runtime_kind,runtime_base_url,protocol_version,config_digest,
        status,conformance_status,conformance_evidence_digest,conformance_checked_at,approved_at)
      values(gen_random_uuid(),$1,'bridge.synthetic','remote','https://hooks.example.test',2,repeat('1',64),
        'approved','passed',repeat('2',64),clock_timestamp(),clock_timestamp()) returning id
    ) update atum.apps set active_version_id=v.id from v where atum.apps.id=$1`, [APP]);
    await rpc.appRegister(APP);
    await rpc.operatorSetMode(APP, "bot_api", "native bridge e2e");
    await database.query("update atum_private.app_bots set state='active' where app_id=$1", [APP]);
    await database.query("update atum_private.app_bot_devices set ed25519=$2,curve25519=$3,published_at=clock_timestamp() where app_id=$1 and generation=1",
      [APP, "A".repeat(43), "B".repeat(43)]);
    await rpc.tokenPut({ appId: APP, keyId: KEY_ID, digest: createHash("sha256").update(TOKEN).digest("hex"),
      expiresAt: null, predecessorKeyId: null, revokePredecessorAt: null });

    const setWebhook = await handleBotMethod(new Request(`https://api.atumplatform.com/bot${TOKEN}/setWebhook`, {
      method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({
        url: "https://hooks.example.test/hook", secret_token: "e2e_secret", allowed_updates: ["message"],
        drop_pending_updates: false, max_connections: 2,
      }),
    }), TOKEN, "setWebhook", service, undefined, async () => undefined);
    expect(setWebhook.status).toBe(200);

    const photoBytes = Uint8Array.from([0xff, 0xd8, 0xff, 0xd9]);
    const photoSha = createHash("sha256").update(photoBytes).digest("hex");
    const photoUploadResponse = await bridgePost(["bots", "moon", "bot-api", "ingress", "photo-upload"], {
      mime: "image/jpeg", size: photoBytes.byteLength, sha256: photoSha,
    });
    expect(photoUploadResponse.status).toBe(200);
    const photoUpload = await photoUploadResponse.json();
    expect(photoUpload).toMatchObject({
      upload_url: expect.stringMatching(/^https:\/\/storage\.example\.test\/upload\/bot-api-ingress\//u),
      object_ref: expect.stringMatching(new RegExp(`^bot-api-ingress/${APP}/`, "u")),
      expires_at: expect.any(String),
    });
    // Simulate the host's direct PUT to the returned Storage URL. No photo bytes
    // cross bridgePost; ingress/admit receives only the resulting object_ref.
    await objectStore.upload(photoUpload.object_ref, photoBytes, "image/jpeg");
    const admitted = await bridgePost(["bots", "moon", "bot-api", "ingress", "admit"], {
      room_ref: "!e2e:example.test", event_ref: "$e2e-photo", source_kind: "message",
      admitted_room_ref: "!e2e:example.test", draft: { sender_principal_ref: "person:e2e",
        display_name: "E2E User", timestamp: 1792994400, kind: "photo", caption: "inspect" },
      photo: [{ object_ref: photoUpload.object_ref, mime: "image/jpeg",
        width: 1, height: 1, size: photoBytes.byteLength, sha256: photoSha }],
    });
    expect(admitted.status).toBe(200);
    expect(await admitted.json()).toEqual({ duplicate: false, update_id: 1 });
    expect((await database.query("select object_ref from atum_private.bot_api_media where app_id=$1", [APP]))
      .rows[0]?.object_ref).toBe(photoUpload.object_ref);

    // The claimed exact bytes are the stub app's only ingress. It ACKs them
    // after deriving the public chat id, then uses the public Bot API.
    const webhookResponse = await bridgePost(["bots", "moon", "bot-api", "webhook", "claim"],
      { owner: "e2e-webhook", limit: 8 });
    const [webhook] = await webhookResponse.json();
    expect(webhook).toMatchObject({ endpoint: "https://hooks.example.test/hook",
      allowed_hosts: ["hooks.example.test"], secret_token: "e2e_secret" });
    const update = JSON.parse(webhook.exact_body);
    const chatId = update.message.chat.id as number;
    expect(update.message).toMatchObject({ from: { first_name: "E2E User" }, caption: "inspect" });

    const sendMessage = await handleBotMethod(new Request(`https://api.atumplatform.com/bot${TOKEN}/sendMessage`, {
      method: "POST", headers: { "content-type": "application/json", "x-atum-idempotency-key": "e2e:1" },
      body: JSON.stringify({ chat_id: chatId, text: "*from the stub app*", parse_mode: "Markdown" }),
    }), TOKEN, "sendMessage", service);
    expect(sendMessage.status).toBe(200);
    await database.query("update atum_private.bot_api_rate_limits set tokens=20,updated_at=clock_timestamp()-interval '2 seconds' where app_id=$1 and subject=$2", [APP, String(chatId)]);
    const sendPhoto = await handleBotMethod(new Request(`https://api.atumplatform.com/bot${TOKEN}/sendPhoto`, {
      method: "POST", headers: { "content-type": "application/json", "x-atum-idempotency-key": "e2e:2" },
      body: JSON.stringify({ chat_id: chatId, photo: "https://cdn.example.test/photo.jpg",
        caption: "_photo reply_", parse_mode: "Markdown" }),
    }), TOKEN, "sendPhoto", service, async () => ({ bytes: photoBytes, mimeType: "image/jpeg",
      extension: "jpg", width: 1, height: 1, sha256: photoSha }));
    expect(sendPhoto.status).toBe(200);

    const textClaimResponse = await bridgePost(["bots", "moon", "bot-api", "outbound", "claim"],
      { owner: "e2e-publisher", limit: 10 });
    const [textClaim] = await textClaimResponse.json();
    expect(textClaim).toMatchObject({ method: "sendMessage", request: {
      body: "from the stub app", formatted_body: "<strong>from the stub app</strong>" } });
    expect((await bridgePost(["bots", "moon", "bot-api", "outbound", "complete"], {
      bot_id: APP, outbound_id: textClaim.outbound_id, lease_owner: textClaim.lease_owner,
      lease_fence: textClaim.lease_fence, outcome: "confirmed", matrix_event_ref: "$e2e-text",
    })).status).toBe(200);

    const photoClaimResponse = await bridgePost(["bots", "moon", "bot-api", "outbound", "claim"],
      { owner: "e2e-publisher", limit: 10 });
    const [photoClaim] = await photoClaimResponse.json();
    expect(photoClaim).toMatchObject({ method: "sendPhoto", request: { body: "photo reply",
      formatted_body: "<em>photo reply</em>", photo: {
        url: expect.stringMatching(/^https:\/\/storage\.example\.test\/bot-api-objects\/.+\?expires=600&token=signed$/u),
        mime_type: "image/jpeg", width: 1, height: 1, sha256: photoSha, size: 4 } } });
    expect(photoClaim.request.photo.url).toMatch(/^https:\/\/storage\.example\.test\/bot-api-objects\/.+\?expires=600&token=signed$/u);
    expect(photoClaim.request.photo).not.toHaveProperty("bytes_base64");
    expect(photoClaim.request.photo.file_ref).toMatch(/^mref_[A-Za-z0-9_-]{16,192}$/u);
    expect((await bridgePost(["bots", "moon", "bot-api", "outbound", "complete"], {
      bot_id: APP, outbound_id: photoClaim.outbound_id, lease_owner: photoClaim.lease_owner,
      lease_fence: photoClaim.lease_fence, outcome: "confirmed", matrix_event_ref: "$e2e-photo-reply",
    })).status).toBe(200);

    const completed = await bridgePost(["bots", "moon", "bot-api", "webhook", "complete"], {
      delivery_id: webhook.delivery_id, lease_owner: webhook.lease_owner, lease_fence: webhook.lease_fence,
      config_epoch: webhook.config_epoch, outcome: "accepted", http_status: 204,
    });
    expect(await completed.json()).toEqual({ state: "accepted", update_id: 1 });
  } finally {
    await database.query("rollback");
    await database.end();
  }
  },
);

// Run against PostgREST on the disposable 0656 fixture after its schema reload.
it.runIf(Boolean(process.env.ATUM_CHIP_REFRESH_POSTGREST_URL))("routes all chips and info overloads by named arguments", async () => {
  const base = new URL(process.env.ATUM_CHIP_REFRESH_POSTGREST_URL!);
  expect(base.hostname).toBe("127.0.0.1");
  const p_app = "65600000-0000-4000-8000-000000000001";
  const args = { p_app, p_principal: "65600000-0000-4000-8000-000000000003",
    p_expected_app_version_id: "65600000-0000-4000-8000-000000000002", p_room_ref: "!chips0656:chat.example" };
  async function call(name: string, body: object) {
    const res = await fetch(new URL("/rpc/" + name, base), {
      method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(body),
    });
    expect(res.status).toBe(200);
    return res.text();
  }
  const read = "matrix_app_bot_chat_chips_read";
  const original = await call(read, args);
  expect(JSON.parse(original)).toEqual({ profile: "atum.chat-chips/1", revision: 0, cleared: false, chips: [] });
  expect(await call(read, { ...args, p_include_langs: true })).toBe(original);
  expect(await call(read, { ...args, p_include_langs: true, p_request_refresh: true })).toBe(original);
  const info = "bot_api_webhook_info";
  expect(JSON.parse(await call(info, { p_app })).info.allowed_updates).toEqual(["message"]);
  expect(JSON.parse(await call(info, { p_app, p_include_refresh: true })).info.allowed_updates).toEqual(["message", "chip_refresh"]);

  // Cross the SQL/TypeScript seam with the actual wire bytes. The seed has a
  // pairwise identity but no link or message, so only a report can enable this hint.
  const chat = JSON.parse(await call("bot_api_pairwise_id", {
    p_app, p_kind: "person", p_principal_ref: "@chips_person_0656:atumplatform.com",
  }));
  const report = await call("bot_panel_report_binding", {
    p_key: "CHIPSTEST656", p_digest: "e".repeat(64), p_user: chat, p_state: "linked",
    p_report_id: "synthetic-report-1", p_report_seq: 1,
  });
  expect(BotApiReportBindingResultSchema.parse(JSON.parse(report)).link_confirmed).toBe(true);
  expect(await call(read, { ...args, p_include_langs: true, p_request_refresh: true })).toBe(original);
  const leases = JSON.parse(await call("bot_api_webhook_claim", { p_app, p_lease_owner: "fixture", p_limit: 1 }));
  expect(leases).toHaveLength(1);
  const lease = leases[0];
  expect(createHash("sha256").update(lease.exact_body).digest("hex")).toBe(lease.exact_body_sha256);
  expect(BotApiUpdateSchema.parse(JSON.parse(lease.exact_body))).toMatchObject({
    chip_refresh: { reason: "never_set", revision: 0, chat: { id: chat }, from: { id: chat } },
  });
  const completion = await call("bot_api_webhook_complete", {
    p_app, p_delivery: lease.delivery_id, p_lease_owner: "fixture", p_lease_fence: lease.lease_fence,
    p_config_epoch: lease.config_epoch, p_outcome: "accepted", p_http_status: 204,
  });
  expect(JSON.parse(completion).state).toBe("accepted");
});
