import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";
import {
  APP_GLYPH_ALIASES,
  APP_GLYPH_APP_REVIEW_EXCLUDED,
  APP_GLYPH_VOCABULARY_VERSION,
  APP_PANEL_GLYPHS,
  AppBotChatChipsResponseSchema,
  AppBotChatChipsStoredReadSchema,
  BotApiNativeReplyChipSchema,
  BotApiNativeRouteChipSchema,
  BotApiNativeUrlChipSchema,
  BotApiSetChatChipsRequestSchema,
  appGlyphIssue,
  chipFillGlyph,
  filterEffectiveChatChips,
  pickReviewedChipLabel,
  resolveAppGlyph,
} from "../src/index.js";

const pack = new URL("../../../spec/bot-api/v1.5/", import.meta.url);
const vocabulary = JSON.parse(readFileSync(new URL("glyph-vocabulary.json", pack), "utf8"));
const contract = JSON.parse(readFileSync(new URL("contract.json", pack), "utf8"));

describe("atum.app-glyphs/1: one glyph vocabulary for app-declared surfaces", () => {
  it("is exactly the spec/bot-api/v1.5 vocabulary, and the pack pins its v1.4 base", () => {
    expect(vocabulary.version).toBe(APP_GLYPH_VOCABULARY_VERSION);
    expect(vocabulary.aliases).toEqual({ ...APP_GLYPH_ALIASES });
    expect(vocabulary.app_review_excluded).toEqual([...APP_GLYPH_APP_REVIEW_EXCLUDED]);
    expect(contract.base.sha256)
      .toBe(readFileSync(new URL("../v1.4/PINNED-SHA256", pack), "utf8").trim());
  });

  it("aliases only to curated glyphs, and a curated name always wins over its alias (client order)", () => {
    const curated = new Set<string>(APP_PANEL_GLYPHS);
    for (const [alias, target] of Object.entries(APP_GLYPH_ALIASES)) {
      expect(curated.has(target), `${alias} -> ${target}`).toBe(true);
      // e.g. `camera` is curated, so its inherited Desktop/iOS alias to `image` is inert.
      expect(resolveAppGlyph(alias)).toBe(curated.has(alias) ? alias : target);
    }
    for (const glyph of APP_GLYPH_APP_REVIEW_EXCLUDED) expect(curated.has(glyph)).toBe(true);
  });

  it("resolves like the clients and judges declarations", () => {
    expect(resolveAppGlyph("heart")).toBe("heart");
    expect(resolveAppGlyph(" Hearts ")).toBe("heart");
    expect(resolveAppGlyph("book-2")).toBe("book-open-text");
    expect(resolveAppGlyph("clock-search")).toBe("clock");
    expect(resolveAppGlyph("constructor")).toBeNull();
    expect(resolveAppGlyph("nope")).toBeNull();
    expect(appGlyphIssue("hearts")).toBeNull();
    expect(appGlyphIssue("gift")).toBe("app_review_excluded");
    expect(appGlyphIssue("nope")).toBe("unknown_glyph");
    expect(chipFillGlyph("coin")).toBe("coins");
    expect(chipFillGlyph("gift")).toBeNull();
  });
});

describe("atum.bot-api/1.5 chip inputs", () => {
  const route = { id: "r1", text: "Open", url: "https://app.example/inbox", atum_route: { route_id: "inbox" } };
  it("accepts an icon-less chip, lang on every kind, and an icon-only route_id on reply chips", () => {
    expect(BotApiSetChatChipsRequestSchema.safeParse({ chat_id: 1, chips: [
      { ...route, lang: "en" },
      { id: "p1", text: "Hi", atum_reply: {}, route_id: "starter_today", lang: "vi" },
      { id: "u1", text: "Docs", url: "https://app.example/docs", lang: "fil" },
    ] }).success).toBe(true);
  });
  it("rejects a non-primary or uppercase lang and a route_id outside reply chips", () => {
    for (const chip of [
      { ...route, lang: "en-US" },
      { ...route, lang: "EN" },
      { ...route, route_id: "inbox" },
      { id: "u1", text: "Docs", url: "https://app.example/docs", route_id: "inbox" },
    ]) expect(BotApiSetChatChipsRequestSchema.safeParse({ chat_id: 1, chips: [chip] }).success).toBe(false);
  });
});

describe("atum.chat-chips/1 response stays closed (iOS 1.0.12-1.0.16 strict decode)", () => {
  const base = ["dismissible", "expires_at", "icon", "id", "instance_id", "kind", "label", "tone"];
  it("keeps exactly the current per-kind key sets", () => {
    expect(Object.keys(BotApiNativeReplyChipSchema.shape).sort()).toEqual([...base, "text"].sort());
    expect(Object.keys(BotApiNativeRouteChipSchema.shape).sort()).toEqual([...base, "route_id", "start_param", "url"].sort());
    expect(Object.keys(BotApiNativeUrlChipSchema.shape).sort()).toEqual([...base, "url"].sort());
  });

  const future = Date.now() + 60_000;
  const stored = {
    profile: "atum.chat-chips/1", revision: 2, cleared: false,
    chips: [
      { instance_id: "chip_aaaaaaaaaaaaaaaaaa", id: "r1", kind: "route", label: "App", tone: "neutral", icon: "heart",
        expires_at: future, dismissible: false, route_id: "inbox", url: "https://app.example/inbox", lang: "fr" },
      { instance_id: "chip_bbbbbbbbbbbbbbbbbb", id: "p1", kind: "reply", label: "Ask", tone: "neutral",
        expires_at: future, dismissible: true, text: "Ask now", lang: "en" },
    ],
  };
  it("refuses lang on the client shape, and the filter strips it", () => {
    expect(AppBotChatChipsResponseSchema.safeParse(stored).success).toBe(false);
    const read = AppBotChatChipsStoredReadSchema.parse(stored);
    const chips = filterEffectiveChatChips(read.chips, {
      nowMs: Date.now(), platform: "desktop", locale: "en",
      reviewedRouteLabelSets: new Map([["inbox", { vi: "Hộp thư", en: "Inbox" }]]),
    });
    expect(chips.map(chip => [chip.id, chip.label])).toEqual([["r1", "Inbox"], ["p1", "Ask"]]);
    expect(AppBotChatChipsResponseSchema.safeParse({ ...read, chips }).success).toBe(true);
  });

  it("is unchanged without lang", () => {
    const { lang: _a, ...route } = stored.chips[0]!;
    const chips = filterEffectiveChatChips([route as never], {
      nowMs: Date.now(), platform: "desktop", locale: "en",
      reviewedRouteLabelSets: new Map([["inbox", { vi: "Hộp thư", en: "Inbox" }]]),
    });
    expect(chips[0]).toEqual(route);
  });
});

describe("pickReviewedChipLabel", () => {
  const labels = { vi: "Hộp thư", en: "Inbox" };
  it("prefers lang, then the request locale", () => {
    expect(pickReviewedChipLabel(labels, "en", "vi")).toBe("Inbox");
    expect(pickReviewedChipLabel(labels, "vi", "en")).toBe("Hộp thư");
    expect(pickReviewedChipLabel(labels, "fr", "en")).toBe("Inbox");
    expect(pickReviewedChipLabel(labels, "fr", "vi")).toBe("Hộp thư");
  });
});

describe("Sol R1 fixes: per-chip reviewed labels and chip-id icon references", () => {
  const future = Date.now() + 60_000;
  const longLabel = "x".repeat(41);
  const route = (id: string, routeId: string, extra: Record<string, unknown> = {}) => ({
    instance_id: `chip_${id.padEnd(18, "x")}`, id, kind: "route" as const, label: "App", tone: "neutral" as const,
    expires_at: future, dismissible: false, route_id: routeId, url: `https://app.example/${routeId}`, ...extra,
  });
  const reply = {
    instance_id: "chip_replyxxxxxxxxxxxxx", id: "p1", kind: "reply" as const, label: "Ask", tone: "neutral" as const,
    expires_at: future, dismissible: true, text: "Ask now",
  };

  it("skips a reviewed label over the chip label limit for the next valid one, and drops only a chip with none", () => {
    const options = {
      nowMs: Date.now(), platform: "ios" as const, locale: "en" as const,
      allowedRouteIds: new Set(["long", "mixed"]),
      reviewedRouteLabels: new Map([["long", longLabel], ["mixed", "Mixed"]]),
      reviewedChipLabels: new Map([["r_mixed", longLabel]]),
      reviewedRouteLabelSets: new Map([["long", { vi: longLabel, en: longLabel }], ["mixed", { vi: "Trộn", en: longLabel }]]),
    };
    const chips = filterEffectiveChatChips(
      [route("r_long", "long"), route("r_mixed", "mixed"), route("r_lang", "mixed", { lang: "en" }), reply],
      options,
    );
    expect(chips.map(chip => [chip.id, chip.label])).toEqual([["r_mixed", "Mixed"], ["r_lang", "Trộn"], ["p1", "Ask"]]);
    expect(AppBotChatChipsResponseSchema.safeParse({ profile: "atum.chat-chips/1", revision: 1, cleared: false, chips }).success)
      .toBe(true);
    // Desktop: a lang chip whose every reviewed label is invalid is dropped, never shown with app text.
    expect(filterEffectiveChatChips([route("r_lang", "long", { lang: "en" }), reply], { ...options, platform: "desktop" })
      .map(chip => chip.id)).toEqual(["p1"]);
  });

  it("uses declared scoped labels only for the bound route and preserves dismissal identity", () => {
    const id = "daily_box_0123456789abcdef";
    const item = route(id, "match", { lang: "vi" });
    const opts = {
      nowMs: Date.now(), platform: "ios" as const, allowedRouteIds: new Set(["match", "other"]),
      reviewedRouteLabels: new Map([["match", "Matchmaker"], ["other", "Other"]]),
      reviewedChipLabelSets: new Map([["daily_box", { vi: "Hộp", en: "Box" }]]),
      chipLabelInstanceRoutes: new Map([["daily_box", "match"]]),
    };
    const filter = (input: typeof item) => filterEffectiveChatChips([input], opts)[0];
    expect(filter(item)).toMatchObject({ label: "Hộp", id, instance_id: item.instance_id });
    expect(filter({ ...item, route_id: "other" })?.label).toBe("Other");
    expect(filter({ ...item, id: id + "0" })?.label).toBe("Matchmaker");
    expect(filter({ ...item, route_id: "unapproved" })).toBeUndefined();
    opts.reviewedChipLabelSets.set(id, { vi: "Exact", en: "Exact" });
    expect(filter(item)?.label).toBe("Exact");
  });

  it("accepts a starter chip id such as daily.box as the reply icon reference", () => {
    expect(BotApiSetChatChipsRequestSchema.safeParse({ chat_id: 1, chips: [
      { id: "p1", text: "Hi", atum_reply: {}, route_id: "daily.box" },
    ] }).success).toBe(true);
    expect(BotApiSetChatChipsRequestSchema.safeParse({ chat_id: 1, chips: [
      { id: "p1", text: "Hi", atum_reply: {}, route_id: "bad id" },
    ] }).success).toBe(false);
  });
});
