import { createHash, createPublicKey, verify } from "node:crypto";
import { readFileSync, writeFileSync } from "node:fs";

import { BotApiUpdateSchema, classifyBotApiRejection, parseAppLaunchV2Envelope } from "@atum-platform/app-protocol";
import { afterAll, afterEach, describe, expect, it, vi } from "vitest";
import { launchCodeHash } from "@/lib/app-launch";

// Behavioural vectors for @atum-platform/app-protocol: every case runs through the
// real handler, request validation, formatting, rich and chips composition, the
// real service and the real RPC error mapping. Only the database boundary (the
// RPC adapter and the panel RPC client), storage and the photo fetch are fakes.
// Regenerate the `response` fields with UPDATE_APP_PROTOCOL_VECTORS=1, then
// review the diff: a changed response is a contract change for every app.

const panelRpc = vi.hoisted(() => ({
  bot_panel_redeem: {
    outcome: "redeemed", replay: false, wire: {
      profile: "atum.app-launch/2", launch_id: "99999999-9999-4999-8999-999999999999", key_id: "launch-2026-12",
      signature: "S".repeat(86), payload_base64url: "eyJwcm9maWxlIjoiYXR1bS5hcHAtbGF1bmNoLzIifQ",
    },
  },
  bot_panel_link_attempt: {
    attempt_id: "88888888-8888-4888-8888-888888888888", app_version_id: "44444444-4444-4444-8444-444444444444",
    user_id: 281474976710901, expected_revision: 2,
  },
  bot_panel_complete_link: {
    profile: "atum.bot-link-completion/1", attempt_id: "88888888-8888-4888-8888-888888888888",
    app_version_id: "44444444-4444-4444-8444-444444444444", user_id: 281474976710901, expected_revision: 2,
    state: "linked", bot_id: "33333333-3333-4333-8333-333333333333", binding_revision: 3,
  },
  bot_panel_authorize: true,
} as Record<string, unknown>));
const callPanel = vi.hoisted(() => vi.fn(async (name: string): Promise<{
  data: unknown; error: { message: string } | null;
}> => ({ data: panelRpc[name], error: null })));
vi.mock("server-only", () => ({}));
vi.mock("@/lib/supabase/server", () => ({ createClient: async () => null }));
vi.mock("@/lib/admin", () => ({ isAdminUser: () => false }));
vi.mock("@/lib/supabase/service", () => ({
  createServiceRoleClient: () => ({
    schema: () => ({ rpc: callPanel }),
  }),
}));

import { mapRpcError } from "./errors";
import { handleBotFile, handleBotMethod } from "./handlers";
import type { NormalizedBotApiPhoto } from "./media";
import type { AppLaunchRouteSurface } from "./rich";
import type { ApprovedChatChipsSurface } from "./chips";
import type { BotApiRpcAdapter } from "./rpc";
import { createBotApiService } from "./service";

const VECTORS = "../../packages/app-protocol/vectors/bot-api-wire-1.json";
const CONFORMANCE = "../../packages/protocol/conformance";
const UPDATE = process.env.UPDATE_APP_PROTOCOL_VECTORS === "1";

interface VectorCase {
  name: string;
  request: { http_method: "GET" | "POST"; method?: string; file_path?: string; headers?: Record<string, string>; body?: unknown };
  platform: {
    flags: Array<"rich" | "chips">;
    scenario: string;
    launch_surface?: { route_ids: string[]; origins: string[] };
    chips_surface?: "approved" | "forbidden";
  };
  expect_reason: string | null;
  response?: { status: number; body: unknown };
}
const document = JSON.parse(readFileSync(VECTORS, "utf8")) as {
  token: string;
  updates: Record<string, { source: string; update: unknown }>;
  cases: VectorCase[];
};

const APP = "22222222-2222-4222-8222-222222222222";
const BOT = "33333333-3333-4333-8333-333333333333";
const auth = { app_id: APP, bot_id: BOT, key_id: "ABCDEFGHIJKL", access_epoch: 3 };
const chat = { id: 101, type: "private" as const, first_name: "Mai" };
const from = { id: 202, is_bot: true as const, first_name: "Atum bot" };
const fileId = "file_0123456789abcdef";
const fileUniqueId = "fu_0123456789abcdef";
const messageFor = (method: string) => method === "sendPhoto"
  ? { message_id: 45, date: 1792980004, chat, from, photo: [{ file_id: fileId, file_unique_id: fileUniqueId, width: 1, height: 1, file_size: 3 }], caption: "Daily card" }
  : { message_id: 44, date: 1792980003, chat, from, text: "Hello" };
const media = (path: string, appId = APP) => ({
  app_id: appId, bot_id: BOT, chat_id: 101, file_id: fileId, file_unique_id: fileUniqueId, file_path: path,
  file_size: 3, object_ref: `bot-api-objects/${path}`, mime_type: "image/jpeg" as const, expires_at: "2026-12-12T00:10:00.000Z",
});

function fakeRpc(scenario: string): BotApiRpcAdapter {
  const refuse = (code: string): never => { throw mapRpcError({ code: "P0001", message: code }); };
  const unexpected = () => { throw new Error("unexpected RPC in a vector case"); };
  return {
    tokenAuthenticate: async () => scenario === "unauthorized" ? refuse("bot_api_unauthorized") : auth,
    failedTokenRateLimitCheck: async () => ({ allowed: true, retry_after: 0, remaining: 9 }),
    rateLimitCheck: async (_app: string, bucket: string) => scenario === "chat_rate_limited" && bucket === "chat_send"
      ? { allowed: false, retry_after: 7, remaining: 0 }
      : { allowed: true, retry_after: 0, remaining: 29 },
    pairwiseId: async () => 202,
    webhookInfo: async () => ({ config_epoch: 1, info: { url: "https://app.example/api/atum-bot/webhook",
      has_custom_certificate: false as const, pending_update_count: 0, allowed_updates: ["message"] as ["message"], max_connections: 8 } }),
    webhookSet: async () => scenario === "webhook_stale_epoch" ? refuse("bot_api_stale_epoch") : { config_epoch: 2, dropped: 0, resumed: false },
    chatResolve: async () => scenario === "access_revoked" ? refuse("bot_api_access_revoked")
      : { app_id: APP, bot_id: BOT, chat_id: 101, room_ref: "!room:example.test", device_generation: 4 },
    outboundIdempotencyLookup: async () => scenario === "idempotent_replay"
      ? { outbound_id: "77777777-7777-4777-8777-777777777777", bot_id: BOT, message: messageFor("sendMessage"),
        state: "confirmed" as const, duplicate: true, matrix_txn_id: "atum-bot-0123456789abcdef" }
      : null,
    outboundReserve: async (input: { method: string }) => {
      if (scenario === "idempotency_conflict") refuse("bot_api_idempotency_conflict");
      if (scenario === "reserve_unavailable") throw mapRpcError({ message: "fetch failed" });
      return { outbound_id: "77777777-7777-4777-8777-777777777777", bot_id: BOT, message: messageFor(input.method),
        state: "reserved" as const, duplicate: false, matrix_txn_id: "atum-bot-0123456789abcdef" };
    },
    mediaFetch: async () => scenario === "file_expired" ? refuse("bot_api_file_expired") : media(`media/${APP}/101/0123456789abcdefghijklmnopqrstuv.jpg`),
    mediaResolvePath: async (path: string) => media(path, path.split("/")[1] ?? APP),
    chatChipsSet: async () => scenario === "chips_revision_mismatch"
      ? { conflict: true, conflict_reason: "revision_mismatch" as const, revision: 5, binding_revision: 2, unchanged: false }
      : scenario === "chips_binding_revision_mismatch"
        ? { conflict: true, conflict_reason: "binding_revision_mismatch" as const, revision: 3, binding_revision: 2, unchanged: false }
        : { conflict: false, revision: 4, unchanged: false },
    appRegister: unexpected, tokenPut: unexpected, tokenRevoke: unexpected, ingressAdmit: unexpected,
    webhookClaim: unexpected, webhookComplete: unexpected, outboundLease: unexpected, outboundClaim: unexpected,
    outboundPublish: unexpected, operatorPause: unexpected, operatorResume: unexpected, operatorDrop: unexpected,
    operatorReplay: unexpected, operatorSetMode: unexpected, health: unexpected, accessRevoke: unexpected, prune: unexpected,
  } as unknown as BotApiRpcAdapter;
}

const photo: NormalizedBotApiPhoto = {
  bytes: new Uint8Array([0xff, 0xd8, 0xff]), mimeType: "image/jpeg", extension: "jpg", width: 1, height: 1, sha256: "a".repeat(64),
};

async function run(vector: VectorCase): Promise<Response> {
  vi.stubEnv("BOT_API_RICH_EMIT", vector.platform.flags.includes("rich") ? "true" : "false");
  vi.stubEnv("BOT_API_CHIPS_EMIT", vector.platform.flags.includes("chips") ? "true" : "false");
  vi.stubEnv("BOT_API_HTML_FULL_EMIT", "false");
  vi.stubEnv("BOT_API_LINK_PREVIEW_EMIT", "false");
  const service = createBotApiService(fakeRpc(vector.platform.scenario), {
    uploadPhoto: async () => undefined,
    deletePhoto: async () => undefined,
    signPhoto: async (path) => `https://storage.example.test/${path}?token=signed`,
  });
  if (vector.platform.scenario === "link_already_completed") {
    callPanel.mockResolvedValueOnce({ data: null, error: { message: "bot_api_idempotency_conflict" } });
  }
  const { request } = vector;
  if (request.file_path !== undefined) {
    const url = `https://api.atumplatform.com/file/bot${document.token}/${request.file_path}`;
    return handleBotFile(new Request(url, { method: request.http_method }), document.token, request.file_path.split("/"), service);
  }
  const url = `https://api.atumplatform.com/bot${document.token}/${request.method}`;
  const init: RequestInit = { method: request.http_method, headers: { ...request.headers } };
  if (request.body !== undefined) {
    init.headers = { "content-type": "application/json", ...request.headers };
    init.body = JSON.stringify(request.body);
  }
  const surface = vector.platform.launch_surface;
  const launch = async (): Promise<AppLaunchRouteSurface | null> => surface
    ? { sessionRouteIds: new Set(surface.route_ids), allowedWebOrigins: new Set(surface.origins) }
    : null;
  const chips = async (): Promise<ApprovedChatChipsSurface> => vector.platform.chips_surface === "approved"
    ? { status: "approved", appVersionId: "44444444-4444-4444-8444-444444444444", slug: "vectors",
      iosNonCommerceRouteIds: new Set(), routeLabelsById: new Map() }
    : { status: "forbidden" };
  return handleBotMethod(new Request(url, init), document.token, request.method!, service,
    async () => photo, async () => undefined, launch, chips);
}

const observed = new Map<string, { status: number; body: unknown }>();

describe("app-protocol behavioural vectors", () => {
  afterEach(() => { vi.unstubAllEnvs(); });
  afterAll(() => {
    if (!UPDATE) return;
    for (const vector of document.cases) {
      const result = observed.get(vector.name);
      if (result) vector.response = result;
    }
    writeFileSync(VECTORS, `${JSON.stringify(document, null, 2)}\n`);
  });

  it.each(document.cases.map((vector) => [vector.name, vector] as const))("%s", async (_name, vector) => {
    const response = await run(vector);
    const body: unknown = await response.json();
    observed.set(vector.name, { status: response.status, body });
    if (!UPDATE) expect({ status: response.status, body }).toEqual(vector.response);
    if (response.ok) {
      expect(vector.expect_reason).toBeNull();
      if (vector.request.method === "getFile") {
        const path = (body as { result: { file_path: string } }).result.file_path;
        expect(path).toMatch(new RegExp(`^media/${APP}/101/[A-Za-z0-9_-]+[.]jpg$`));
        const download = await run({ ...vector, request: { http_method: "GET", file_path: path } });
        expect(download.status).toBe(302);
        expect(download.headers.get("location")).toBe(`https://storage.example.test/bot-api-objects/${path}?token=signed`);
      }
      return;
    }
    const envelope = body as { error_code: number; description: string };
    const match = classifyBotApiRejection(envelope.error_code, envelope.description);
    if (vector.platform.scenario === "link_already_completed") {
      expect(match?.definite).toBe(false);
    }
    if (response.status >= 500) expect(match).toBeUndefined();
    expect(match?.reason ?? null).toBe(vector.expect_reason);
  });

  it("ships update payloads identical to the conformance fixtures", () => {
    const pick = (file: string, key: string): unknown =>
      JSON.parse(readFileSync(`${CONFORMANCE}/${file}`, "utf8"))[key];
    for (const { source, update } of Object.values(document.updates)) {
      const [file, key] = source.split("#") as [string, string];
      expect(update).toEqual(pick(file, key));
      expect(BotApiUpdateSchema.safeParse(update).success).toBe(true);
    }
  });

  it("produces byte-identical responses and enforces request-digest replay for the captured v2 launch exchange", async () => {
    interface ExchangeStep<TResult> {
      launch: "primary" | "with_route";
      authority_state?: string;
      request: {
        http_method: "POST";
        method: "redeemLaunch" | "authorizeLaunch";
        raw_body_utf8: string;
        request_digest_sha256: string;
        body: Record<string, unknown>;
      };
      response: {
        status: number;
        raw_body_utf8: string;
        body: { ok: true; result: TResult };
      };
    }
    interface RedeemWireResult {
      outcome: "redeemed";
      replay: boolean;
      wire: {
        profile: string;
        launch_id: string;
        key_id: string;
        signature: string;
        payload_base64url: string;
      };
    }
    const exchange = JSON.parse(
      readFileSync("../../packages/app-protocol/vectors/app-launch-v2-exchange.json", "utf8"),
    ) as {
      version: string;
      fixture_key: { key_id: string; public_key_base64url: string };
      expected: { issuer: string; audience: string; app_id: string; app_version_id: string; bot_id: string; route_id: string };
      launches: Record<"primary" | "with_route", { launch_id: string; issued_at: string; expires_at: string; now: string; payload_utf8: string }>;
      redeem: ExchangeStep<RedeemWireResult>;
      redeem_replay: ExchangeStep<RedeemWireResult>;
      redeem_changed_request: ExchangeStep<{ outcome: "invalid" }>;
      redeem_with_route: ExchangeStep<RedeemWireResult>;
      authorize_true: ExchangeStep<boolean>;
      authorize_false: ExchangeStep<boolean>;
    };
    const service = createBotApiService(fakeRpc("ok"), {
      uploadPhoto: async () => undefined,
      deletePhoto: async () => undefined,
      signPhoto: async (path) => `https://storage.example.test/${path}?token=signed`,
    });
    const postRaw = (method: string, rawBodyUtf8: string) => handleBotMethod(
      new Request(`https://api.atumplatform.com/bot${document.token}/${method}`, {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: rawBodyUtf8,
      }),
      document.token,
      method,
      service,
    );

    // Stateful digest-enforcing simulation of 0400/0630 SQL authority (real PG17 proof lives in
    // app-launch-v2-exchange-native.test.ts). Never blindly returns expected outcomes from the vector.
    const availableByHash = new Map<string, { launchId: string; routeId: string; wire: RedeemWireResult["wire"] }>([
      [
        launchCodeHash(String(exchange.redeem.request.body.code)),
        {
          launchId: exchange.launches.primary.launch_id,
          routeId: exchange.expected.route_id,
          wire: exchange.redeem.response.body.result.wire,
        },
      ],
      [
        launchCodeHash(String(exchange.redeem_with_route.request.body.code)),
        {
          launchId: exchange.launches.with_route.launch_id,
          routeId: exchange.expected.route_id,
          wire: exchange.redeem_with_route.response.body.result.wire,
        },
      ],
    ]);
    const redemptions = new Map<string, { requestDigest: string; wire: RedeemWireResult["wire"] }>();
    const redeemedLaunches = new Set<string>();
    let consentCurrent = true;

    const prevImpl = callPanel.getMockImplementation();
    callPanel.mockImplementation(async (name: string, args?: Record<string, unknown>) => {
      if (name === "bot_panel_redeem") {
        const a = args as {
          p_hash: string; p_idempotency: string; p_request_digest: string;
          p_version: string; p_audience: string; p_route: string | null;
        };
        const existing = redemptions.get(a.p_idempotency);
        if (existing) {
          if (existing.requestDigest === a.p_request_digest && consentCurrent) {
            return { data: { outcome: "redeemed", replay: true, wire: existing.wire }, error: null };
          }
          return { data: { outcome: "invalid" }, error: null };
        }
        const entry = availableByHash.get(a.p_hash);
        if (
          !entry
          || !consentCurrent
          || a.p_version !== exchange.expected.app_version_id
          || a.p_audience !== exchange.expected.audience
          || (a.p_route !== null && a.p_route !== entry.routeId)
        ) {
          return { data: { outcome: "invalid" }, error: null };
        }
        availableByHash.delete(a.p_hash);
        redemptions.set(a.p_idempotency, { requestDigest: a.p_request_digest, wire: entry.wire });
        redeemedLaunches.add(entry.launchId);
        return { data: { outcome: "redeemed", replay: false, wire: entry.wire }, error: null };
      }
      if (name === "bot_panel_authorize") {
        const a = args as { p_launch: string };
        return { data: consentCurrent && redeemedLaunches.has(a.p_launch), error: null };
      }
      return { data: panelRpc[name], error: null };
    });

    try {
      const sha256Hex = (utf8: string) => createHash("sha256").update(utf8, "utf8").digest("hex");
      const publicKey = createPublicKey({
        key: Buffer.concat([
          Buffer.from("302a300506032b6570032100", "hex"),
          Buffer.from(exchange.fixture_key.public_key_base64url, "base64url"),
        ]),
        format: "der",
        type: "spki",
      });
      const verifyWire = (wire: RedeemWireResult["wire"], now: string) => parseAppLaunchV2Envelope(wire, {
        issuer: exchange.expected.issuer,
        audience: exchange.expected.audience,
        appId: exchange.expected.app_id,
        appVersionId: exchange.expected.app_version_id,
        botId: exchange.expected.bot_id,
        routeId: exchange.expected.route_id,
        now: new Date(now),
        verify: (input, signature, keyId) => keyId === exchange.fixture_key.key_id
          && verify(null, input, publicKey, Buffer.from(signature, "base64url")),
      });

      // 1. Primary redeem (no route_id).
      expect(sha256Hex(exchange.redeem.request.raw_body_utf8)).toBe(exchange.redeem.request.request_digest_sha256);
      const redeemRes = await postRaw(exchange.redeem.request.method, exchange.redeem.request.raw_body_utf8);
      expect(redeemRes.status).toBe(exchange.redeem.response.status);
      expect(await redeemRes.text()).toBe(exchange.redeem.response.raw_body_utf8);

      // 2. Identical replay (exact same raw request bytes -> replay: true).
      expect(exchange.redeem_replay.request.raw_body_utf8).toBe(exchange.redeem.request.raw_body_utf8);
      const replayRes = await postRaw(exchange.redeem_replay.request.method, exchange.redeem_replay.request.raw_body_utf8);
      expect(replayRes.status).toBe(exchange.redeem_replay.response.status);
      expect(await replayRes.text()).toBe(exchange.redeem_replay.response.raw_body_utf8);

      // 3. Changed request under same idempotency_key (adding route_id) -> invalid.
      expect(sha256Hex(exchange.redeem_changed_request.request.raw_body_utf8))
        .toBe(exchange.redeem_changed_request.request.request_digest_sha256);
      expect(exchange.redeem_changed_request.request.request_digest_sha256)
        .not.toBe(exchange.redeem.request.request_digest_sha256);
      const changedRes = await postRaw(
        exchange.redeem_changed_request.request.method,
        exchange.redeem_changed_request.request.raw_body_utf8,
      );
      expect(changedRes.status).toBe(exchange.redeem_changed_request.response.status);
      expect(await changedRes.text()).toBe(exchange.redeem_changed_request.response.raw_body_utf8);

      // 4. authorizeLaunch under eligible consent state -> true.
      const authTrueRes = await postRaw(
        exchange.authorize_true.request.method,
        exchange.authorize_true.request.raw_body_utf8,
      );
      expect(authTrueRes.status).toBe(exchange.authorize_true.response.status);
      expect(await authTrueRes.text()).toBe(exchange.authorize_true.response.raw_body_utf8);

      // 5. Consent withdrawn -> authorizeLaunch -> false.
      consentCurrent = false;
      const authFalseRes = await postRaw(
        exchange.authorize_false.request.method,
        exchange.authorize_false.request.raw_body_utf8,
      );
      expect(authFalseRes.status).toBe(exchange.authorize_false.response.status);
      expect(await authFalseRes.text()).toBe(exchange.authorize_false.response.raw_body_utf8);

      // 6. Consent restored -> separate launch redeemed with explicit route_id -> replay: false.
      consentCurrent = true;
      expect(sha256Hex(exchange.redeem_with_route.request.raw_body_utf8))
        .toBe(exchange.redeem_with_route.request.request_digest_sha256);
      const withRouteRes = await postRaw(
        exchange.redeem_with_route.request.method,
        exchange.redeem_with_route.request.raw_body_utf8,
      );
      expect(withRouteRes.status).toBe(exchange.redeem_with_route.response.status);
      expect(await withRouteRes.text()).toBe(exchange.redeem_with_route.response.raw_body_utf8);

      // Verify both signed envelopes against exact SQL-emitted payload_utf8 bytes.
      expect(verifyWire(exchange.redeem.response.body.result.wire, exchange.launches.primary.now).payload_utf8)
        .toBe(exchange.launches.primary.payload_utf8);
      expect(verifyWire(exchange.redeem_with_route.response.body.result.wire, exchange.launches.with_route.now).payload_utf8)
        .toBe(exchange.launches.with_route.payload_utf8);
    } finally {
      if (prevImpl) callPanel.mockImplementation(prevImpl);
      else callPanel.mockReset();
    }
  });
});
