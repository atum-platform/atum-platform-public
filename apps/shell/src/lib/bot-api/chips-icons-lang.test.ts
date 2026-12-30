import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
vi.mock("server-only", () => ({}));
import {
  APP_BOT_CHAT_CHIPS_PROFILE,
  AppBotChatChipsResponseSchema,
  filterEffectiveChatChips,
  type BotApiSetChatChipInput,
} from "@atum/protocol/bot-api";
import {
  appRegistrationGlyphIssues,
  appRegistrations,
  stagedAppRegistrations,
  type AppRegistration,
} from "@/lib/app-registration";
import { appBotsUser } from "@/lib/app-bots/user";
import { composeStoredChatChips, declaredRouteIcons, type ApprovedChatChipsSurface } from "./chips";
import { handleBotMethod } from "./handlers";
import type { BotApiRpcAdapter } from "./rpc";
import { createBotApiService } from "./service";

/**
 * `atum.bot-api/1.5` (spec/bot-api/v1.5): server-filled chip icons from the
 * approved registration, and the input-only chip `lang`. App-agnostic fixtures.
 */
const TOKEN = "atum_ABCDEFGHIJKL_xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx";
const APP_ID = "11111111-1111-4111-8111-111111111111";
const APP_VERSION_ID = "33333333-3333-4333-8333-333333333333";
const ORIGIN = "https://neutral.example";

/** The closed key sets iOS 1.0.12-1.0.16 decode (`AppBotChatChips.swift` `baseFields` + per kind). */
const BASE_KEYS = ["instance_id", "id", "kind", "label", "tone", "icon", "expires_at", "dismissible"];
const KIND_KEYS: Record<string, string[]> = {
  reply: [...BASE_KEYS, "text"],
  route: [...BASE_KEYS, "route_id", "start_param", "url"],
  url: [...BASE_KEYS, "url"],
};
const ENVELOPE_KEYS = ["chips", "cleared", "profile", "revision"];

const surfaceItems: Parameters<typeof declaredRouteIcons>[0] = {
  panel_menu: [
    { id: "inbox", label_vi: "Hộp thư", label_en: "Inbox", icon: "hearts", path: "/inbox",
      ios_route: { id: "inbox-ios", path: "/inbox-ios" } },
    { id: "notes", label_vi: "Ghi chú", label_en: "Notes", icon: "book-2", path: "/notes" },
    { id: "gifts", label_vi: "Quà", label_en: "Gifts", icon: "gift", path: "/gifts" },
    { id: "odd", label_vi: "Lạ", label_en: "Odd", icon: "not-a-glyph", path: "/odd" },
  ],
  composer_actions: [
    { id: "notes", label_vi: "Ghi chú", label_en: "Notes", icon: "tray", path: "/notes" },
    { id: "search", label_vi: "Tìm", label_en: "Search", icon: "clock-search", path: "/search" },
  ],
  starter_chips: [
    { id: "starter_route", label: { vi: "Đi", en: "Go" }, icon: "star",
      action: { kind: "route", route_id: "later" } },
    { id: "starter_today", label: { vi: "Hôm nay", en: "Today" }, icon: "sparkle",
      action: { kind: "reply", text: { vi: "Hôm nay", en: "Today" } } },
  ],
};

function approvedSurface(): Extract<ApprovedChatChipsSurface, { status: "approved" }> {
  return {
    status: "approved",
    appVersionId: APP_VERSION_ID,
    slug: "neutral_app",
    iosNonCommerceRouteIds: new Set(["inbox"]),
    routeLabelsById: new Map([
      ["inbox", { vi: "Hộp thư", en: "Inbox" }],
      ["notes", { vi: "Ghi chú", en: "Notes" }],
    ]),
    chipLabelsById: new Map(),
    routeIconsById: declaredRouteIcons(surfaceItems),
  };
}

describe("declared route icons project into the shared glyph vocabulary", () => {
  it("aliases legacy names, inherits ios_route icons, keeps the first declaration, and skips unknown or excluded glyphs", () => {
    const icons = declaredRouteIcons(surfaceItems);
    expect(Object.fromEntries(icons)).toEqual({
      inbox: "heart",
      "inbox-ios": "heart",
      notes: "book-open-text",
      search: "clock",
      later: "star",
      starter_route: "star",
      starter_today: "sparkle",
    });
    expect(icons.has("gifts")).toBe(false);
    expect(icons.has("odd")).toBe(false);
  });
});

describe("composeStoredChatChips fills icons and stores lang", () => {
  const icons = declaredRouteIcons(surfaceItems);
  const now = 1_800_000_000_000;

  it("fills a route chip from its route and a reply chip from its icon-only route_id; an explicit icon wins", () => {
    const { chips } = composeStoredChatChips([
      { id: "r1", text: "Open", url: `${ORIGIN}/inbox`, atum_route: { route_id: "inbox" } },
      { id: "r2", text: "Open", url: `${ORIGIN}/inbox`, atum_route: { route_id: "inbox" }, icon: "bell" },
      { id: "p1", text: "Today?", atum_reply: {}, route_id: "starter_today" },
      { id: "p2", text: "Unknown", atum_reply: {}, route_id: "missing" },
      { id: "p3", text: "Plain", atum_reply: {} },
      { id: "u1", text: "Docs", url: `${ORIGIN}/docs` },
      { id: "r3", text: "Gift", url: `${ORIGIN}/gifts`, atum_route: { route_id: "gifts" }, lang: "en" },
    ], now, icons);
    expect(chips.map(chip => [chip.id, chip.icon ?? null])).toEqual([
      ["r1", "heart"], ["r2", "bell"], ["p1", "sparkle"], ["p2", null], ["p3", null], ["u1", null], ["r3", null],
    ]);
    // The icon-only route_id is never stored; lang is stored only when sent.
    expect(chips.find(chip => chip.id === "p1")).not.toHaveProperty("route_id");
    expect(chips.find(chip => chip.id === "r3")).toMatchObject({ lang: "en" });
    expect(chips.find(chip => chip.id === "r1")).not.toHaveProperty("lang");
  });

  it("keeps every pre-1.5 payload digest and separates payloads that differ only in 1.5 keys", () => {
    const legacy = [{ id: "r1", text: "Open", url: `${ORIGIN}/inbox`, atum_route: { route_id: "inbox" } }];
    expect(composeStoredChatChips(legacy, now, icons).contentSha256)
      .toBe(composeStoredChatChips(legacy, now).contentSha256);
    const withLang = composeStoredChatChips([{ ...legacy[0]!, lang: "vi" }], now, icons).contentSha256;
    expect(withLang).not.toBe(composeStoredChatChips(legacy, now, icons).contentSha256);
    const reply = composeStoredChatChips([{ id: "p1", text: "Hi", atum_reply: {} }], now, icons).contentSha256;
    const replyIcon = composeStoredChatChips([{ id: "p1", text: "Hi", atum_reply: {}, route_id: "inbox" }], now, icons).contentSha256;
    expect(replyIcon).not.toBe(reply);
  });

  it("omits an inherited icon that would push a budget-sized legacy draft over its 3,840 byte budget", () => {
    const bytes = (value: unknown) => Buffer.byteLength(JSON.stringify(value), "utf8");
    const make = (pad: number): BotApiSetChatChipInput[] => [
      { id: "r1", text: "Open", url: `${ORIGIN}/inbox?q=${"a".repeat(pad)}`, atum_route: { route_id: "inbox" } },
      { id: "p1", text: "Ask", atum_reply: { text: "b".repeat(256) } },
    ];
    const probe = bytes(composeStoredChatChips(make(0), now).chips);
    const exact = make(3_840 - probe);
    const legacy = composeStoredChatChips(exact, now);
    expect(bytes(legacy.chips)).toBe(3_840);
    // 1.5 with an inheritable icon: still 200-shaped, the icon is left out, the digest is unchanged.
    const filled = composeStoredChatChips(exact, now, icons);
    expect(filled.chips[0]).not.toHaveProperty("icon");
    expect(bytes(filled.chips)).toBe(3_840);
    expect(filled.contentSha256).toBe(legacy.contentSha256);
    // With room the icon is filled, and a draft over the budget is still refused.
    expect(composeStoredChatChips(make(10), now, icons).chips[0]).toMatchObject({ icon: "heart" });
    expect(() => composeStoredChatChips(make(3_841 - probe), now, icons)).toThrow(/too large/);
  });
});

function mockRpc(overrides: Partial<BotApiRpcAdapter> = {}): BotApiRpcAdapter {
  return {
    appRegister: vi.fn(), tokenPut: vi.fn(),
    tokenAuthenticate: vi.fn().mockResolvedValue({ app_id: APP_ID, bot_id: APP_ID, key_id: "ABCDEFGHIJKL", access_epoch: 1 }),
    tokenRevoke: vi.fn(), pairwiseId: vi.fn().mockResolvedValue(42), ingressAdmit: vi.fn(),
    webhookSet: vi.fn(), webhookInfo: vi.fn(), webhookClaim: vi.fn(), webhookComplete: vi.fn(), chatResolve: vi.fn(),
    outboundReserve: vi.fn(), outboundIdempotencyLookup: vi.fn(), outboundLease: vi.fn(), outboundClaim: vi.fn(),
    outboundPublish: vi.fn(), mediaFetch: vi.fn(), mediaResolvePath: vi.fn(),
    rateLimitCheck: vi.fn().mockResolvedValue({ allowed: true, retry_after: 0, remaining: 5 }),
    failedTokenRateLimitCheck: vi.fn().mockResolvedValue({ allowed: true, retry_after: 0, remaining: 5 }),
    chatChipsSet: vi.fn().mockResolvedValue({ conflict: false, revision: 1, unchanged: false }),
    operatorPause: vi.fn(), operatorResume: vi.fn(), operatorDrop: vi.fn(), operatorReplay: vi.fn(),
    operatorSetMode: vi.fn(), health: vi.fn(), accessRevoke: vi.fn(), prune: vi.fn(),
    ...overrides,
  };
}

describe("Bot API 1.5 chips over the wire", () => {
  const previous = process.env.BOT_API_CHIPS_EMIT;
  beforeEach(() => { process.env.BOT_API_CHIPS_EMIT = "true"; });
  afterEach(() => {
    if (previous === undefined) delete process.env.BOT_API_CHIPS_EMIT;
    else process.env.BOT_API_CHIPS_EMIT = previous;
  });

  it("setChatChips accepts icon-less chips, lang and a reply icon route_id, and stores the filled icon", async () => {
    const rpc = mockRpc();
    const response = await handleBotMethod(
      new Request(`https://api.atumplatform.com/api/bot-api/${TOKEN}/setChatChips`, {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({
          chat_id: 4821,
          chips: [
            { id: "r1", text: "Open inbox", url: `${ORIGIN}/inbox`, atum_route: { route_id: "inbox" }, lang: "en" },
            { id: "p1", text: "How is today?", atum_reply: {}, route_id: "starter_today", lang: "en" },
          ],
        }),
      }),
      TOKEN,
      "setChatChips",
      createBotApiService(rpc),
      undefined,
      undefined,
      vi.fn().mockResolvedValue({ allowedWebOrigins: new Set([ORIGIN]), sessionRouteIds: new Set(["inbox"]) }),
      vi.fn().mockResolvedValue(approvedSurface()),
    );
    expect(response.status).toBe(200);
    const stored = (rpc.chatChipsSet as ReturnType<typeof vi.fn>).mock.calls[0]![0].chips;
    expect(stored).toEqual([
      expect.objectContaining({ id: "r1", kind: "route", route_id: "inbox", icon: "heart", lang: "en" }),
      expect.objectContaining({ id: "p1", kind: "reply", icon: "sparkle", lang: "en" }),
    ]);
    expect(stored[1]).not.toHaveProperty("route_id");
  });

  it("rejects a malformed lang or a route_id on a route chip with 400", async () => {
    for (const chip of [
      { id: "r1", text: "Open", url: `${ORIGIN}/inbox`, atum_route: { route_id: "inbox" }, lang: "en-US" },
      { id: "r1", text: "Open", url: `${ORIGIN}/inbox`, atum_route: { route_id: "inbox" }, route_id: "inbox" },
    ]) {
      const response = await handleBotMethod(
        new Request(`https://api.atumplatform.com/api/bot-api/${TOKEN}/setChatChips`, {
          method: "POST", headers: { "content-type": "application/json" },
          body: JSON.stringify({ chat_id: 4821, chips: [chip] }),
        }),
        TOKEN, "setChatChips", createBotApiService(mockRpc()), undefined, undefined,
        vi.fn().mockResolvedValue({ allowedWebOrigins: new Set([ORIGIN]), sessionRouteIds: new Set(["inbox"]) }),
        vi.fn().mockResolvedValue(approvedSurface()),
      );
      expect(response.status).toBe(400);
    }
  });

  let lastReadArgs: Record<string, unknown> | undefined;
  async function read(
    stored: unknown[],
    transport: "desktop" | "ios",
    acceptLanguage: string,
    surface: ApprovedChatChipsSurface = approvedSurface(),
  ) {
    const rpc = vi.fn(async (name: string, args?: Record<string, unknown>) => {
      if (name === "app_bot_status") {
        return { profile: "atum.app-bot-status/1", room_id: "!dm1:chat.example", bot: { user_id: "@app:chat.example" } };
      }
      if (name === "matrix_app_bot_chat_chips_read") {
        lastReadArgs = args;
        return { profile: APP_BOT_CHAT_CHIPS_PROFILE, revision: 3, cleared: false, chips: stored };
      }
      throw new Error(`unexpected rpc ${name}`);
    });
    const domain = appBotsUser(rpc, {
      enabled: () => true, appId: () => APP_ID, publicOrigin: () => "https://api.atumplatform.com",
      verifyStartRoom: vi.fn().mockResolvedValue(true),
      resolveChatChipsSurface: vi.fn().mockResolvedValue(surface),
      budget: async () => undefined,
    });
    const response = await domain(
      { principal: "22222222-2222-4222-8222-222222222222", issuer: "https://auth.example", subject: "s" } as never,
      new Request("https://api.atumplatform.com/api/matrix/v1/apps/neutral_app/bot/chips?room_id=!dm1:chat.example", {
        headers: { "accept-language": acceptLanguage },
      }),
      { kind: "app-bot", slug: "neutral_app", action: "chips" },
      transport,
    );
    expect(response.status).toBe(200);
    return response.json() as Promise<{ chips: Array<Record<string, unknown>> } & Record<string, unknown>>;
  }

  const future = Date.now() + 3_600_000;
  const chip = (id: string, extra: Record<string, unknown>) => ({
    instance_id: `chip_${id.padEnd(18, "x")}`, id, tone: "neutral", expires_at: future, dismissible: true, ...extra,
  });
  const stored = [
    chip("route_en", { kind: "route", label: "App text", route_id: "inbox", url: `${ORIGIN}/inbox`, icon: "heart", lang: "en" }),
    chip("route_fr", { kind: "route", label: "Texte", route_id: "notes", url: `${ORIGIN}/notes`, lang: "fr" }),
    chip("route_plain", { kind: "route", label: "App text", route_id: "notes", url: `${ORIGIN}/notes` }),
    chip("reply_en", { kind: "reply", label: "Ask", text: "Ask now", icon: "sparkle", lang: "en" }),
  ];

  it("requests the six-argument read only when enabled and preserves exact client bytes", async () => {
    try {
      vi.stubEnv("BOT_API_CHIP_REFRESH_EMIT", "false");
      const legacy = await read(stored, "desktop", "en");
      expect(lastReadArgs).not.toHaveProperty("p_request_refresh");
      vi.stubEnv("BOT_API_CHIP_REFRESH_EMIT", "true");
      expect(JSON.stringify(await read(stored, "desktop", "en"))).toBe(JSON.stringify(legacy));
      expect(lastReadArgs).toMatchObject({ p_include_langs: true, p_request_refresh: true });
    } finally { vi.unstubAllEnvs(); }
  });

  it("picks the reviewed label in lang, else the request locale, keeps app text without lang and on replies", async () => {
    const desktop = await read(stored, "desktop", "vi-VN");
    expect(desktop.chips.map(c => [c.id, c.label])).toEqual([
      ["route_en", "Inbox"], ["route_fr", "Ghi chú"], ["route_plain", "App text"], ["reply_en", "Ask"],
    ]);
    const ios = await read(stored, "ios", "vi-VN");
    // iOS keeps its authorization: only the reviewed non-commerce `inbox` route survives.
    expect(ios.chips.map(c => [c.id, c.label])).toEqual([["route_en", "Inbox"], ["reply_en", "Ask"]]);
    expect(ios.chips[0]).not.toHaveProperty("url");
  });

  it("keeps the atum.chat-chips/1 response key sets exactly: lang and icon route_id are never echoed", async () => {
    for (const transport of ["desktop", "ios"] as const) {
      const body = await read(stored, transport, "en");
      expect(Object.keys(body).sort()).toEqual(ENVELOPE_KEYS);
      expect(body.chips.length).toBeGreaterThan(0);
      for (const item of body.chips) {
        const allowed = KIND_KEYS[item.kind as string];
        expect(allowed, `kind ${String(item.kind)}`).toBeDefined();
        for (const key of Object.keys(item)) expect(allowed, `${transport} ${String(item.id)} key ${key}`).toContain(key);
        expect(item).not.toHaveProperty("lang");
        if (item.kind !== "route") expect(item).not.toHaveProperty("route_id");
      }
    }
    // The 1.5 Shell asks for the stored lang explicitly (0627 opt-in read).
    expect(lastReadArgs).toMatchObject({ p_include_langs: true });
  });

  it("a reviewed label over the chip limit drops only its chip: 200 with the reply chip retained (Sol R1 repro)", async () => {
    const long = "L".repeat(41);
    const strip = [
      chip("route_long", { kind: "route", label: "Open", route_id: "inbox", url: `${ORIGIN}/inbox` }),
      chip("reply_ok", { kind: "reply", label: "Ask", text: "Ask now" }),
    ];
    const withLang = [{ ...strip[0]!, lang: "en" }, strip[1]!];
    const surface = { ...approvedSurface(), routeLabelsById: new Map([["inbox", { vi: long, en: long }]]) };
    const ids = (body: { chips: Array<Record<string, unknown>> }) => body.chips.map(item => item.id);
    expect(ids(await read(strip, "ios", "en", surface))).toEqual(["reply_ok"]);
    expect(ids(await read(withLang, "ios", "en", surface))).toEqual(["reply_ok"]);
    expect(ids(await read(strip, "desktop", "en", surface))).toEqual(["route_long", "reply_ok"]);
    expect(ids(await read(withLang, "desktop", "en", surface))).toEqual(["reply_ok"]);
    // The next valid reviewed label is used: an overlong chip label falls back to the route label.
    const nextValid = {
      ...approvedSurface(),
      chipLabelsById: new Map([["route_long", { vi: long, en: long }]]),
    };
    const ios = await read(strip, "ios", "en", nextValid);
    expect(ios.chips.map(item => [item.id, item.label])).toEqual([["route_long", "Inbox"], ["reply_ok", "Ask"]]);
  });

  it("rollback: rows the 1.5 Shell writes read 200 with chips intact through the pre-1.5 read path", async () => {
    // 1. Write with the 1.5 code: lang is stored inside each chip.
    const rpc = mockRpc();
    const written = await handleBotMethod(
      new Request(`https://api.atumplatform.com/api/bot-api/${TOKEN}/setChatChips`, {
        method: "POST", headers: { "content-type": "application/json" },
        body: JSON.stringify({ chat_id: 4821, chips: [
          { id: "r1", text: "Open inbox", url: `${ORIGIN}/inbox`, atum_route: { route_id: "inbox" }, lang: "en" },
          { id: "p1", text: "How is today?", atum_reply: {}, route_id: "starter_today", lang: "vi" },
        ] }),
      }),
      TOKEN, "setChatChips", createBotApiService(rpc), undefined, undefined,
      vi.fn().mockResolvedValue({ allowedWebOrigins: new Set([ORIGIN]), sessionRouteIds: new Set(["inbox"]) }),
      vi.fn().mockResolvedValue(approvedSurface()),
    );
    expect(written.status).toBe(200);
    const drafts = (rpc.chatChipsSet as ReturnType<typeof vi.fn>).mock.calls[0]![0].chips as Array<Record<string, unknown>>;
    expect(drafts.map(draft => draft.lang)).toEqual(["en", "vi"]);
    // 2. SQL stamps instance_id (bot_api_chat_chips_set); the legacy 4-argument read
    //    strips lang (`c.val - 'lang'`, 0627, proven in supabase/tests/0627_*.test.sql).
    const stamped: Array<Record<string, unknown>> = drafts.map((draft, index) => ({ ...draft, instance_id: `chip_${String(index).padStart(18, "0")}` }));
    const legacyRead = {
      profile: APP_BOT_CHAT_CHIPS_PROFILE, revision: 1, cleared: false,
      chips: stamped.map(({ lang: _lang, ...rest }) => rest),
    };
    // Without 0627 the pre-1.5 strict read refuses the row (the 503 Sol reproduced).
    expect(AppBotChatChipsResponseSchema.safeParse({ ...legacyRead, chips: stamped }).success).toBe(false);
    // 3. The pre-1.5 read path (7bac626e2 `user.ts`): the closed schema, then the base filter options.
    const parsed = AppBotChatChipsResponseSchema.safeParse(legacyRead);
    expect(parsed.success).toBe(true);
    const chips = filterEffectiveChatChips(parsed.data!.chips, { nowMs: Date.now(), platform: "desktop" });
    expect(chips.map(item => [item.id, item.kind, item.label, item.icon])).toEqual([
      ["r1", "route", "Open inbox", "heart"], ["p1", "reply", "How is today?", "sparkle"],
    ]);
  });
});

describe("registration glyph declarations", () => {
  it("every bundled active and staged registration declares glyphs in the shared vocabulary", async () => {
    const active = appRegistrations({});
    const staged = await stagedAppRegistrations({});
    expect(active.flatMap(entry => appRegistrationGlyphIssues(entry))).toEqual([]);
    expect(staged.flatMap(entry => appRegistrationGlyphIssues(entry))).toEqual([]);
  });

  it("flags an unknown or App-Review-excluded glyph in a new active or staged declaration", () => {
    const base = appRegistrations({}).find(entry => entry.surface?.chat_chips === true)!;
    const surface = base.surface!;
    const entry: AppRegistration = {
      ...base,
      surface: {
        ...surface,
        panel_menu: [{ ...surface.panel_menu[0]!, icon: "gift" }, ...surface.panel_menu.slice(1)],
        composer_actions: [{ ...surface.composer_actions[0]!, icon: "not-a-glyph" }, ...surface.composer_actions.slice(1)],
      },
    };
    const issues = appRegistrationGlyphIssues(entry);
    expect(issues).toHaveLength(2);
    expect(issues[0]).toContain("excluded from the iOS binary");
    expect(issues[1]).toContain("not in the shared glyph vocabulary");
  });
});
