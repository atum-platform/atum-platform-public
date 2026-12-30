import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";
import {
  BOT_API_MATRIX_RICH_KEY,
  BOT_API_MATRIX_RICH_VERSION,
  BOT_API_RICH_FEATURE_HTML_FULL,
  BOT_API_SPEC_LEVEL,
  BOT_API_VERSION,
  BotApiLinkPreviewOptionsSchema,
  BotApiMatrixEventContentSchema,
  BotApiMatrixMetadataSchema,
  BotApiMatrixRichEventContentSchema,
  BotApiMethodRequestSchemas,
  BotApiCapabilitiesResultSchema,
  BotApiRichLinkPreviewStyleSchema,
  BotApiRichTemplateSchema,
  findForbiddenBotApiPublicKeys,
  findForbiddenBotApiPublicValues,
  hydrateBotApiRichBlock,
  parseBotApiRichRenderModel,
} from "../src/bot-api-index.js";

interface InvalidRequestVector {
  name: string;
  method: "sendMessage" | "sendPhoto";
  payload: unknown;
}

interface ReaderVector {
  name: string;
  v1_auth: { botId: string; publicMessageId: number };
  event_content: Record<string, unknown>;
  expected: unknown;
}

const vectors = JSON.parse(
  readFileSync(new URL("../conformance/bot-api-rich-v1.json", import.meta.url), "utf8"),
) as {
  valid_requests: Record<string, unknown>;
  invalid_requests: InvalidRequestVector[];
  reader_vectors: ReaderVector[];
};

describe("Atum Bot API v1.2 rich presentation contract", () => {
  it("keeps wire protocol literal 1.1 and freezes io.atum.bot_api/1", () => {
    expect(BOT_API_VERSION).toBe("atum.bot-api/1.1");
    expect(BOT_API_SPEC_LEVEL).toBe("atum.bot-api/1.2");
    expect(BOT_API_MATRIX_RICH_KEY).toBe("io.atum.bot_api.rich");
    expect(BOT_API_MATRIX_RICH_VERSION).toBe("io.atum.bot_api.rich/1");
    expect(() =>
      BotApiMatrixMetadataSchema.parse({
        version: "io.atum.bot_api/1",
        bot_id: "33333333-3333-4333-8333-333333333333",
        public_message_id: 1,
        cards: [],
      }),
    ).toThrow();
  });

  it("accepts all valid 1.2 request vectors across arbitrary app slugs", () => {
    expect(
      BotApiMethodRequestSchemas.sendMessage.parse(vectors.valid_requests.sendMessage_single_card_with_route_and_reply)
        .chat_id,
    ).toBe(281474976710901);
    expect(
      BotApiMethodRequestSchemas.sendMessage.parse(vectors.valid_requests.sendMessage_carousel_unknown_app).atum?.cards,
    ).toHaveLength(2);
    expect(
      BotApiMethodRequestSchemas.sendPhoto.parse(vectors.valid_requests.sendPhoto_with_push_preview).atum?.push_preview,
    ).toBe("New snapshot ready");
  });

  it("keeps link_preview_options lenient on sendMessage while validating strict options separately", () => {
    expect(
      BotApiMethodRequestSchemas.sendMessage.parse({
        chat_id: 1001,
        text: "Hi",
        link_preview_options: { legacy_unknown_key: true },
      }).link_preview_options,
    ).toEqual({ legacy_unknown_key: true });
    expect(
      BotApiLinkPreviewOptionsSchema.parse({
        is_disabled: false,
        url: "https://docs.zephyr-99.example/article",
      }).url,
    ).toBe("https://docs.zephyr-99.example/article");
    expect(() => BotApiLinkPreviewOptionsSchema.parse({ url: "http://insecure.example" })).toThrow();
  });

  it.each(vectors.invalid_requests)(
    "rejects invalid request vector: $name",
    ({ method, payload }) => {
      expect(() => BotApiMethodRequestSchemas[method].parse(payload)).toThrow();
    },
  );

  it("hydrates reserve-time presentation templates with lease-allocated IDs", () => {
    const template = BotApiRichTemplateSchema.parse({
      version: BOT_API_MATRIX_RICH_VERSION,
      text_html: "<strong>Ready</strong>",
      notify: "silent",
      push_preview: "Ready",
      link_preview: { mode: "off" },
      cards: [{ kind: "card", title: "Receipt", fields: [{ label: "Status", value: "Paid" }] }],
    });
    const hydrated = hydrateBotApiRichBlock(template, {
      botId: "AAAAAAAA-BBBB-4CCC-8DDD-EEEEEEEEEEEE",
      publicMessageId: 77,
    });
    expect(hydrated.bot_id).toBe("aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee");
    expect(hydrated.public_message_id).toBe(77);

    const content = BotApiMatrixRichEventContentSchema.parse({
      msgtype: "m.text",
      body: "Ready",
      "io.atum.bot_api": {
        version: "io.atum.bot_api/1",
        bot_id: hydrated.bot_id,
        public_message_id: 77,
      },
      [BOT_API_MATRIX_RICH_KEY]: hydrated,
    });
    expect(content[BOT_API_MATRIX_RICH_KEY]?.public_message_id).toBe(77);

    // Frozen v1 event schema stays strict and rejects the sibling key if parsed alone.
    expect(() => BotApiMatrixEventContentSchema.parse(content)).toThrow();
  });

  it.each(vectors.reader_vectors)(
    "matches golden render model for reader vector: $name",
    ({ v1_auth, event_content, expected }) => {
      expect(parseBotApiRichRenderModel(event_content, v1_auth)).toEqual(expected);
    },
  );

  it("allows supported future features when declared in supportedFeatures", () => {
    const vector = vectors.reader_vectors.find(
      (v) => v.name === "r3_unsupported_requires_discards_rich",
    )!;
    expect(parseBotApiRichRenderModel(vector.event_content, vector.v1_auth)).toBeNull();
    expect(
      parseBotApiRichRenderModel(vector.event_content, vector.v1_auth, {
        supportedFeatures: new Set(["callback"]),
      }),
    ).toEqual({
      text: { kind: "plain", body: "Confirm action" },
      cards: [],
      layout: null,
      keyboard: [],
      notify: "default",
      pushPreview: null,
      linkPreview: { mode: "off" },
    });
  });

  it("carries zero forbidden Matrix/private keys or values in public requests", () => {
    expect(findForbiddenBotApiPublicKeys(vectors.valid_requests)).toEqual([]);
    expect(findForbiddenBotApiPublicValues(vectors.valid_requests)).toEqual([]);
  });

  it("preserves v1.1 URL button labels including newlines and rejects empty R6 containers", () => {
    expect(
      BotApiMethodRequestSchemas.sendMessage.parse({
        chat_id: 1001,
        text: "Hi",
        reply_markup: { inline_keyboard: [[{ text: "Open\nreport", url: "https://web.zephyr-99.example/r/1" }]] },
      }).reply_markup?.inline_keyboard[0]?.[0]?.text,
    ).toBe("Open\nreport");

    const v1 = { botId: "33333333-3333-4333-8333-333333333333", publicMessageId: 42 };
    expect(
      parseBotApiRichRenderModel(
        {
          msgtype: "m.text",
          body: "Hello",
          "io.atum.bot_api.rich": {
            version: "io.atum.bot_api.rich/1",
            bot_id: v1.botId,
            public_message_id: v1.publicMessageId,
            cards: [],
            layout: "invalid_layout",
          },
        },
        v1,
      ),
    ).toBeNull();
    expect(
      parseBotApiRichRenderModel(
        {
          msgtype: "m.text",
          body: "Hello",
          "io.atum.bot_api.rich": {
            version: "io.atum.bot_api.rich/1",
            bot_id: v1.botId,
            public_message_id: v1.publicMessageId,
            keyboard: [[]],
          },
        },
        v1,
      ),
    ).toBeNull();
  });

  it("contains zero hardcoded app names or slugs in source files", () => {
    const src = readFileSync(new URL("../src/bot-api-rich.ts", import.meta.url), "utf8");
    expect(src).not.toMatch(/\b(?:moon|andy|skinexa)\b/iu);
  });
});

describe("Bot API html_full + link_preview_default protocol additions", () => {
  const v1 = { botId: "33333333-3333-4333-8333-333333333333", publicMessageId: 42 };
  const rich = (extra: Record<string, unknown>) => ({
    msgtype: "m.text",
    body: "Hello",
    [BOT_API_MATRIX_RICH_KEY]: {
      version: BOT_API_MATRIX_RICH_VERSION,
      bot_id: v1.botId,
      public_message_id: v1.publicMessageId,
      ...extra,
    },
  });

  it("names the html_full feature and admits both new capability features", () => {
    expect(BOT_API_RICH_FEATURE_HTML_FULL).toBe("html_full");
    expect(BotApiCapabilitiesResultSchema.parse({
      spec_level: "atum.bot-api/1.2",
      features: ["rich", "html_full", "link_preview_default"],
    }).features).toEqual(["rich", "html_full", "link_preview_default"]);
    expect(() => BotApiCapabilitiesResultSchema.parse({ spec_level: "atum.bot-api/1.2", features: ["html"] })).toThrow();
  });

  it("validates link_preview_style and requires a url preview in the template", () => {
    expect(BotApiRichLinkPreviewStyleSchema.safeParse({ show_above_text: true }).success).toBe(true);
    expect(BotApiRichLinkPreviewStyleSchema.safeParse({}).success).toBe(false);
    expect(BotApiRichLinkPreviewStyleSchema.safeParse({ show_above_text: false }).success).toBe(false);
    expect(BotApiRichLinkPreviewStyleSchema.safeParse({ prefer_small_media: true, prefer_large_media: true }).success).toBe(false);
    const base = { version: BOT_API_MATRIX_RICH_VERSION };
    expect(BotApiRichTemplateSchema.safeParse({
      ...base, link_preview: { mode: "url", url: "https://a.example/" }, link_preview_style: { show_above_text: true },
    }).success).toBe(true);
    expect(BotApiRichTemplateSchema.safeParse({
      ...base, link_preview: { mode: "off" }, link_preview_style: { show_above_text: true },
    }).success).toBe(false);
  });

  it("exposes a valid style and drops an invalid one without discarding the block", () => {
    const preview = { mode: "url", url: "https://a.example/" };
    expect(parseBotApiRichRenderModel(rich({ link_preview: preview, link_preview_style: { show_above_text: true } }), v1))
      .toMatchObject({ linkPreview: preview, linkPreviewStyle: { show_above_text: true } });
    const dropped = parseBotApiRichRenderModel(rich({ link_preview: preview, link_preview_style: { bogus: 1 } }), v1);
    expect(dropped).toMatchObject({ linkPreview: preview });
    expect(dropped).not.toHaveProperty("linkPreviewStyle");
    const offStyle = parseBotApiRichRenderModel(rich({ link_preview: { mode: "off" }, link_preview_style: { show_above_text: true } }), v1);
    expect(offStyle).not.toBeNull();
    expect(offStyle).not.toHaveProperty("linkPreviewStyle");
  });

  it("discards the rich block for a reader without html_full (R3) and keeps it with it", () => {
    const content = rich({ requires: ["html_full"], text_html: "<h1>Plan</h1>" });
    expect(parseBotApiRichRenderModel(content, v1)).toBeNull();
    expect(parseBotApiRichRenderModel(content, v1, { supportedFeatures: new Set(["html_full"]) }))
      .toMatchObject({ text: { kind: "html", html: "<h1>Plan</h1>" } });
  });
});
