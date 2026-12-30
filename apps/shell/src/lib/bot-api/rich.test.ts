import { readFileSync } from "node:fs";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import {
  BOT_API_MATRIX_RICH_KEY,
  BOT_API_RICH_MAX_CONTENT_BYTES,
  parseBotApiRichRenderModel,
} from "@atum/protocol/bot-api";

vi.mock("server-only", () => ({}));
vi.mock("@/lib/supabase/server", () => ({
  createClient: async () => ({ auth: { getUser: async () => ({ data: { user: null } }) } }),
}));
vi.mock("@/lib/admin", () => ({ isAdminUser: () => false }));

import { BotApiHttpError } from "./errors";
import { handleBotMethod } from "./handlers";
import {
  composeRichSendMessage,
  composeRichSendPhoto,
  decideBotLinkPreview,
  hydrateClaimedMatrixContent,
  type AppLaunchRouteSurface,
} from "./rich";
import type { BotApiService } from "./service";

const TOKEN = `atum_ABCDEFGHIJKL_${"x".repeat(43)}`;
const APP = "22222222-2222-4222-8222-222222222222";
const BOT = "33333333-3333-4333-8333-333333333333";
const auth = { app_id: APP, bot_id: BOT, key_id: "ABCDEFGHIJKL", access_epoch: 3 };
const message = {
  message_id: 88,
  date: 1792980003,
  chat: { id: 101, type: "private" as const, first_name: "Ada" },
  from: { id: 202, is_bot: true as const, first_name: "Zephyr" },
  text: "ok",
};

function mockService(): BotApiService {
  return {
    authenticate: vi.fn(async () => auth),
    botUser: vi.fn(async () => message.from),
    setWebhook: vi.fn(async () => true),
    getWebhookInfo: vi.fn(async () => ({
      url: "",
      has_custom_certificate: false as const,
      pending_update_count: 0,
      allowed_updates: ["message"] as ["message"],
    })),
    preflightSend: vi.fn(async (_auth, method, chatId, idempotencyKey, _fingerprint, beforeRateCharge) => {
      beforeRateCharge?.();
      return {
        method,
        chatId,
        idempotencyKey,
        requestSha256: "a".repeat(64),
        duplicate: null,
        roomRef: "!room:example.test",
        deviceGeneration: 4,
      };
    }),
    reserve: vi.fn(async (_auth, method) => ({
      result: method === "sendChatAction" ? (true as const) : message,
      duplicate: false,
    })),
    preparePhoto: vi.fn(async () => ({
      descriptor: {
        object_ref: "bot-api-objects/p.jpg",
        sha256: "a".repeat(64),
        mime: "image/jpeg" as const,
        size: 4,
        width: 1,
        height: 1,
      },
      storagePath: "bot-api-objects/p.jpg",
    })),
    discardPhoto: vi.fn(async () => undefined),
    getFile: vi.fn(async () => ({
      file_id: "file_0123456789abcdef",
      file_unique_id: "fu_0123456789abcdef",
      file_size: 3,
      file_path: "media/a.jpg",
    })),
    signedPhotoUrl: vi.fn(async () => "https://storage.example.test/a.jpg?token=signed"),
    issueToken: vi.fn(async () => ({})),
    rotateToken: vi.fn(async () => ({})),
    revokeToken: vi.fn(async () => true),
    pauseEndpoint: vi.fn(async () => ({})),
    resumeEndpoint: vi.fn(async () => ({})),
    dropDelivery: vi.fn(async () => ({})),
    replayDelivery: vi.fn(async () => ({})),
    healthSummary: vi.fn(async () => ({
      bot_id: BOT,
      pending_count: 0,
      oldest_pending_age_s: null,
      dead_letter_count: 0,
      last_2xx_at: null,
      endpoint_state: "active" as const,
    })),
  };
}

function post(method: string, body: unknown): Request {
  return new Request(`https://api.atumplatform.com/bot${TOKEN}/${method}`, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify(body),
  });
}

describe("Bot API v1.2 Shell rich presentation", () => {
  const prevEmit = process.env.BOT_API_RICH_EMIT;
  const randomAppSurface: AppLaunchRouteSurface = {
    sessionRouteIds: new Set(["reports", "workspace_home"]),
    allowedWebOrigins: new Set(["https://web.zephyr-99.example"]),
  };

  beforeEach(() => {
    delete process.env.BOT_API_RICH_EMIT;
  });

  afterEach(() => {
    if (prevEmit === undefined) delete process.env.BOT_API_RICH_EMIT;
    else process.env.BOT_API_RICH_EMIT = prevEmit;
  });

  it("rejects 1.2 rich fields loudly when BOT_API_RICH_EMIT is off", async () => {
    const service = mockService();
    const res1 = await handleBotMethod(
      post("sendMessage", { chat_id: 101, text: "Hi", atum: { cards: [{ title: "Card" }] } }),
      TOKEN,
      "sendMessage",
      service,
    );
    expect(res1.status).toBe(400);
    expect(await res1.json()).toMatchObject({ description: "Bad Request: unsupported_parameter: atum" });

    const res2 = await handleBotMethod(
      post("sendMessage", {
        chat_id: 101,
        text: "Hi",
        reply_markup: { inline_keyboard: [[{ text: "Yes", atum_reply: {} }]] },
      }),
      TOKEN,
      "sendMessage",
      service,
    );
    expect(res2.status).toBe(400);
    expect(await res2.json()).toMatchObject({ description: "Bad Request: unsupported_button_type: atum_reply" });
    expect(service.reserve).not.toHaveBeenCalled();
  });

  it("validates route IDs and registered web origins for an arbitrary unknown app", async () => {
    process.env.BOT_API_RICH_EMIT = "true";
    const service = mockService();

    const badRoute = await handleBotMethod(
      post("sendMessage", {
        chat_id: 101,
        text: "Open",
        reply_markup: {
          inline_keyboard: [[{
            text: "Open",
            url: "https://web.zephyr-99.example/secret",
            atum_route: { route_id: "undeclared_route" },
          }]],
        },
      }),
      TOKEN,
      "sendMessage",
      service,
      undefined,
      undefined,
      async () => randomAppSurface,
    );
    expect(badRoute.status).toBe(400);
    expect(await badRoute.json()).toMatchObject({ description: "Bad Request: BUTTON_ROUTE_INVALID" });
    expect(service.reserve).not.toHaveBeenCalled();

    const badOrigin = await handleBotMethod(
      post("sendMessage", {
        chat_id: 101,
        text: "Open",
        reply_markup: {
          inline_keyboard: [[{
            text: "Open",
            url: "https://evil.example/reports/1",
            atum_route: { route_id: "reports" },
          }]],
        },
      }),
      TOKEN,
      "sendMessage",
      service,
      undefined,
      undefined,
      async () => randomAppSurface,
    );
    expect(badOrigin.status).toBe(400);
    expect(await badOrigin.json()).toMatchObject({ description: "Bad Request: BUTTON_URL_INVALID" });
    expect(service.reserve).not.toHaveBeenCalled();

    const okRes = await handleBotMethod(
      post("sendMessage", {
        chat_id: 101,
        text: "<b>Summary ready</b>",
        parse_mode: "HTML",
        disable_notification: true,
        reply_markup: {
          inline_keyboard: [[
            {
              text: "Open report",
              url: "https://web.zephyr-99.example/reports/r1",
              atum_route: { route_id: "reports", start_param: "r1" },
            },
            {
              text: "Explain",
              atum_reply: { text: "Explain r1" },
            },
          ]],
        },
        atum: {
          push_preview: "Summary ready",
          cards: [{
            id: "r1",
            title: "Q4 Summary",
            fields: [{ label: "Status", value: "Complete" }],
          }],
        },
      }),
      TOKEN,
      "sendMessage",
      service,
      undefined,
      undefined,
      async () => randomAppSurface,
    );
    expect(okRes.status).toBe(200);
    const reservedInput = (service.reserve as ReturnType<typeof vi.fn>).mock.calls[0]?.[2] as Record<string, unknown>;
    // Old-host compatibility: stored reply_markup is URL-only (reply dropped, route projected to url).
    expect(reservedInput.reply_markup).toEqual({
      inline_keyboard: [[{ text: "Open report", url: "https://web.zephyr-99.example/reports/r1" }]],
    });
    expect(reservedInput.rich_template).toBeDefined();

    // Lease hydration binds Postgres-allocated public_message_id and parses identically via R1-R7.
    const matrix = hydrateClaimedMatrixContent({
      bot_id: BOT,
      method: "sendMessage",
      message: { message_id: 88 },
      request: {
        ...reservedInput,
        body: (reservedInput.rendered as { body: string }).body,
        formatted_body: (reservedInput.rendered as { formattedBody?: string }).formattedBody,
      },
    });
    expect(matrix).toBeDefined();
    expect((matrix as Record<string, unknown>)[BOT_API_MATRIX_RICH_KEY]).toMatchObject({
      bot_id: BOT,
      public_message_id: 88,
      notify: "silent",
      push_preview: "Summary ready",
      link_preview: { mode: "off" },
    });
    const renderModel = parseBotApiRichRenderModel(matrix!, { botId: BOT, publicMessageId: 88 });
    expect(renderModel).toMatchObject({
      text: { kind: "html", html: "<strong>Summary ready</strong>" },
      layout: "stack",
      notify: "silent",
      pushPreview: "Summary ready",
      linkPreview: { mode: "off" },
    });
    expect(renderModel?.cards).toHaveLength(1);
    expect(renderModel?.keyboard[0]).toHaveLength(2);
  });

  it("enforces link preview policy: off by default, blocks own-origin and credential-shaped URLs", () => {
    const own = new Set(["https://web.zephyr-99.example"]);
    expect(decideBotLinkPreview({ ownWebOrigins: own })).toEqual({ mode: "off" });
    expect(decideBotLinkPreview({
      linkPreviewOptions: { url: "https://web.zephyr-99.example/page" },
      ownWebOrigins: own,
    })).toEqual({ mode: "off" });
    expect(decideBotLinkPreview({
      linkPreviewOptions: { url: "https://docs.external.example/open?token=abc" },
      ownWebOrigins: own,
    })).toEqual({ mode: "off" });
    expect(decideBotLinkPreview({
      linkPreviewOptions: { url: "https://docs.external.example/open?id=ABCDEFGHIJKLMNOPQRSTUVWXYZ" },
      ownWebOrigins: own,
    })).toEqual({ mode: "off" });
    expect(decideBotLinkPreview({
      disableWebPagePreview: true,
      linkPreviewOptions: { url: "https://docs.external.example/guide" },
      ownWebOrigins: own,
    })).toEqual({ mode: "off" });
    expect(decideBotLinkPreview({
      linkPreviewOptions: { url: "https://docs.external.example/open?access_token=short-token" },
      ownWebOrigins: own,
    })).toEqual({ mode: "off" });
    expect(decideBotLinkPreview({
      linkPreviewOptions: { url: "https://docs.external.example/open?api_key=short" },
      ownWebOrigins: own,
    })).toEqual({ mode: "off" });
    expect(decideBotLinkPreview({
      linkPreviewOptions: { url: "https://docs.external.example/guide" },
      ownWebOrigins: own,
    })).toEqual({ mode: "url", url: "https://docs.external.example/guide" });
  });

  it("fails closed on explicit link preview when no verified app web origins are available", async () => {
    process.env.BOT_API_RICH_EMIT = "true";
    const service = mockService();
    const res = await handleBotMethod(
      post("sendMessage", {
        chat_id: 101,
        text: "Check docs",
        link_preview_options: { url: "https://docs.external.example/guide" },
      }),
      TOKEN,
      "sendMessage",
      service,
      undefined,
      undefined,
      async () => ({ sessionRouteIds: new Set(), allowedWebOrigins: new Set() }),
    );
    expect(res.status).toBe(200);
    const reservedInput = (service.reserve as ReturnType<typeof vi.fn>).mock.calls[0]?.[2] as Record<string, unknown>;
    expect((reservedInput.rich_template as { link_preview: unknown }).link_preview).toEqual({ mode: "off" });
  });

  it("avoids doubling URL links in formattedBody and enforces post-host 16384 UTF-16 & sendPhoto 48 KiB bounds", () => {
    const composed = composeRichSendMessage({
      rendered: { body: "Hi", formattedBody: "<strong>Hi</strong>" },
      replyMarkup: {
        inline_keyboard: [[
          { text: "Open", url: "https://web.zephyr-99.example/r/1" },
          { text: "Quick", atum_reply: {} },
        ]],
      },
    });
    // URL button is forwarded via legacyReplyMarkup (host appends it); Shell only adds reply hint.
    expect(composed.rendered.formattedBody).not.toContain("https://web.zephyr-99.example/r/1");
    expect(composed.rendered.formattedBody).toContain("› Quick");
    expect(composed.legacyReplyMarkup?.inline_keyboard[0]).toHaveLength(1);

    // Large URL keyboard that would exceed 16,384 UTF-16 once host appends links is rejected pre-reserve.
    const longUrl = `https://web.zephyr-99.example/${"p".repeat(600)}`;
    const hugeKeyboard = {
      inline_keyboard: Array.from({ length: 8 }, () =>
        Array.from({ length: 4 }, (_, i) => ({ text: `Btn ${i}`, url: longUrl })),
      ),
    };
    expect(() =>
      composeRichSendMessage({
        rendered: { body: "Hi", formattedBody: "<strong>Hi</strong>" },
        replyMarkup: hugeKeyboard,
      }),
    ).toThrow(/message is too long/u);
    expect(() =>
      composeRichSendPhoto({
        renderedCaption: { body: "Cap" },
        replyMarkup: hugeKeyboard,
      }),
    ).toThrow(/message is too long/u);

    // Hydration never puts an unbounded keyboard fallback summary into frozen fallback_text.
    const matrix = hydrateClaimedMatrixContent({
      bot_id: BOT,
      method: "sendMessage",
      message: { message_id: 88 },
      request: {
        body: "Short body",
        fallback_text: "x".repeat(6000),
        rich_template: composed.richTemplate,
      },
    });
    expect((matrix?.["io.atum.bot_api"] as { fallback_text: string }).fallback_text).toBe("Short body");
  });

  it("matches publisher URL normalization, HTML escaping, and photo metadata bounds (Sol R2 #2)", () => {
    // Unicode URL path expands 3x under new URL().toString() percent-encoding, crossing 16,384 UTF-16.
    const unicodePath = "ệ".repeat(120); // 120 chars raw -> 1,080 chars percent-encoded!
    const unicodeKeyboard = {
      inline_keyboard: Array.from({ length: 4 }, () =>
        Array.from({ length: 4 }, (_, i) => ({
          text: `Btn'${i}"`,
          url: `https://web.zephyr-99.example/${unicodePath}/${i}`,
        })),
      ),
    };
    expect(() =>
      composeRichSendMessage({
        rendered: { body: "Hi", formattedBody: "<strong>Hi</strong>" },
        replyMarkup: unicodeKeyboard,
      }),
    ).toThrow(/message is too long/u);

    // Photo whose raw content without publisher photo metadata is ~35 KiB (< 36 KiB)
    // but exceeds 36 KiB once publisher `io.atum.bot_api.photo` (file_ref + caption) is included.
    const multiByteCaption = "ệ".repeat(1024); // 3,072 UTF-8 bytes
    const heavyReplyKeyboard = {
      inline_keyboard: Array.from({ length: 8 }, () =>
        Array.from({ length: 4 }, (_, i) => ({
          text: "ệ".repeat(60) + String(i),
          atum_reply: { text: "ệ".repeat(250) + String(i) },
        })),
      ),
    };
    const heavyCaptionHtml = `<b>${"ệ".repeat(3800)}</b>`; // 11,407 UTF-8 bytes (< 16,384 UTF-16)
    expect(() =>
      composeRichSendPhoto({
        renderedCaption: { body: multiByteCaption, formattedBody: heavyCaptionHtml },
        replyMarkup: heavyReplyKeyboard,
      }),
    ).toThrow(/message is too long/u);
  });

  it("rejects rich messages whose Megolm-encrypted PDU would exceed Matrix's 65,536-byte limit (Sol R3 P1)", () => {
    // 36 KiB plaintext ceiling leaves > 11 KiB margin below Matrix's 65,536-byte
    // event cap even after Megolm inner wrapper, Base64 4/3 expansion, and outer PDU fields.
    expect(Math.ceil((BOT_API_RICH_MAX_CONTENT_BYTES + 512) / 3) * 4 + 4096).toBeLessThan(65_536);

    // Payload with ~44 KiB of Matrix content (under 48 KiB plaintext, but > 65,536 B after Megolm Base64):
    // MUST be rejected with 400 before reservation.
    const heavyReplyKeyboard = {
      inline_keyboard: Array.from({ length: 8 }, () =>
        Array.from({ length: 4 }, (_, i) => ({
          text: "ệ".repeat(55) + String(i),
          atum_reply: { text: "ệ".repeat(240) + String(i) },
        })),
      ),
    };
    const body = "ệ".repeat(3000); // 9,000 UTF-8 bytes (< 4,096 UTF-16)
    expect(() =>
      composeRichSendMessage({
        rendered: { body, formattedBody: `<b>${body}</b>` },
        replyMarkup: heavyReplyKeyboard,
      }),
    ).toThrow(/message is too long/u);
  });

  it("preserves legacy v1.1 URL button newlines when disable_notification enters rich composition (Sol R2 #3)", async () => {
    process.env.BOT_API_RICH_EMIT = "true";
    const service = mockService();
    const res = await handleBotMethod(
      post("sendMessage", {
        chat_id: 101,
        text: "Your report is ready.",
        disable_notification: true,
        reply_markup: {
          inline_keyboard: [[{ text: "Open\nreport", url: "https://web.zephyr-99.example/r/1" }]],
        },
      }),
      TOKEN,
      "sendMessage",
      service,
      undefined,
      undefined,
      async () => ({ sessionRouteIds: new Set(), allowedWebOrigins: new Set(["https://web.zephyr-99.example"]) }),
    );
    expect(res.status).toBe(200);
    const reservedInput = (service.reserve as ReturnType<typeof vi.fn>).mock.calls[0]?.[2] as Record<string, unknown>;
    const richTemplate = reservedInput.rich_template as {
      notify: string;
      keyboard: Array<Array<{ kind: string; label: string; url: string }>>;
    };
    expect(richTemplate.notify).toBe("silent");
    expect(richTemplate.keyboard[0]?.[0]).toEqual({
      kind: "url",
      label: "Open\nreport",
      url: "https://web.zephyr-99.example/r/1",
    });
  });

  it("rejects oversize composed formatted_body before reservation (fixes F4)", () => {
    const hugeCards = Array.from({ length: 6 }, (_, i) => ({
      title: `Card ${i} ${"x".repeat(100)}`,
      subtitle: "y".repeat(230),
      fields: Array.from({ length: 6 }, (_, j) => ({ label: `Field ${j}`, value: "z".repeat(115) })),
      footer: "f".repeat(115),
      buttons: Array.from({ length: 3 }, (_, k) => ({
        text: `Button ${k} ${"b".repeat(45)}`,
        url: `https://web.zephyr-99.example/${"p".repeat(1200)}/${i}/${k}`,
      })),
    }));
    expect(() =>
      composeRichSendMessage({
        rendered: { body: "Hi", formattedBody: "<strong>Hi</strong>" },
        atum: { cards: hugeCards },
      }),
    ).toThrow(/message is too long/u);
  });

  it("contains zero hardcoded app slugs in rich.ts", () => {
    const src = readFileSync("src/lib/bot-api/rich.ts", "utf8");
    expect(src).not.toMatch(/\b(?:moon|andy|skinexa)\b/iu);
  });
});

describe("Bot API html_full + link_preview_default (Telegram semantics, default off)", () => {
  const envKeys = ["BOT_API_RICH_EMIT", "BOT_API_HTML_FULL_EMIT", "BOT_API_LINK_PREVIEW_EMIT", "BOT_API_CHIPS_EMIT"] as const;
  const saved = Object.fromEntries(envKeys.map((key) => [key, process.env[key]]));
  const own = new Set(["https://web.zephyr-99.example"]);
  const surface = async (): Promise<AppLaunchRouteSurface> => ({ sessionRouteIds: new Set(), allowedWebOrigins: own });

  beforeEach(() => {
    for (const key of envKeys) delete process.env[key];
  });
  afterEach(() => {
    for (const key of envKeys) {
      if (saved[key] === undefined) delete process.env[key];
      else process.env[key] = saved[key];
    }
  });

  async function send(body: Record<string, unknown>, resolver: (appId: string) => Promise<AppLaunchRouteSurface | null> = surface, method = "sendMessage") {
    const service = mockService();
    const res = await handleBotMethod(post(method, { chat_id: 101, ...body }), TOKEN, method, service, async () => ({
      bytes: new Uint8Array([1]), mime: "image/jpeg" as const, width: 1, height: 1, sha256: "a".repeat(64),
    }) as never, undefined, resolver);
    const reserved = (service.reserve as ReturnType<typeof vi.fn>).mock.calls[0]?.[2] as Record<string, unknown> | undefined;
    return { res, reserved };
  }

  it("decides Telegram default previews only when messageLinks are supplied", () => {
    const links = ["https://a.example/1", "https://b.example/2"];
    expect(decideBotLinkPreview({ ownWebOrigins: own, messageLinks: [] })).toEqual({ mode: "off" });
    expect(decideBotLinkPreview({ ownWebOrigins: own, messageLinks: links.slice(0, 1) }))
      .toEqual({ mode: "url", url: "https://a.example/1" });
    expect(decideBotLinkPreview({ ownWebOrigins: own, messageLinks: links }))
      .toEqual({ mode: "url", url: "https://a.example/1" });
    // Flag off: no messageLinks means today's off-by-default policy.
    expect(decideBotLinkPreview({ ownWebOrigins: own })).toEqual({ mode: "off" });
    expect(decideBotLinkPreview({ ownWebOrigins: own, linkPreviewOptions: {} })).toEqual({ mode: "off" });
  });

  it("skips ineligible links to the first eligible one", () => {
    expect(decideBotLinkPreview({
      ownWebOrigins: own,
      messageLinks: [
        "http://plain.example/x",
        "https://web.zephyr-99.example/own",
        "https://c.example/open?token=abc",
        "https://user:pw@d.example/",
        "https://c.example/open?id=ABCDEFGHIJKLMNOPQRSTUVWXYZ",
        "mailto:a@b.example",
        "https://ok.example/page",
      ],
    })).toEqual({ mode: "url", url: "https://ok.example/page" });
    expect(decideBotLinkPreview({ ownWebOrigins: own, messageLinks: ["https://web.zephyr-99.example/own"] }))
      .toEqual({ mode: "off" });
  });

  it("honours is_disabled, disable_web_page_preview, explicit url and options without url", () => {
    const messageLinks = ["https://a.example/1"];
    expect(decideBotLinkPreview({ ownWebOrigins: own, messageLinks, linkPreviewOptions: { is_disabled: true } }))
      .toEqual({ mode: "off" });
    expect(decideBotLinkPreview({ ownWebOrigins: own, messageLinks, disableWebPagePreview: true }))
      .toEqual({ mode: "off" });
    expect(decideBotLinkPreview({ ownWebOrigins: own, messageLinks, linkPreviewOptions: { url: "https://x.example/y" } }))
      .toEqual({ mode: "url", url: "https://x.example/y" });
    expect(decideBotLinkPreview({ ownWebOrigins: own, messageLinks, linkPreviewOptions: { show_above_text: true } }))
      .toEqual({ mode: "url", url: "https://a.example/1" });
    // An explicit own-origin url is refused outright, never replaced by a text link.
    expect(decideBotLinkPreview({ ownWebOrigins: own, messageLinks, linkPreviewOptions: { url: "https://web.zephyr-99.example/" } }))
      .toEqual({ mode: "off" });
    // Malformed options stay off.
    expect(decideBotLinkPreview({ ownWebOrigins: own, messageLinks, linkPreviewOptions: { url: "http://x.example/" } }))
      .toEqual({ mode: "off" });
  });

  it("carries layout hints only with messageLinks, dropping media-size hints on default previews", () => {
    const rendered = { body: "see https://a.example/1" };
    const explicit = composeRichSendMessage({
      rendered,
      linkPreviewOptions: { url: "https://x.example/y", show_above_text: true, prefer_small_media: true },
      ownWebOrigins: own,
      messageLinks: ["https://a.example/1"],
    }).richTemplate;
    expect(explicit.link_preview).toEqual({ mode: "url", url: "https://x.example/y" });
    expect(explicit.link_preview_style).toEqual({ show_above_text: true, prefer_small_media: true });
    const defaulted = composeRichSendMessage({
      rendered,
      linkPreviewOptions: { show_above_text: true, prefer_large_media: true },
      ownWebOrigins: own,
      messageLinks: ["https://a.example/1"],
    }).richTemplate;
    expect(defaulted.link_preview_style).toEqual({ show_above_text: true });
    const flagOff = composeRichSendMessage({
      rendered,
      linkPreviewOptions: { url: "https://x.example/y", show_above_text: true },
      ownWebOrigins: own,
    }).richTemplate;
    expect(flagOff).not.toHaveProperty("link_preview_style");
    const conflicting = composeRichSendMessage({
      rendered,
      linkPreviewOptions: { url: "https://x.example/y", prefer_small_media: true, prefer_large_media: true },
      ownWebOrigins: own,
      messageLinks: [],
    }).richTemplate;
    expect(conflicting).not.toHaveProperty("link_preview_style");
  });

  it("marks html_full text with requires in message and photo rich templates", () => {
    expect(composeRichSendMessage({ rendered: { body: "x", formattedBody: "<p>x</p>" } }).richTemplate.requires)
      .toEqual(["html_full"]);
    expect(composeRichSendMessage({ rendered: { body: "x", formattedBody: "<strong>x</strong>" } }).richTemplate)
      .not.toHaveProperty("requires");
    expect(composeRichSendPhoto({ renderedCaption: { body: "x", formattedBody: "<h1>x</h1>" } }).richTemplate.requires)
      .toEqual(["html_full"]);
  });

  it("keeps a plain linked message byte-identical while link_preview_default is off", async () => {
    const body = { text: "Docs: https://docs.external.example/guide" };
    const baseline = await send(body);
    process.env.BOT_API_RICH_EMIT = "true";
    const richOnly = await send(body);
    delete process.env.BOT_API_RICH_EMIT;
    process.env.BOT_API_LINK_PREVIEW_EMIT = "true";
    const previewWithoutRich = await send(body);
    expect(baseline.reserved).not.toHaveProperty("rich_template");
    expect(richOnly.reserved).toEqual(baseline.reserved);
    expect(previewWithoutRich.reserved).toEqual(baseline.reserved);
  });

  it("previews the first eligible link by default when the flag is on", async () => {
    process.env.BOT_API_RICH_EMIT = "true";
    process.env.BOT_API_LINK_PREVIEW_EMIT = "true";
    const resolver = vi.fn(surface);
    const { res, reserved } = await send({
      text: "Own https://web.zephyr-99.example/r/1 then <a href=\"https://docs.external.example/guide\">guide</a>",
      parse_mode: "HTML",
    }, resolver);
    expect(res.status).toBe(200);
    expect(resolver).toHaveBeenCalledTimes(1);
    expect((reserved?.rich_template as { link_preview: unknown }).link_preview)
      .toEqual({ mode: "url", url: "https://docs.external.example/guide" });
    expect(reserved?.text).toBe("Own https://web.zephyr-99.example/r/1 then guide");
  });

  it.each([
    ["no link", { text: "hello" }],
    ["only an http link", { text: "see http://docs.external.example/guide" }],
    ["only a credential-shaped link", { text: "see https://docs.external.example/x?access_token=abc" }],
    ["only the app's own origin", { text: "see https://web.zephyr-99.example/r/1" }],
    ["a link only inside code", { text: "<code>https://docs.external.example/guide</code>", parse_mode: "HTML" }],
  ])("adds no rich block for %s with the flag on", async (_name, body) => {
    const baseline = await send(body);
    process.env.BOT_API_RICH_EMIT = "true";
    process.env.BOT_API_LINK_PREVIEW_EMIT = "true";
    const flagged = await send(body);
    expect(flagged.res.status).toBe(200);
    expect(flagged.reserved).toEqual(baseline.reserved);
  });

  it("keeps is_disabled, disable_web_page_preview and explicit url semantics with the flag on", async () => {
    process.env.BOT_API_RICH_EMIT = "true";
    process.env.BOT_API_LINK_PREVIEW_EMIT = "true";
    const text = "https://docs.external.example/guide";
    const disabled = await send({ text, link_preview_options: { is_disabled: true } });
    expect((disabled.reserved?.rich_template as { link_preview: unknown }).link_preview).toEqual({ mode: "off" });
    const legacyDisabled = await send({ text, disable_web_page_preview: true });
    expect((legacyDisabled.reserved?.rich_template as { link_preview: unknown }).link_preview).toEqual({ mode: "off" });
    const explicit = await send({ text, link_preview_options: { url: "https://other.example/page" } });
    expect((explicit.reserved?.rich_template as { link_preview: unknown }).link_preview)
      .toEqual({ mode: "url", url: "https://other.example/page" });
    const optionsWithoutUrl = await send({ text, link_preview_options: { show_above_text: true } });
    expect(optionsWithoutUrl.reserved?.rich_template).toMatchObject({
      link_preview: { mode: "url", url: "https://docs.external.example/guide" },
      link_preview_style: { show_above_text: true },
    });
  });

  it("fails closed without a 503 when the app's own origins cannot be resolved", async () => {
    process.env.BOT_API_RICH_EMIT = "true";
    process.env.BOT_API_LINK_PREVIEW_EMIT = "true";
    const body = { text: "https://docs.external.example/guide" };
    const failed = await send(body, async () => { throw new Error("db down"); });
    expect(failed.res.status).toBe(200);
    expect(failed.reserved).not.toHaveProperty("rich_template");
    const unverified = await send(body, async () => ({ sessionRouteIds: new Set(), allowedWebOrigins: new Set() }));
    expect(unverified.reserved).not.toHaveProperty("rich_template");
  });

  it("gates the wider HTML subset behind BOT_API_HTML_FULL_EMIT", async () => {
    const body = { text: "<h1>Plan</h1><ul><li>one</li></ul>", parse_mode: "HTML" };
    const off = await send(body);
    expect(off.res.status).toBe(400);
    expect(await off.res.json()).toMatchObject({ description: "Bad Request: can't parse entities" });
    // R2: html_full is effective only with rich emission, so wider HTML always
    // travels with requires ["html_full"].
    process.env.BOT_API_HTML_FULL_EMIT = "true";
    const withoutRich = await send(body);
    expect(withoutRich.res.status).toBe(400);
    expect(await withoutRich.res.json()).toMatchObject({ description: "Bad Request: can't parse entities" });
    const caption = await send({ photo: "https://img.example/a.jpg", caption: "<h1>Plan</h1>", parse_mode: "HTML" }, surface, "sendPhoto");
    expect(caption.res.status).toBe(400);
    process.env.BOT_API_RICH_EMIT = "true";
    const rich = await send(body);
    expect(rich.res.status).toBe(200);
    expect(rich.reserved?.text).toBe("Plan\n• one");
    expect(rich.reserved?.rendered).toEqual({ body: "Plan\n• one", formattedBody: "<h1>Plan</h1><ul><li>one</li></ul>" });
    expect(rich.reserved?.rich_template).toMatchObject({
      requires: ["html_full"],
      text_html: "<h1>Plan</h1><ul><li>one</li></ul>",
      link_preview: { mode: "off" },
    });
  });

  it("advertises html_full and link_preview_default only while their flags are on", async () => {
    const caps = async () => (await (await handleBotMethod(post("getCapabilities", {}), TOKEN, "getCapabilities", mockService())).json()).result;
    expect(await caps()).toEqual({ spec_level: "atum.bot-api/1.1", features: [] });
    process.env.BOT_API_LINK_PREVIEW_EMIT = "true";
    process.env.BOT_API_HTML_FULL_EMIT = "true";
    // Neither is effective, nor advertised, without BOT_API_RICH_EMIT.
    expect(await caps()).toEqual({ spec_level: "atum.bot-api/1.1", features: [] });
    process.env.BOT_API_HTML_FULL_EMIT = "true";
    process.env.BOT_API_RICH_EMIT = "true";
    expect(await caps()).toEqual({ spec_level: "atum.bot-api/1.2", features: ["rich", "html_full", "link_preview_default"] });
  });

  it("R2: refuses html_full output that grows past the final limits with typed 400s", async () => {
    process.env.BOT_API_RICH_EMIT = "true";
    process.env.BOT_API_HTML_FULL_EMIT = "true";
    const escaped = await send({ text: "&".repeat(4000), parse_mode: "HTML" });
    expect(escaped.res.status).toBe(400);
    expect(await escaped.res.json()).toMatchObject({ description: "Bad Request: message is too long" });
    const projected = await send({ text: "a<hr>".repeat(819), parse_mode: "HTML" });
    expect(projected.res.status).toBe(400);
    expect(await projected.res.json()).toMatchObject({ description: "Bad Request: message is too long" });
    const caption = await send({ photo: "https://img.example/a.jpg", caption: "a<hr>".repeat(204), parse_mode: "HTML" }, surface, "sendPhoto");
    expect(caption.res.status).toBe(400);
    expect(await caption.res.json()).toMatchObject({ description: "Bad Request: caption is too long" });
  });

  it("R2: drops a preview whose template cannot fit instead of failing the send", async () => {
    process.env.BOT_API_RICH_EMIT = "true";
    process.env.BOT_API_LINK_PREVIEW_EMIT = "true";
    const body = { text: `${"&".repeat(4000)} https://docs.external.example/guide`, parse_mode: "HTML" };
    const { res, reserved } = await send(body);
    expect(res.status).toBe(200);
    expect(reserved).not.toHaveProperty("rich_template");
  });

  it("R2: options without url are best-effort; an origin outage never fails the send", async () => {
    process.env.BOT_API_RICH_EMIT = "true";
    process.env.BOT_API_LINK_PREVIEW_EMIT = "true";
    const down = async (): Promise<AppLaunchRouteSurface | null> => {
      throw new BotApiHttpError(503, "Service Unavailable: bot API unavailable");
    };
    const text = "https://docs.external.example/guide";
    const bestEffort = await send({ text, link_preview_options: { show_above_text: true } }, down);
    expect(bestEffort.res.status).toBe(200);
    expect((bestEffort.reserved?.rich_template as { link_preview: unknown }).link_preview).toEqual({ mode: "off" });
    // An explicit url keeps the existing fail-loud origin lookup.
    const explicit = await send({ text, link_preview_options: { url: "https://other.example/page" } }, down);
    expect(explicit.res.status).toBe(503);
  });

  it("R2: judges preview eligibility on the decoded href", async () => {
    process.env.BOT_API_RICH_EMIT = "true";
    process.env.BOT_API_LINK_PREVIEW_EMIT = "true";
    const credential = { text: "<a href=\"https://docs.external.example/a?lang=en&amp;token=abc\">Docs</a>", parse_mode: "HTML" };
    expect((await send(credential)).reserved).not.toHaveProperty("rich_template");
    process.env.BOT_API_HTML_FULL_EMIT = "true";
    expect((await send(credential)).reserved).not.toHaveProperty("rich_template");
    const plainLink = await send({ text: "<a href=\"https://docs.external.example/a?lang=en&amp;view=full\">Docs</a>", parse_mode: "HTML" });
    expect((plainLink.reserved?.rich_template as { link_preview: unknown }).link_preview)
      .toEqual({ mode: "url", url: "https://docs.external.example/a?lang=en&view=full" });
    expect(plainLink.reserved?.text).toBe("Docs (https://docs.external.example/a?lang=en&view=full)");
  });

  it("R3: checks the post-keyboard formatted size before reserve for html_full messages and captions", async () => {
    process.env.BOT_API_RICH_EMIT = "true";
    process.env.BOT_API_HTML_FULL_EMIT = "true";
    // Normalizes to legacy tags, so no rich block is composed; 16,029 units before the keyboard.
    const text = `<span class="tg-spoiler">${"&".repeat(3200)}</span>`;
    const keyboard = { inline_keyboard: [[{ text: "Open", url: `https://web.zephyr-99.example/${"p".repeat(2000)}` }]] };
    const service = mockService();
    const message = await handleBotMethod(post("sendMessage", { chat_id: 101, text, parse_mode: "HTML", reply_markup: keyboard }),
      TOKEN, "sendMessage", service, undefined, undefined, surface);
    expect(message.status).toBe(400);
    expect(await message.json()).toMatchObject({ description: "Bad Request: message is too long" });
    expect(service.reserve).not.toHaveBeenCalled();
    const fits = await send({ text, parse_mode: "HTML" });
    expect(fits.res.status).toBe(200);
    const fetchPhoto = vi.fn();
    const captionService = mockService();
    const caption = await handleBotMethod(post("sendPhoto", {
      chat_id: 101,
      photo: "https://img.example/a.jpg",
      // 1012 raw characters (under the 1024 caption limit); fits until the keyboard is appended.
      caption: `<span class="tg-spoiler">${"&".repeat(980)}</span>`,
      parse_mode: "HTML",
      reply_markup: { inline_keyboard: [[{ text: "Open", url: `https://web.zephyr-99.example/${"p".repeat(12_000)}` }]] },
    }), TOKEN, "sendPhoto", captionService, fetchPhoto, undefined, surface);
    expect(caption.status).toBe(400);
    expect(await caption.json()).toMatchObject({ description: "Bad Request: caption is too long" });
    expect(fetchPhoto).not.toHaveBeenCalled();
    expect(captionService.reserve).not.toHaveBeenCalled();
  });

  it("R3: refuses unpublishable html_full output before charging, media or reserve", async () => {
    process.env.BOT_API_RICH_EMIT = "true";
    process.env.BOT_API_HTML_FULL_EMIT = "true";
    const surrogate = await send({ text: "x &#xD800; y", parse_mode: "HTML" });
    expect(surrogate.res.status).toBe(400);
    expect(await surrogate.res.json()).toMatchObject({ description: "Bad Request: can't parse entities" });
    expect(surrogate.reserved).toBeUndefined();
    const blank = await send({ text: "<br>", parse_mode: "HTML" });
    expect(blank.res.status).toBe(400);
    expect(await blank.res.json()).toMatchObject({ description: "Bad Request: message text is empty" });
    expect(blank.reserved).toBeUndefined();
    const fetchPhoto = vi.fn();
    const service = mockService();
    const blankCaption = await handleBotMethod(post("sendPhoto", {
      chat_id: 101, photo: "https://img.example/a.jpg", caption: "<br>", parse_mode: "HTML",
    }), TOKEN, "sendPhoto", service, fetchPhoto, undefined, surface);
    expect(blankCaption.status).toBe(400);
    expect(await blankCaption.json()).toMatchObject({ description: "Bad Request: caption is empty" });
    expect(fetchPhoto).not.toHaveBeenCalled();
    expect(service.preparePhoto).not.toHaveBeenCalled();
  });
});
