import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";
import {
  APP_BOT_CHAT_CHIPS_PROFILE,
  APP_CHIPS_NEGOTIATION_HEADER,
  APP_CHIPS_NEGOTIATION_VALUE,
  AppBotChatChipsDismissRequestSchema,
  AppBotChatChipsDismissResponseSchema,
  AppBotChatChipsResponseSchema,
  AppStarterChipsSchema,
  BOT_API_CHIPS_MAX_BYTES,
  BOT_API_CHIPS_MAX_COUNT,
  BOT_API_CHIPS_SPEC_LEVEL,
  BotApiAllowedUpdatesSchema,
  BotApiCapabilitiesResultSchema,
  BotApiChipDismissUpdateSchema,
  BotApiErrorSchema,
  BotApiMethodRequestSchemas,
  BotApiMethodResponseSchemas,
  BotApiSetChatChipsRequestSchema,
  BotApiSetWebhookRequestSchema,
  BotApiUpdateSchema,
  BotApiWebhookInfoSchema,
  filterEffectiveChatChips,
  findForbiddenBotApiPublicKeys,
  findForbiddenBotApiPublicValues,
  supportsAppChatChips,
} from "../src/bot-api-index.js";
import {
  APP_ROUTE_REVIEW_NEGOTIATION_HEADER,
  APP_ROUTE_REVIEW_NEGOTIATION_VALUE,
  supportsAppRouteReview,
} from "../src/app-manifest.js";

const vectors = JSON.parse(readFileSync(new URL("../conformance/bot-api-chips-v1.json", import.meta.url), "utf8"));

describe("Atum Bot API v1.3 composer nudge chips", () => {
  it("freezes 1.3 constants and header negotiation", () => {
    expect(BOT_API_CHIPS_SPEC_LEVEL).toBe("atum.bot-api/1.3");
    expect(APP_BOT_CHAT_CHIPS_PROFILE).toBe("atum.chat-chips/1");
    expect(APP_CHIPS_NEGOTIATION_HEADER).toBe("Atum-App-Chips-Profile");
    expect(supportsAppChatChips(APP_CHIPS_NEGOTIATION_VALUE)).toBe(true);
    expect(supportsAppChatChips(null)).toBe(false);
    expect(supportsAppChatChips("atum.chat-chips/2")).toBe(false);
    expect(BOT_API_CHIPS_MAX_COUNT).toBe(4);
    expect(BOT_API_CHIPS_MAX_BYTES).toBe(4096);
  });

  it("accepts valid setChatChips requests and explicit clears", () => {
    const parsed = BotApiMethodRequestSchemas.setChatChips.parse(vectors.set_chat_chips_valid);
    expect(parsed.chat_id).toBe(4821);
    expect(parsed.chips).toHaveLength(3);

    const cleared = BotApiSetChatChipsRequestSchema.parse(vectors.set_chat_chips_clear);
    expect(cleared.chips).toEqual([]);
    expect(cleared.expected_revision).toBe(1);

    const res = BotApiMethodResponseSchemas.setChatChips.parse({ ok: true, result: { revision: 2, unchanged: false } });
    expect(res.result.revision).toBe(2);
  });

  it("rejects group chat_ids, >4 chips, duplicate ids, control chars, and invalid urls", () => {
    expect(() => BotApiSetChatChipsRequestSchema.parse({ chat_id: -42, chips: [] })).toThrow();
    expect(() => BotApiSetChatChipsRequestSchema.parse({ chat_id: 0, chips: [] })).toThrow();
    expect(() => BotApiSetChatChipsRequestSchema.parse({
      chat_id: 4821,
      chips: [
        { id: "dup", text: "One", atum_reply: {} },
        { id: "dup", text: "Two", atum_reply: {} },
      ],
    })).toThrow();
    expect(() => BotApiSetChatChipsRequestSchema.parse({
      chat_id: 4821,
      chips: Array.from({ length: 5 }, (_, i) => ({ id: `c${i}`, text: `Chip ${i}`, atum_reply: {} })),
    })).toThrow();
    expect(() => BotApiSetChatChipsRequestSchema.parse({
      chat_id: 4821,
      chips: [{ id: "bad_line", text: "Line1\nLine2", atum_reply: {} }],
    })).toThrow();
    expect(() => BotApiSetChatChipsRequestSchema.parse({
      chat_id: 4821,
      chips: [{ id: "http_url", text: "Unsafe", url: "http://app.example/x" }],
    })).toThrow();
    expect(() => BotApiSetChatChipsRequestSchema.parse({
      chat_id: 4821,
      chips: [{ id: "bad icon", text: "Bad id", atum_reply: {} }],
    })).toThrow();
  });

  it("supports explicit chip_dismiss webhook opt-in while keeping message default", () => {
    expect(BotApiAllowedUpdatesSchema.parse(["message"])).toEqual(["message"]);
    expect(BotApiAllowedUpdatesSchema.parse(["message", "chip_dismiss"])).toEqual(["message", "chip_dismiss"]);
    expect(BotApiAllowedUpdatesSchema.parse(["chip_dismiss", "message"])).toEqual(["message", "chip_dismiss"]);
    expect(() => BotApiAllowedUpdatesSchema.parse(["chip_dismiss"])).toThrow();
    expect(() => BotApiAllowedUpdatesSchema.parse(["callback_query"])).toThrow();
    expect(() => BotApiAllowedUpdatesSchema.parse(["message", "message"])).toThrow();

    const defaultWebhook = BotApiSetWebhookRequestSchema.parse({ url: "" });
    expect(defaultWebhook.allowed_updates).toEqual(["message"]);

    const optedIn = BotApiSetWebhookRequestSchema.parse({
      url: "https://app.example/hook",
      secret_token: "sec_123",
      allowed_updates: ["message", "chip_dismiss"],
    });
    expect(optedIn.allowed_updates).toEqual(["message", "chip_dismiss"]);

    const info = BotApiWebhookInfoSchema.parse({
      url: "https://app.example/hook",
      has_custom_certificate: false,
      pending_update_count: 0,
      allowed_updates: ["message", "chip_dismiss"],
    });
    expect(info.allowed_updates).toEqual(["message", "chip_dismiss"]);
  });

  it("validates chip_dismiss updates, getCapabilities, and native read/dismiss payloads", () => {
    const update = BotApiUpdateSchema.parse(vectors.chip_dismiss_update);
    expect("chip_dismiss" in update).toBe(true);
    expect(BotApiChipDismissUpdateSchema.parse(vectors.chip_dismiss_update)).toEqual(vectors.chip_dismiss_update);

    // Rejects mismatched chat.id / from.id or is_bot=true
    expect(() => BotApiChipDismissUpdateSchema.parse({
      ...vectors.chip_dismiss_update,
      chip_dismiss: {
        ...vectors.chip_dismiss_update.chip_dismiss,
        from: { id: 9999, is_bot: false, first_name: "Other" },
      },
    })).toThrow();

    const caps = BotApiCapabilitiesResultSchema.parse({ spec_level: "atum.bot-api/1.3", features: ["rich", "chat_chips"] });
    expect(caps.features).toEqual(["rich", "chat_chips"]);

    const nativeRead = AppBotChatChipsResponseSchema.parse(vectors.native_read_response);
    expect(nativeRead.chips).toHaveLength(3);

    const dismissReq = AppBotChatChipsDismissRequestSchema.parse({
      room_id: "!abc123:chat.atumplatform.com",
      instance_id: "chip_a1b2c3d4e5f6g7h8i9j0k1",
      expected_revision: 2,
    });
    expect(dismissReq.expected_revision).toBe(2);

    const dismissRes = AppBotChatChipsDismissResponseSchema.parse({
      profile: "atum.chat-chips/1",
      revision: 3,
      dismissed: true,
      duplicate: false,
    });
    expect(dismissRes.dismissed).toBe(true);

    const starters = AppStarterChipsSchema.parse(vectors.starter_chips);
    expect(starters).toHaveLength(2);
  });

  it("enforces expiry and strict iOS non-commerce / no-URL-only boundary in filterEffectiveChatChips", () => {
    const nativeRead = AppBotChatChipsResponseSchema.parse(vectors.native_read_response);

    // Desktop before expiry keeps all 3 (reply, route, url)
    const desktopBefore = filterEffectiveChatChips(nativeRead.chips, {
      nowMs: 1765200000000,
      platform: "desktop",
    });
    expect(desktopBefore.map((c) => c.id)).toEqual(["daily_prompt", "open_inbox", "help_guide"]);

    // iOS fails closed when allowedRouteIds or reviewedRouteLabels are absent
    const iosFailClosed = filterEffectiveChatChips(nativeRead.chips, {
      nowMs: 1765200000000,
      platform: "ios",
    });
    expect(iosFailClosed.map((c) => c.id)).toEqual(["daily_prompt"]);

    // iOS with approved non-commerce route + reviewed label omits raw fallback url and uses reviewed label
    const iosAllAllowed = filterEffectiveChatChips(nativeRead.chips, {
      nowMs: 1765200000000,
      platform: "ios",
      allowedRouteIds: new Set(["inbox"]),
      reviewedRouteLabels: new Map([["inbox", "Inbox"]]),
    });
    expect(iosAllAllowed.map((c) => c.id)).toEqual(["daily_prompt", "open_inbox"]);
    expect(iosAllAllowed[1]).toMatchObject({ kind: "route", route_id: "inbox", label: "Inbox" });
    expect("url" in iosAllAllowed[1]!).toBe(false);

    const iosRouteHeld = filterEffectiveChatChips(nativeRead.chips, {
      nowMs: 1765200000000,
      platform: "ios",
      allowedRouteIds: new Set(["other"]),
      reviewedRouteLabels: new Map([["inbox", "Inbox"]]),
    });
    expect(iosRouteHeld.map((c) => c.id)).toEqual(["daily_prompt"]);

    // At or after expiry hides all expired chips
    const afterExpiry = filterEffectiveChatChips(nativeRead.chips, {
      nowMs: 1765300000000,
      platform: "desktop",
    });
    expect(afterExpiry).toEqual([]);
  });

  it("uses a reviewed per-chip label on iOS route chips only, after the route checks, keeping today's keys", () => {
    const nativeRead = AppBotChatChipsResponseSchema.parse(vectors.native_read_response);
    const nowMs = 1765200000000;
    const routeOptions = {
      allowedRouteIds: new Set(["inbox"]),
      reviewedRouteLabels: new Map([["inbox", "Inbox"]]),
    };
    // Chip labels keyed by every chip id, including reply and url chips.
    const reviewedChipLabels = new Map([
      ["open_inbox", "Open today's inbox"],
      ["daily_prompt", "Never used"],
      ["help_guide", "Never used"],
    ]);

    const ios = filterEffectiveChatChips(nativeRead.chips, { nowMs, platform: "ios", ...routeOptions, reviewedChipLabels });
    expect(ios.map((c) => c.id)).toEqual(["daily_prompt", "open_inbox"]);
    expect(ios[0]).toEqual(nativeRead.chips[0]);
    const { url: _url, ...expectedRoute } = nativeRead.chips[1] as Extract<(typeof nativeRead.chips)[number], { kind: "route" }>;
    expect(ios[1]).toEqual({ ...expectedRoute, label: "Open today's inbox" });
    expect(Object.keys(ios[1]!).sort()).toEqual(Object.keys(expectedRoute).sort());

    // Fallback order: chip label, then reviewed route label.
    const fallback = filterEffectiveChatChips(nativeRead.chips, {
      nowMs, platform: "ios", ...routeOptions, reviewedChipLabels: new Map([["other_chip", "Other"]]),
    });
    expect(fallback[1]).toMatchObject({ id: "open_inbox", label: "Inbox" });

    // A chip label never authorizes: unreviewed route or missing route label still drops the chip.
    expect(filterEffectiveChatChips(nativeRead.chips, {
      nowMs, platform: "ios", allowedRouteIds: new Set(["other"]), reviewedRouteLabels: routeOptions.reviewedRouteLabels, reviewedChipLabels,
    }).map((c) => c.id)).toEqual(["daily_prompt"]);
    expect(filterEffectiveChatChips(nativeRead.chips, {
      nowMs, platform: "ios", allowedRouteIds: routeOptions.allowedRouteIds, reviewedChipLabels,
    }).map((c) => c.id)).toEqual(["daily_prompt"]);

    // Desktop output is unchanged by chip labels.
    expect(filterEffectiveChatChips(nativeRead.chips, { nowMs, platform: "desktop", ...routeOptions, reviewedChipLabels }))
      .toEqual(filterEffectiveChatChips(nativeRead.chips, { nowMs, platform: "desktop" }));
  });

  it("freezes the iOS reviewed-route negotiation as an exact-value opt-in", () => {
    expect(APP_ROUTE_REVIEW_NEGOTIATION_HEADER).toBe("Atum-App-Route-Review");
    expect(APP_ROUTE_REVIEW_NEGOTIATION_VALUE).toBe("ios-non-commerce/1");
    expect(supportsAppRouteReview("ios-non-commerce/1")).toBe(true);
    for (const value of [null, undefined, "", "ios-non-commerce/2", "ios-non-commerce/1, x", " ios-non-commerce/1"]) {
      expect(supportsAppRouteReview(value)).toBe(false);
    }
  });

  it("leaks zero forbidden Matrix or internal keys in public vectors", () => {
    expect(findForbiddenBotApiPublicKeys(vectors.chip_dismiss_update)).toEqual([]);
    expect(findForbiddenBotApiPublicValues(vectors.chip_dismiss_update)).toEqual([]);
    expect(findForbiddenBotApiPublicKeys(vectors.set_chat_chips_valid)).toEqual([]);
    expect(findForbiddenBotApiPublicValues(vectors.set_chat_chips_valid)).toEqual([]);
  });

  it("accepts optional expected_binding_revision on setChatChips and current_binding_revision on 409 error parameters", () => {
    expect(BotApiSetChatChipsRequestSchema.parse({
      chat_id: 4821,
      expected_revision: 0,
      expected_binding_revision: 3,
      chips: [],
    })).toEqual({
      chat_id: 4821,
      expected_revision: 0,
      expected_binding_revision: 3,
      chips: [],
    });
    expect(() => BotApiSetChatChipsRequestSchema.parse({
      chat_id: 4821,
      expected_binding_revision: -1,
      chips: [],
    })).toThrow();
    expect(BotApiErrorSchema.parse({
      ok: false,
      error_code: 409,
      description: "Conflict: binding_revision_mismatch",
      parameters: { current_revision: 0, current_binding_revision: 3 },
    })).toMatchObject({
      ok: false,
      error_code: 409,
      parameters: { current_revision: 0, current_binding_revision: 3 },
    });
  });
});
