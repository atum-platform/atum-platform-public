import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
vi.mock("server-only", () => ({}));
import {
  APP_BOT_CHAT_CHIPS_PROFILE,
  BOT_API_CHIPS_DEFAULT_TTL_MS,
  BOT_API_CHIPS_MAX_TTL_MS,
} from "@atum/protocol/bot-api";
import { AppRegistrationSchema, appRegistrationDigest, appRegistrations } from "@/lib/app-registration";
import { appBotsUser } from "@/lib/app-bots/user";
import {
  composeStoredChatChips,
  resolveApprovedChatChipsSurface,
  type ApprovedChatChipsSurface,
} from "./chips";
import { handleBotMethod } from "./handlers";
import type { BotApiRpcAdapter } from "./rpc";
import { createBotApiService } from "./service";

const TOKEN = "atum_ABCDEFGHIJKL_xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx";
const APP_ID = "11111111-1111-4111-8111-111111111111";
const APP_VERSION_ID = "33333333-3333-4333-8333-333333333333";
const BOT_ID = "11111111-1111-4111-8111-111111111111";
const APPROVED_ORIGIN = "https://neutral.example";

function makeApprovedRegistrationJson(options: { chatChips?: boolean; iosNonCommerceRouteIds?: string[] } = {}): string {
  return JSON.stringify([
    {
      appId: APP_ID,
      specialist: {
        id: "neutral_app",
        name: "Neutral App",
        subtitle: null,
        status: "live",
        accent: null,
        verified: true,
        rosterOrder: 1,
        avatar: null,
        protocolCapabilities: [],
        sharedMemoryCategories: [],
      },
      artifactAccess: "linked_subject",
      ordinaryProfile: "atum.turn/1",
      memoryContext: "not_supplied",
      connection: { authorizeUrl: `${APPROVED_ORIGIN}/oauth/authorize` },
      surface: {
        web_origin: APPROVED_ORIGIN,
        panel_menu: [
          { id: "inbox", label_vi: "Hộp thư", label_en: "Inbox", icon: "tray", path: "/inbox" },
          { id: "shop", label_vi: "Cửa hàng", label_en: "Store", icon: "storefront", path: "/shop" },
        ],
        composer_actions: [],
        ...(options.chatChips ? { chat_chips: true } : {}),
        ...(options.iosNonCommerceRouteIds ? { ios_non_commerce_route_ids: options.iosNonCommerceRouteIds } : {}),
      },
    },
  ]);
}

function makeApprovedSurface(overrides: Partial<Extract<ApprovedChatChipsSurface, { status: "approved" }>> = {}): ApprovedChatChipsSurface {
  return {
    status: "approved",
    appVersionId: APP_VERSION_ID,
    slug: "neutral_app",
    iosNonCommerceRouteIds: new Set(["inbox"]),
    routeLabelsById: new Map([
      ["inbox", { vi: "Hộp thư", en: "Inbox" }],
      ["shop", { vi: "Cửa hàng", en: "Store" }],
    ]),
    ...overrides,
  };
}

function makeMockRpc(overrides: Partial<BotApiRpcAdapter> = {}): BotApiRpcAdapter {
  return {
    appRegister: vi.fn(),
    tokenPut: vi.fn(),
    tokenAuthenticate: vi.fn().mockResolvedValue({ app_id: APP_ID, bot_id: BOT_ID, key_id: "ABCDEFGHIJKL", access_epoch: 1 }),
    tokenRevoke: vi.fn(),
    pairwiseId: vi.fn().mockResolvedValue(42),
    ingressAdmit: vi.fn(),
    webhookSet: vi.fn().mockResolvedValue({ config_epoch: 2, dropped: 0, resumed: false }),
    webhookInfo: vi.fn().mockResolvedValue({
      config_epoch: 1,
      info: { url: "", has_custom_certificate: false, pending_update_count: 0, allowed_updates: ["message"], max_connections: 8 },
    }),
    webhookClaim: vi.fn(),
    webhookComplete: vi.fn(),
    chatResolve: vi.fn(),
    outboundReserve: vi.fn(),
    outboundIdempotencyLookup: vi.fn(),
    outboundLease: vi.fn(),
    outboundClaim: vi.fn(),
    outboundPublish: vi.fn(),
    mediaFetch: vi.fn(),
    mediaResolvePath: vi.fn(),
    rateLimitCheck: vi.fn().mockResolvedValue({ allowed: true, retry_after: 0, remaining: 5 }),
    failedTokenRateLimitCheck: vi.fn().mockResolvedValue({ allowed: true, retry_after: 0, remaining: 5 }),
    chatChipsSet: vi.fn().mockResolvedValue({ conflict: false, revision: 1, unchanged: false }),
    operatorPause: vi.fn(),
    operatorResume: vi.fn(),
    operatorDrop: vi.fn(),
    operatorReplay: vi.fn(),
    operatorSetMode: vi.fn(),
    health: vi.fn(),
    accessRevoke: vi.fn(),
    prune: vi.fn(),
    ...overrides,
  };
}

const surfaceResolver = vi.fn().mockResolvedValue({
  allowedWebOrigins: new Set([APPROVED_ORIGIN]),
  sessionRouteIds: new Set(["inbox", "shop"]),
});

describe("Bot API v1.3 composer nudge chips (Shell)", () => {
  const prevChipsEmit = process.env.BOT_API_CHIPS_EMIT;
  const prevRichEmit = process.env.BOT_API_RICH_EMIT;
  const prevRegs = process.env.ATUM_APP_REGISTRATIONS_JSON;

  beforeEach(() => {
    delete process.env.BOT_API_CHIPS_EMIT;
    delete process.env.BOT_API_RICH_EMIT;
    process.env.ATUM_APP_REGISTRATIONS_JSON = makeApprovedRegistrationJson({
      chatChips: true,
      iosNonCommerceRouteIds: ["inbox"],
    });
    surfaceResolver.mockClear();
  });

  afterEach(() => {
    if (prevChipsEmit === undefined) delete process.env.BOT_API_CHIPS_EMIT;
    else process.env.BOT_API_CHIPS_EMIT = prevChipsEmit;
    if (prevRichEmit === undefined) delete process.env.BOT_API_RICH_EMIT;
    else process.env.BOT_API_RICH_EMIT = prevRichEmit;
    if (prevRegs === undefined) delete process.env.ATUM_APP_REGISTRATIONS_JSON;
    else process.env.ATUM_APP_REGISTRATIONS_JSON = prevRegs;
  });

  it("composes chips with default 7d TTL, validates TTL bounds, and enforces 4 KiB ceiling", () => {
    const now = 1_765_000_000_000;
    const composed = composeStoredChatChips(
      [
        { id: "nudge_1", text: "Quick ask", tone: "accent", icon: "sparkle", dismissible: true, atum_reply: {} },
        { id: "nudge_2", text: "Open inbox", url: `${APPROVED_ORIGIN}/inbox`, atum_route: { route_id: "inbox", start_param: "u1" } },
      ],
      now,
    );
    expect(composed.chips).toHaveLength(2);
    expect(composed.chips[0]).toMatchObject({
      id: "nudge_1",
      kind: "reply",
      label: "Quick ask",
      text: "Quick ask",
      tone: "accent",
      icon: "sparkle",
      expires_at: now + BOT_API_CHIPS_DEFAULT_TTL_MS,
      dismissible: true,
    });
    expect(composed.maxExpiresAtIso).toBe(new Date(now + BOT_API_CHIPS_DEFAULT_TTL_MS).toISOString());

    const composedLater = composeStoredChatChips(
      [
        { id: "nudge_1", text: "Quick ask", tone: "accent", icon: "sparkle", dismissible: true, atum_reply: {} },
        { id: "nudge_2", text: "Open inbox", url: `${APPROVED_ORIGIN}/inbox`, atum_route: { route_id: "inbox", start_param: "u1" } },
      ],
      now + 60_000,
    );
    expect(composedLater.contentSha256).toBe(composed.contentSha256);

    expect(() => composeStoredChatChips([{ id: "past", text: "Past", expires_at: now - 1, atum_reply: {} }], now)).toThrow();
    expect(() => composeStoredChatChips([{ id: "far", text: "Far", expires_at: now + BOT_API_CHIPS_MAX_TTL_MS + 1, atum_reply: {} }], now)).toThrow();

    const hugeUrl = `${APPROVED_ORIGIN}/${"a".repeat(1200)}`;
    expect(() => composeStoredChatChips([
      { id: "b1", text: "One", url: hugeUrl },
      { id: "b2", text: "Two", url: hugeUrl },
      { id: "b3", text: "Three", url: hugeUrl },
      { id: "b4", text: "Four", url: hugeUrl },
    ], now)).toThrow(/too large/i);
  });

  it("refuses unapproved digest in resolveApprovedChatChipsSurface even when JSON stages chat_chips: true", async () => {
    const mockDb = {
      schema: () => ({
        from: (table: string) => ({
          select: () => ({
            // `atum.apps.slug` cannot hold "neutral_app" (0012), so the identity lookup by id finds no
            // row and falls back to the bundled entry; the bundled rule's own query is by slug.
            eq: (column: string) => ({
              maybeSingle: async () =>
                table === "apps" && column === "id" ? { data: null, error: null }
                : table === "apps"
                  ? {
                      data: {
                        id: APP_ID,
                        slug: "neutral_app",
                        status: "active",
                        active_version_id: APP_VERSION_ID,
                        room_context_profile: null,
                        advisory_context_profile: null,
                        verification_tier: "verified",
                      },
                      error: null,
                    }
                  : {
                      data: {
                        id: APP_VERSION_ID,
                        app_id: APP_ID,
                        status: "approved",
                        conformance_status: "passed",
                        // Mismatched digest (staged chat_chips: true not yet approved!)
                        manifest_digest: "0".repeat(64),
                        runtime_kind: "remote",
                      },
                      error: null,
                    },
            }),
          }),
        }),
      }),
    };
    const res = await resolveApprovedChatChipsSurface(APP_ID, mockDb as any, process.env);
    expect(res).toEqual({ status: "forbidden" });
  });

  it("fails closed when BOT_API_CHIPS_EMIT is off (setChatChips, getCapabilities, setWebhook)", async () => {
    const rpc = makeMockRpc();
    const service = createBotApiService(rpc);
    const chipsResolver = vi.fn().mockResolvedValue(makeApprovedSurface());

    const setRes = await handleBotMethod(
      new Request(`https://api.atumplatform.com/api/bot-api/${TOKEN}/setChatChips`, {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({ chat_id: 4821, chips: [] }),
      }),
      TOKEN,
      "setChatChips",
      service,
      undefined,
      undefined,
      surfaceResolver,
      chipsResolver,
    );
    expect(setRes.status).toBe(400);
    expect(await setRes.json()).toMatchObject({ ok: false, description: "Bad Request: unsupported_method: setChatChips" });

    const capRes = await handleBotMethod(
      new Request(`https://api.atumplatform.com/api/bot-api/${TOKEN}/getCapabilities`, { method: "GET" }),
      TOKEN,
      "getCapabilities",
      service,
      undefined,
      undefined,
      surfaceResolver,
      chipsResolver,
    );
    expect(capRes.status).toBe(200);
    expect(await capRes.json()).toEqual({ ok: true, result: { spec_level: "atum.bot-api/1.1", features: [] } });

    const hookRes = await handleBotMethod(
      new Request(`https://api.atumplatform.com/api/bot-api/${TOKEN}/setWebhook`, {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({ url: `${APPROVED_ORIGIN}/hook`, secret_token: "sec1", allowed_updates: ["message", "chip_dismiss"] }),
      }),
      TOKEN,
      "setWebhook",
      service,
      undefined,
      vi.fn().mockResolvedValue(undefined),
    );
    expect(hookRes.status).toBe(400);
  });

  it("enforces digest-verified approval, SQL version fence, route validation, isolated chat_chips bucket, and 409 CAS", async () => {
    process.env.BOT_API_CHIPS_EMIT = "true";
    process.env.BOT_API_RICH_EMIT = "true";

    // Unapproved digest -> 403 on setChatChips and omitted from getCapabilities
    const forbiddenResolver = vi.fn().mockResolvedValue({ status: "forbidden" } satisfies ApprovedChatChipsSurface);
    const rpcUnapproved = makeMockRpc();
    const denied = await handleBotMethod(
      new Request(`https://api.atumplatform.com/api/bot-api/${TOKEN}/setChatChips`, {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({ chat_id: 4821, chips: [] }),
      }),
      TOKEN,
      "setChatChips",
      createBotApiService(rpcUnapproved),
      undefined,
      undefined,
      surfaceResolver,
      forbiddenResolver,
    );
    expect(denied.status).toBe(403);

    const capUnapproved = await handleBotMethod(
      new Request(`https://api.atumplatform.com/api/bot-api/${TOKEN}/getCapabilities`, { method: "GET" }),
      TOKEN,
      "getCapabilities",
      createBotApiService(rpcUnapproved),
      undefined,
      undefined,
      surfaceResolver,
      forbiddenResolver,
    );
    expect(await capUnapproved.json()).toEqual({ ok: true, result: { spec_level: "atum.bot-api/1.2", features: ["rich"] } });

    // Approved app -> getCapabilities advertises 1.3 + rich + chat_chips while getMe stays strict v1.1
    const approvedResolver = vi.fn().mockResolvedValue(makeApprovedSurface());
    const rpc = makeMockRpc();
    const service = createBotApiService(rpc);

    const meRes = await handleBotMethod(
      new Request(`https://api.atumplatform.com/api/bot-api/${TOKEN}/getMe`, { method: "GET" }),
      TOKEN,
      "getMe",
      service,
    );
    expect(await meRes.json()).toEqual({ ok: true, result: { id: 42, is_bot: true, first_name: "Atum bot" } });

    const capRes = await handleBotMethod(
      new Request(`https://api.atumplatform.com/api/bot-api/${TOKEN}/getCapabilities`, { method: "GET" }),
      TOKEN,
      "getCapabilities",
      service,
      undefined,
      undefined,
      surfaceResolver,
      approvedResolver,
    );
    expect(await capRes.json()).toEqual({ ok: true, result: { spec_level: "atum.bot-api/1.3", features: ["rich", "chat_chips"] } });

    // Undeclared route_id rejected with BUTTON_ROUTE_INVALID before rate charge
    const badRoute = await handleBotMethod(
      new Request(`https://api.atumplatform.com/api/bot-api/${TOKEN}/setChatChips`, {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({
          chat_id: 4821,
          chips: [{ id: "r1", text: "Bad", url: `${APPROVED_ORIGIN}/nope`, atum_route: { route_id: "undeclared" } }],
        }),
      }),
      TOKEN,
      "setChatChips",
      service,
      undefined,
      undefined,
      surfaceResolver,
      approvedResolver,
    );
    expect(badRoute.status).toBe(400);
    expect((await badRoute.json()).description).toContain("BUTTON_ROUTE_INVALID");

    // Valid setChatChips passes expectedAppVersionId and charges isolated chat_chips bucket
    const okRes = await handleBotMethod(
      new Request(`https://api.atumplatform.com/api/bot-api/${TOKEN}/setChatChips`, {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({
          chat_id: 4821,
          expected_revision: 0,
          chips: [{ id: "r1", text: "Open inbox", url: `${APPROVED_ORIGIN}/inbox`, atum_route: { route_id: "inbox" } }],
        }),
      }),
      TOKEN,
      "setChatChips",
      service,
      undefined,
      undefined,
      surfaceResolver,
      approvedResolver,
    );
    expect(okRes.status).toBe(200);
    expect(await okRes.json()).toEqual({ ok: true, result: { revision: 1, unchanged: false } });
    expect(rpc.chatChipsSet).toHaveBeenCalledWith(expect.objectContaining({ expectedAppVersionId: APP_VERSION_ID }));
    expect(rpc.rateLimitCheck).toHaveBeenCalledWith(APP_ID, "chat_chips", "4821", 1);
    expect(rpc.rateLimitCheck).not.toHaveBeenCalledWith(APP_ID, "chat_send", expect.anything(), expect.anything());

    // CAS conflict returns 409 with parameters.current_revision
    const conflictRpc = makeMockRpc({
      chatChipsSet: vi.fn().mockResolvedValue({ conflict: true, revision: 7, unchanged: false }),
    });
    const conflictRes = await handleBotMethod(
      new Request(`https://api.atumplatform.com/api/bot-api/${TOKEN}/setChatChips`, {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({ chat_id: 4821, expected_revision: 5, chips: [] }),
      }),
      TOKEN,
      "setChatChips",
      createBotApiService(conflictRpc),
      undefined,
      undefined,
      surfaceResolver,
      approvedResolver,
    );
    expect(conflictRes.status).toBe(409);
    expect(await conflictRes.json()).toEqual({
      ok: false,
      error_code: 409,
      description: "Conflict: revision_mismatch",
      parameters: { current_revision: 7 },
    });

    // Binding-revision precondition conflict returns 409 with current_binding_revision
    const bindingConflictRpc = makeMockRpc({
      chatChipsSet: vi.fn().mockResolvedValue({
        conflict: true,
        conflict_reason: "binding_revision_mismatch",
        revision: 0,
        binding_revision: 3,
        unchanged: false,
      }),
    });
    const bindingConflictRes = await handleBotMethod(
      new Request(`https://api.atumplatform.com/api/bot-api/${TOKEN}/setChatChips`, {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({ chat_id: 4821, expected_revision: 0, expected_binding_revision: 1, chips: [] }),
      }),
      TOKEN,
      "setChatChips",
      createBotApiService(bindingConflictRpc),
      undefined,
      undefined,
      surfaceResolver,
      approvedResolver,
    );
    expect(bindingConflictRpc.chatChipsSet).toHaveBeenCalledWith(expect.objectContaining({
      expectedRevision: 0,
      expectedBindingRevision: 1,
    }));
    expect(bindingConflictRes.status).toBe(409);
    expect(await bindingConflictRes.json()).toEqual({
      ok: false,
      error_code: 409,
      description: "Conflict: binding_revision_mismatch",
      parameters: { current_revision: 0, current_binding_revision: 3 },
    });
  });

  it("enforces live 1:1 room verifier, canonical room, version approval, and strict iOS non-commerce projection", async () => {
    process.env.BOT_API_CHIPS_EMIT = "true";
    const futureMs = Date.now() + 3_600_000;
    const verifyStartRoom = vi.fn().mockResolvedValue(true);
    const rpc = vi.fn(async (name: string) => {
      if (name === "app_bot_status") {
        return {
          profile: "atum.app-bot-status/1",
          room_id: "!dm1:chat.example",
          bot: { user_id: "@app-neutral:chat.example" },
        };
      }
      if (name === "matrix_app_bot_chat_chips_read") {
        return {
          profile: APP_BOT_CHAT_CHIPS_PROFILE,
          revision: 3,
          cleared: false,
          chips: [
            {
              instance_id: "chip_a1b2c3d4e5f6g7h8i9j0k1",
              id: "reply_1",
              kind: "reply",
              label: "Ask",
              text: "Ask now",
              tone: "accent",
              expires_at: futureMs,
              dismissible: true,
            },
            {
              instance_id: "chip_b1b2c3d4e5f6g7h8i9j0k2",
              id: "route_ok",
              kind: "route",
              label: "Dynamic promo text",
              route_id: "inbox",
              url: `${APPROVED_ORIGIN}/inbox`,
              tone: "neutral",
              expires_at: futureMs,
              dismissible: false,
            },
            {
              instance_id: "chip_c1b2c3d4e5f6g7h8i9j0k3",
              id: "route_shop",
              kind: "route",
              label: "Buy credits",
              route_id: "shop",
              url: `${APPROVED_ORIGIN}/shop`,
              tone: "neutral",
              expires_at: futureMs,
              dismissible: false,
            },
            {
              instance_id: "chip_z1y2x3w4v5u6t7s8r9q0p1",
              id: "url_1",
              kind: "url",
              label: "External",
              url: `${APPROVED_ORIGIN}/docs`,
              tone: "neutral",
              expires_at: futureMs,
              dismissible: false,
            },
          ],
        };
      }
      if (name === "matrix_app_bot_chat_chips_dismiss") {
        return { conflict: true, revision: 4 };
      }
      throw new Error(`unexpected rpc ${name}`);
    });

    const domain = appBotsUser(rpc, {
      enabled: () => true,
      appId: () => APP_ID,
      publicOrigin: () => "https://api.atumplatform.com",
      verifyStartRoom,
      resolveChatChipsSurface: vi.fn().mockResolvedValue(makeApprovedSurface()),
      budget: async () => undefined,
    });
    const owner = { principal: "22222222-2222-4222-8222-222222222222", issuer: "https://auth.example", subject: "sub1" } as any;

    // Desktop receives all 4 chips with private, no-store header after live room verification
    const desktopRes = await domain(
      owner,
      new Request("https://api.atumplatform.com/api/matrix/v1/apps/neutral_app/bot/chips?room_id=!dm1:chat.example"),
      { kind: "app-bot", slug: "neutral_app", action: "chips" },
      "desktop",
    );
    expect(desktopRes.status).toBe(200);
    expect(desktopRes.headers.get("cache-control")).toBe("private, no-store");
    expect(verifyStartRoom).toHaveBeenCalledWith(owner, "!dm1:chat.example", "@app-neutral:chat.example");
    const desktopBody = await desktopRes.json();
    expect(desktopBody.chips.map((c: { id: string }) => c.id)).toEqual(["reply_1", "route_ok", "route_shop", "url_1"]);

    // iOS drops url-only AND unreviewed shop route, replaces route_ok label with reviewed EN label, and omits raw url!
    const iosRes = await domain(
      owner,
      new Request("https://api.atumplatform.com/api/matrix/v1/apps/neutral_app/bot/chips?room_id=!dm1:chat.example", {
        headers: { "accept-language": "en-US,en;q=0.9" },
      }),
      { kind: "app-bot", slug: "neutral_app", action: "chips" },
      "ios",
    );
    expect(iosRes.status).toBe(200);
    const iosBody = await iosRes.json();
    expect(iosBody.chips.map((c: { id: string }) => c.id)).toEqual(["reply_1", "route_ok"]);
    expect(iosBody.chips[1]).toMatchObject({ id: "route_ok", kind: "route", route_id: "inbox", label: "Inbox" });
    expect("url" in iosBody.chips[1]).toBe(false);

    // Room verifier returning false (encrypted/group/tombstone) fails closed empty on GET and 403 on POST
    verifyStartRoom.mockResolvedValueOnce(false);
    const unsafeRoomRead = await domain(
      owner,
      new Request("https://api.atumplatform.com/api/matrix/v1/apps/neutral_app/bot/chips?room_id=!dm1:chat.example"),
      { kind: "app-bot", slug: "neutral_app", action: "chips" },
      "desktop",
    );
    expect(await unsafeRoomRead.json()).toEqual({ profile: APP_BOT_CHAT_CHIPS_PROFILE, revision: 0, cleared: false, chips: [] });

    verifyStartRoom.mockResolvedValueOnce(false);
    await expect(domain(
      owner,
      new Request("https://api.atumplatform.com/api/matrix/v1/apps/neutral_app/bot/chips/dismiss", {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({
          room_id: "!dm1:chat.example",
          instance_id: "chip_a1b2c3d4e5f6g7h8i9j0k1",
          expected_revision: 3,
        }),
      }),
      { kind: "app-bot", slug: "neutral_app", action: "chips-dismiss" },
      "ios",
    )).rejects.toMatchObject({ status: 403 });

    // Non-canonical room fails closed empty on GET
    const nonCanonicalRead = await domain(
      owner,
      new Request("https://api.atumplatform.com/api/matrix/v1/apps/neutral_app/bot/chips?room_id=!stale:chat.example"),
      { kind: "app-bot", slug: "neutral_app", action: "chips" },
      "desktop",
    );
    expect(await nonCanonicalRead.json()).toEqual({ profile: APP_BOT_CHAT_CHIPS_PROFILE, revision: 0, cleared: false, chips: [] });

    // Dismiss CAS conflict returns 409 with current revision
    const dismissRes = await domain(
      owner,
      new Request("https://api.atumplatform.com/api/matrix/v1/apps/neutral_app/bot/chips/dismiss", {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({
          room_id: "!dm1:chat.example",
          instance_id: "chip_a1b2c3d4e5f6g7h8i9j0k1",
          expected_revision: 3,
        }),
      }),
      { kind: "app-bot", slug: "neutral_app", action: "chips-dismiss" },
      "ios",
    );
    expect(dismissRes.status).toBe(409);
    expect(dismissRes.headers.get("cache-control")).toBe("private, no-store");
    expect(await dismissRes.json()).toEqual({ error: "revision_mismatch", revision: 4 });
  });

  it("keeps existing bundled registration digests unchanged and requires starter_chips routes to be iOS-reviewed non-commerce", () => {
    delete process.env.ATUM_APP_REGISTRATIONS_JSON;
    const bundled = appRegistrations({});
    expect(bundled.length).toBeGreaterThan(0);
    for (const entry of bundled) {
      expect(appRegistrationDigest(entry)).toMatch(/^[a-f0-9]{64}$/u);
    }

    // Rejects starter_chips route not listed in ios_non_commerce_route_ids
    const unreviewedRoute = JSON.parse(makeApprovedRegistrationJson({ chatChips: true, iosNonCommerceRouteIds: ["inbox"] }))[0];
    unreviewedRoute.surface.starter_chips = [
      {
        id: "shop_starter",
        label: { vi: "Cửa hàng", en: "Store" },
        action: { kind: "route", route_id: "shop" },
      },
    ];
    expect(AppRegistrationSchema.safeParse(unreviewedRoute).success).toBe(false);

    // Accepts starter_chips route listed in ios_non_commerce_route_ids
    const reviewedRoute = JSON.parse(makeApprovedRegistrationJson({ chatChips: true, iosNonCommerceRouteIds: ["inbox"] }))[0];
    reviewedRoute.surface.starter_chips = [
      {
        id: "inbox_starter",
        label: { vi: "Hộp thư", en: "Inbox" },
        action: { kind: "route", route_id: "inbox" },
      },
    ];
    expect(AppRegistrationSchema.safeParse(reviewedRoute).success).toBe(true);
  });

  describe("iOS reviewed chip labels and route variants", () => {
    const approvedDb = (digest: string) => ({
      schema: () => ({
        from: (table: string) => ({
          select: () => ({
            eq: (column: string) => ({
              maybeSingle: async () => table === "apps" && column === "id" ? { data: null, error: null }
                : table === "apps"
                ? { data: { id: APP_ID, slug: "neutral_app", status: "active", active_version_id: APP_VERSION_ID,
                    room_context_profile: null, advisory_context_profile: null, verification_tier: "verified" }, error: null }
                : { data: { id: APP_VERSION_ID, app_id: APP_ID, status: "approved", conformance_status: "passed",
                    manifest_digest: digest, runtime_kind: "remote" }, error: null },
            }),
          }),
        }),
      }),
    });
    const reviewedRegistration = () => {
      const entry = JSON.parse(makeApprovedRegistrationJson({ chatChips: true, iosNonCommerceRouteIds: ["inbox", "shop-reader"] }))[0];
      entry.surface.panel_menu[1].ios_route = { id: "shop-reader", path: "/reader/shop" };
      entry.surface.chip_labels = { route_ok: { vi: "Mở hộp thư hôm nay", en: "Open today's inbox" } };
      return entry;
    };
    const futureMs = Date.now() + 3_600_000;
    const storedChips = [
      { instance_id: "chip_a1b2c3d4e5f6g7h8i9j0k1", id: "reply_1", kind: "reply", label: "Ask", text: "Ask now",
        tone: "accent", expires_at: futureMs, dismissible: true },
      { instance_id: "chip_b1b2c3d4e5f6g7h8i9j0k2", id: "route_ok", kind: "route", label: "Dynamic promo text",
        route_id: "inbox", start_param: "today", url: `${APPROVED_ORIGIN}/inbox`, tone: "neutral", expires_at: futureMs, dismissible: false },
      { instance_id: "chip_c1b2c3d4e5f6g7h8i9j0k3", id: "route_reader", kind: "route", label: "Read the shop",
        route_id: "shop-reader", url: `${APPROVED_ORIGIN}/reader/shop`, tone: "neutral", expires_at: futureMs, dismissible: false },
      { instance_id: "chip_d1b2c3d4e5f6g7h8i9j0k4", id: "route_shop", kind: "route", label: "Buy credits",
        route_id: "shop", url: `${APPROVED_ORIGIN}/shop`, tone: "neutral", expires_at: futureMs, dismissible: false },
    ];
    const readChips = async (surface: ApprovedChatChipsSurface, transport: "desktop" | "ios", locale = "vi", chips = storedChips) => {
      const rpc = vi.fn(async (name: string) => {
        if (name === "app_bot_status") return { profile: "atum.app-bot-status/1", room_id: "!dm1:chat.example", bot: { user_id: "@app-neutral:chat.example" } };
        if (name === "matrix_app_bot_chat_chips_read") return { profile: APP_BOT_CHAT_CHIPS_PROFILE, revision: 3, cleared: false, chips };
        throw new Error(`unexpected rpc ${name}`);
      });
      const domain = appBotsUser(rpc, { enabled: () => true, appId: () => APP_ID, publicOrigin: () => "https://api.atumplatform.com",
        verifyStartRoom: vi.fn().mockResolvedValue(true), resolveChatChipsSurface: vi.fn().mockResolvedValue(surface), budget: async () => undefined });
      const response = await domain({ principal: "22222222-2222-4222-8222-222222222222", issuer: "https://auth.example", subject: "sub1" } as any,
        new Request("https://api.atumplatform.com/api/matrix/v1/apps/neutral_app/bot/chips?room_id=!dm1:chat.example", { headers: { "accept-language": locale } }),
        { kind: "app-bot", slug: "neutral_app", action: "chips" }, transport);
      expect(response.status).toBe(200);
      return response.text();
    };

    it("resolves a variant's reviewed label from its parent item and carries the reviewed chip labels", async () => {
      process.env.ATUM_APP_REGISTRATIONS_JSON = JSON.stringify([reviewedRegistration()]);
      const resolved = await resolveApprovedChatChipsSurface(APP_ID, approvedDb(appRegistrationDigest(reviewedRegistration())) as any, process.env);
      expect(resolved).toMatchObject({ status: "approved" });
      if (resolved.status !== "approved") return;
      expect(resolved.routeLabelsById.get("shop-reader")).toEqual({ vi: "Cửa hàng", en: "Store" });
      expect([...resolved.iosNonCommerceRouteIds].sort()).toEqual(["inbox", "shop-reader"]);
      expect(resolved.chipLabelsById?.get("route_ok")).toEqual({ vi: "Mở hộp thư hôm nay", en: "Open today's inbox" });
    });

    it("reads a scoped chip with its approved base label and original wire ids", async () => {
      process.env.BOT_API_CHIPS_EMIT = "true";
      const entry = reviewedRegistration();
      entry.surface.chip_label_instance_routes = { route_ok: "inbox" };
      process.env.ATUM_APP_REGISTRATIONS_JSON = JSON.stringify([entry]);
      const surface = await resolveApprovedChatChipsSurface(APP_ID, approvedDb(appRegistrationDigest(entry)) as any, process.env);
      const scoped = { ...storedChips[1]!, id: "route_ok_0123456789abcdef", lang: "vi" };
      const body = JSON.parse(await readChips(surface, "ios", "en", [scoped]));
      expect(body.chips[0]).toMatchObject({ id: scoped.id, instance_id: scoped.instance_id, label: "Mở hộp thư hôm nay" });
    });

    it("labels iOS route chips by chip id, then by reviewed route, with today's keys; desktop bytes unchanged", async () => {
      process.env.BOT_API_CHIPS_EMIT = "true";
      process.env.ATUM_APP_REGISTRATIONS_JSON = JSON.stringify([reviewedRegistration()]);
      const surface = await resolveApprovedChatChipsSurface(APP_ID, approvedDb(appRegistrationDigest(reviewedRegistration())) as any, process.env);
      const { chipLabelsById: _labels, ...withoutChipLabels } = surface as Extract<ApprovedChatChipsSurface, { status: "approved" }>;

      // Desktop: exactly the stored chips, with or without reviewed labels/variants.
      const desktop = await readChips(surface, "desktop");
      expect(desktop).toBe(await readChips(withoutChipLabels, "desktop"));
      expect(desktop).toBe(await readChips(makeApprovedSurface(), "desktop"));
      expect(JSON.parse(desktop).chips).toEqual(storedChips);

      const ios = JSON.parse(await readChips(surface, "ios", "en-US")).chips;
      expect(ios.map((chip: { id: string }) => chip.id)).toEqual(["reply_1", "route_ok", "route_reader"]);
      expect(ios[0]).toEqual(storedChips[0]);
      const { url: _okUrl, ...routeOk } = storedChips[1]!;
      expect(ios[1]).toEqual({ ...routeOk, label: "Open today's inbox" });
      expect(Object.keys(ios[1]).sort()).toEqual(Object.keys(routeOk).sort());
      const { url: _readerUrl, ...routeReader } = storedChips[2]!;
      expect(ios[2]).toEqual({ ...routeReader, label: "Store" });
      expect(JSON.parse(await readChips(surface, "ios", "vi")).chips[1].label).toBe("Mở hộp thư hôm nay");

      // Without a chip label the reviewed route label applies exactly as before.
      const before = JSON.parse(await readChips(withoutChipLabels, "ios", "en-US")).chips;
      expect(before[1]).toEqual({ ...routeOk, label: "Inbox" });
    });
  });
});

describe("Bot API 1.6 opt-in", () => {
  afterEach(() => vi.unstubAllEnvs());
  function invoke(method: string, body: unknown, rpc: BotApiRpcAdapter, approved = true) {
    return handleBotMethod(new Request("https://api.example/bot", {
      method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(body),
    }), TOKEN, method, createBotApiService(rpc), undefined, async () => {}, surfaceResolver,
    async () => approved ? makeApprovedSurface() : { status: "forbidden" });
  }
  const subscribed = { config_epoch: 1, info: { url: "", has_custom_certificate: false,
    pending_update_count: 0, allowed_updates: ["message", "chip_refresh"] } };

  it.each([[false,false], [false,true], [true,false], [true,true]])("gates subscription and discovery chips=%s refresh=%s", async (chips, refresh) => {
    vi.stubEnv("BOT_API_CHIPS_EMIT", String(chips));
    vi.stubEnv("BOT_API_CHIP_REFRESH_EMIT", String(refresh));
    const rpc = makeMockRpc({ webhookInfo: vi.fn().mockResolvedValue(subscribed) });
    const enabled = chips && refresh;
    const capabilities = await (await invoke("getCapabilities", {}, rpc)).json();
    expect(capabilities.result.features.includes("chip_refresh")).toBe(enabled);
    expect(rpc.webhookInfo).toHaveBeenCalledTimes(enabled ? 1 : 0);
    const denied = await (await invoke("getCapabilities", {}, rpc, false)).json();
    expect(denied.result.features).not.toContain("chip_refresh");
    expect(rpc.webhookInfo).toHaveBeenCalledTimes(enabled ? 1 : 0);
    const res = await invoke("setWebhook", { url: "https://neutral.example/hook", secret_token: "test",
      allowed_updates: ["chip_refresh", "message"] }, rpc);
    expect(res.status).toBe(enabled ? 200 : 400);
    if (enabled) {
      expect(capabilities.result.spec_level).toBe("atum.bot-api/1.3");
      expect(rpc.webhookSet).toHaveBeenCalledWith(expect.objectContaining({ allowedUpdates: ["message", "chip_refresh"] }));
    } else {
      expect((await res.json()).description).toBe("Bad Request: invalid parameters");
      expect(rpc.webhookSet).not.toHaveBeenCalled();
    }
  });

  it("lists panel_context only for an app the operator granted, without a new spec level", async () => {
    const features = async () => (await (await invoke("getCapabilities", {}, makeMockRpc())).json()).result;
    vi.stubEnv("BOT_API_PANEL_CONTEXT_APP_IDS", "");
    const before = await features();
    expect(before.features).not.toContain("panel_context");
    vi.stubEnv("BOT_API_PANEL_CONTEXT_APP_IDS", APP_ID);
    expect(await features()).toEqual({ ...before, features: [...before.features, "panel_context"] });
    vi.stubEnv("BOT_API_PANEL_CONTEXT_APP_IDS", "00000000-0000-4000-8000-0000000000ff");
    expect(await features()).toEqual(before);
  });

  it.each(["set","dismiss","zero","changed","rebound","unavailable","legacy","rollback","binding"])(
    "serializes only positive current conflicts with matching attribution (%s)", async scenario => {
      vi.stubEnv("BOT_API_CHIPS_EMIT", "true");
      vi.stubEnv("BOT_API_CHIP_REFRESH_EMIT", scenario === "rollback" ? "false" : "true");
      const revision = scenario === "zero" ? 0 : 7;
      const conflict = scenario === "binding" ? "binding_revision_mismatch" : "revision_mismatch";
      const source = vi.fn().mockResolvedValue({ source: scenario === "dismiss" ? "dismiss" : "set",
        revision: scenario === "changed" ? 8 : revision, binding_revision: scenario === "rebound" ? 4 : 3 });
      if (scenario === "unavailable") source.mockRejectedValue(new Error("offline"));
      const rpc = makeMockRpc({
        ...(scenario === "legacy" ? {} : { webhookInfo: vi.fn().mockResolvedValue(subscribed) }),
        chatChipsSet: vi.fn().mockResolvedValue({ conflict: true, conflict_reason: conflict,
          revision, binding_revision: 3, unchanged: false }),
        chatChipsRevisionSource: source,
      });
      const res = await invoke("setChatChips", { chat_id: 42, expected_revision: 6, expected_binding_revision: 3, chips: [] }, rpc);
      expect(res.status).toBe(409);
      const expected = JSON.stringify({ ok: false, error_code: 409, description: "Conflict: " + conflict,
        parameters: { current_revision: revision, current_binding_revision: 3,
          ...(["set","dismiss"].includes(scenario) ? { current_revision_source: scenario } : {}) } });
      expect(await res.text()).toBe(expected);
      if (["legacy","rollback","zero","binding"].includes(scenario)) expect(source).not.toHaveBeenCalled();
    });
});
