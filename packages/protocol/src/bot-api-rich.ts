import { z } from "zod";
import { AppRouteIdSchema } from "./app-launch.js";
import { utf16Max } from "./utf16-string-bounds.ts";
import {
  BOT_API_SPEC_LEVEL,
  BOT_API_RICH_MAX_CARDS,
  BOT_API_RICH_MAX_CARD_FIELDS,
  BOT_API_RICH_MAX_CARD_BUTTONS,
  BOT_API_RICH_FEATURE_HTML_FULL,
  singleLine,
  isSafeButtonUrl,
  richButtonUrlSchema,
  BotApiStartParamSchema,
  BotApiRichCardIdSchema,
  BotApiRichBadgeToneSchema,
  BotApiRichLayoutSchema,
  BotApiRouteTargetSchema,
  BotApiReplyTargetSchema,
  BotApiUrlButtonSchema,
  BotApiRouteButtonSchema,
  BotApiReplyButtonSchema,
  BotApiRichKeyboardButtonSchema,
  BotApiRichInlineKeyboardMarkupSchema,
  BotApiCardActionSchema,
  BotApiCardFieldSchema,
  BotApiCardBadgeSchema,
  BotApiCardSchema,
  BotApiAtumSendMessageSchema,
  BotApiAtumSendPhotoSchema,
  BotApiLinkPreviewOptionsSchema,
} from "@atum-platform/app-protocol";
// The app-facing 1.2 request shapes live in the public app protocol (wire slice 1).
export {
  BOT_API_SPEC_LEVEL,
  BOT_API_RICH_MAX_CARDS,
  BOT_API_RICH_MAX_CARD_FIELDS,
  BOT_API_RICH_MAX_CARD_BUTTONS,
  BOT_API_RICH_FEATURE_HTML_FULL,
  singleLine,
  isSafeButtonUrl,
  richButtonUrlSchema,
  BotApiStartParamSchema,
  BotApiRichCardIdSchema,
  BotApiRichBadgeToneSchema,
  BotApiRichLayoutSchema,
  BotApiRouteTargetSchema,
  BotApiReplyTargetSchema,
  BotApiUrlButtonSchema,
  BotApiRouteButtonSchema,
  BotApiReplyButtonSchema,
  BotApiRichKeyboardButtonSchema,
  BotApiRichInlineKeyboardMarkupSchema,
  BotApiCardActionSchema,
  BotApiCardFieldSchema,
  BotApiCardBadgeSchema,
  BotApiCardSchema,
  BotApiAtumSendMessageSchema,
  BotApiAtumSendPhotoSchema,
  BotApiLinkPreviewOptionsSchema,
};
export type {
  BotApiAtumSendMessage,
  BotApiAtumSendPhoto,
  BotApiLinkPreviewOptions,
} from "@atum-platform/app-protocol";

/**
 * `atum.bot-api/1.2` additive rich presentation contract.
 *
 * Wire protocol literal remains `atum.bot-api/1.1` (matching the 0350
 * app-origin amendment). The frozen `io.atum.bot_api/1` Matrix block is never
 * modified; all additive rich presentation lives in the sibling
 * `io.atum.bot_api.rich` key (`io.atum.bot_api.rich/1`).
 *
 * Strictly app-agnostic: zero catalog slugs, app names, or per-app schemas.
 */
export const BOT_API_MATRIX_RICH_KEY = "io.atum.bot_api.rich" as const;
export const BOT_API_MATRIX_RICH_VERSION = "io.atum.bot_api.rich/1" as const;

/**
 * Max serialized UTF-8 byte length of a composed Matrix `m.room.message`
 * `content` carrying `io.atum.bot_api.rich/1` (36 KiB).
 *
 * Matrix caps complete events at 65,536 bytes. In Megolm-encrypted DMs,
 * plaintext `content` + inner `{type, room_id}` wrapper expands by ~4/3 under
 * Base64 ciphertext encoding (~49.7 KiB at 36 KiB) plus ~2-4 KiB for outer
 * `m.room.encrypted` / `m.relates_to` / homeserver PDU fields (~53.7 KiB total),
 * keeping every Shell-accepted message safely under 65,536 bytes.
 */
export const BOT_API_RICH_MAX_CONTENT_BYTES = 36 * 1024;
export const BOT_API_RICH_MAX_TEXT_HTML_UTF16 = 16_384;
export const BOT_API_RICH_MAX_REQUIRES = 8;

const uuidSchema = z.string().uuid();
const positiveSafeIntSchema = z.number().int().positive().max(Number.MAX_SAFE_INTEGER);

const isValidUnicode = (value: string): boolean => {
  for (let i = 0; i < value.length; i += 1) {
    const code = value.charCodeAt(i);
    if (code >= 0xd800 && code <= 0xdbff) {
      const low = value.charCodeAt(++i);
      if (!(low >= 0xdc00 && low <= 0xdfff)) return false;
    } else if (code >= 0xdc00 && code <= 0xdfff) {
      return false;
    }
  }
  return true;
};


const richHtmlSchema = z.string()
  .min(1)
  .check(utf16Max(BOT_API_RICH_MAX_TEXT_HTML_UTF16))
  .refine(isValidUnicode, "invalid unicode");

export const BotApiRichFeatureNameSchema = z.string().regex(/^[a-z][a-z0-9_.-]{0,31}$/u);
export const BotApiRichNotifySchema = z.enum(["default", "silent"]);

// --- Matrix sibling block (`io.atum.bot_api.rich/1`) ------------------------

export const BotApiRichMatrixButtonSchema = z.discriminatedUnion("kind", [
  z.strictObject({ kind: z.literal("url"), label: z.string().min(1).check(utf16Max(64)), url: richButtonUrlSchema }),
  z.strictObject({
    kind: z.literal("route"),
    label: singleLine(64),
    route_id: AppRouteIdSchema,
    start_param: BotApiStartParamSchema.optional(),
    url: richButtonUrlSchema,
  }),
  z.strictObject({ kind: z.literal("reply"), label: singleLine(64), text: singleLine(256) }),
]);

export const BotApiRichMatrixActionSchema = z.discriminatedUnion("kind", [
  z.strictObject({ kind: z.literal("url"), url: richButtonUrlSchema }),
  z.strictObject({
    kind: z.literal("route"),
    route_id: AppRouteIdSchema,
    start_param: BotApiStartParamSchema.optional(),
    url: richButtonUrlSchema,
  }),
]);

export const BotApiRichMatrixCardSchema = z.strictObject({
  kind: z.literal("card"),
  id: BotApiRichCardIdSchema.optional(),
  eyebrow: singleLine(40).optional(),
  title: singleLine(120),
  subtitle: singleLine(240).optional(),
  fields: z.array(BotApiCardFieldSchema).min(1).max(BOT_API_RICH_MAX_CARD_FIELDS).optional(),
  badge: z.strictObject({ text: singleLine(24), tone: BotApiRichBadgeToneSchema }).optional(),
  footer: singleLine(120).optional(),
  action: BotApiRichMatrixActionSchema.optional(),
  buttons: z.array(BotApiRichMatrixButtonSchema).min(1).max(BOT_API_RICH_MAX_CARD_BUTTONS).optional(),
});

export const BotApiRichLinkPreviewSchema = z.discriminatedUnion("mode", [
  z.strictObject({ mode: z.literal("off") }),
  z.strictObject({ mode: z.literal("url"), url: richButtonUrlSchema }),
]);

/**
 * Telegram `LinkPreviewOptions` layout hints carried beside `link_preview`
 * (only `true` values are emitted; Telegram ignores the media-size hints
 * unless the URL was explicitly specified). Additive top-level key: older
 * 1.2 readers ignore it under Reader Rule R4, so `link_preview` itself stays
 * a strict, unchanged shape.
 */
export const BotApiRichLinkPreviewStyleSchema = z.strictObject({
  show_above_text: z.literal(true).optional(),
  prefer_small_media: z.literal(true).optional(),
  prefer_large_media: z.literal(true).optional(),
}).refine((value) => Object.keys(value).length > 0, "empty link_preview_style")
  .refine((value) => !(value.prefer_small_media && value.prefer_large_media), "conflicting media size");

const richPayloadFields = {
  version: z.literal(BOT_API_MATRIX_RICH_VERSION),
  requires: z.array(BotApiRichFeatureNameSchema).max(BOT_API_RICH_MAX_REQUIRES).optional(),
  text_html: richHtmlSchema.optional(),
  keyboard: z.array(z.array(BotApiRichMatrixButtonSchema).min(1).max(4)).min(1).max(8).optional(),
  cards: z.array(BotApiRichMatrixCardSchema).min(1).max(BOT_API_RICH_MAX_CARDS).optional(),
  layout: BotApiRichLayoutSchema.optional(),
  notify: BotApiRichNotifySchema.optional(),
  push_preview: singleLine(160).optional(),
  link_preview: BotApiRichLinkPreviewSchema.optional(),
  link_preview_style: BotApiRichLinkPreviewStyleSchema.optional(),
};

/**
 * Reserve-time presentation template stored before Postgres allocates
 * `public_message_id`. Hydrated with authoritative `(bot_id, public_message_id)`
 * from the outbound lease at claim/publish time.
 */
export const BotApiRichTemplateSchema = z.strictObject(richPayloadFields).superRefine((value, ctx) => {
  if (value.layout !== undefined && (!value.cards || value.cards.length === 0)) {
    ctx.addIssue({ code: "custom", path: ["layout"], message: "layout requires cards" });
  }
  if (value.link_preview_style !== undefined && value.link_preview?.mode !== "url") {
    ctx.addIssue({ code: "custom", path: ["link_preview_style"], message: "link_preview_style requires a url link_preview" });
  }
});

/**
 * Published Matrix `io.atum.bot_api.rich` block.
 * Top level uses `z.object` (non-strict) so unknown additive top-level keys are
 * ignored safely by older 1.2 clients (Reader Rule R4).
 */
export const BotApiMatrixRichSchema = z.object({
  ...richPayloadFields,
  bot_id: uuidSchema,
  public_message_id: positiveSafeIntSchema,
}).superRefine((value, ctx) => {
  if (value.layout !== undefined && (!value.cards || value.cards.length === 0)) {
    ctx.addIssue({ code: "custom", path: ["layout"], message: "layout requires cards" });
  }
});

export type BotApiRichTemplate = z.infer<typeof BotApiRichTemplateSchema>;
export type BotApiMatrixRich = z.infer<typeof BotApiMatrixRichSchema>;
export type BotApiRichMatrixButton = z.infer<typeof BotApiRichMatrixButtonSchema>;
export type BotApiRichMatrixAction = z.infer<typeof BotApiRichMatrixActionSchema>;
export type BotApiRichMatrixCard = z.infer<typeof BotApiRichMatrixCardSchema>;
export type BotApiRichLinkPreview = z.infer<typeof BotApiRichLinkPreviewSchema>;
export type BotApiRichLinkPreviewStyle = z.infer<typeof BotApiRichLinkPreviewStyleSchema>;

/**
 * Bind an authoritative lease's `(bot_id, public_message_id)` onto a reserved
 * presentation template immediately before Matrix publication.
 */
export function hydrateBotApiRichBlock(
  template: BotApiRichTemplate,
  lease: { botId: string; publicMessageId: number },
): BotApiMatrixRich {
  const validTemplate = BotApiRichTemplateSchema.parse(template);
  return BotApiMatrixRichSchema.parse({
    ...validTemplate,
    bot_id: lease.botId.toLowerCase(),
    public_message_id: lease.publicMessageId,
  });
}

// --- Pure client reader & golden render model (R1–R7) -----------------------

export interface BotApiRichV1Authorization {
  botId: string;
  publicMessageId: number;
}

export interface BotApiRichRenderModel {
  text:
    | { kind: "html"; html: string }
    | { kind: "plain"; body: string };
  cards: BotApiRichMatrixCard[];
  layout: "stack" | "carousel" | null;
  keyboard: BotApiRichMatrixButton[][];
  notify: "default" | "silent";
  pushPreview: string | null;
  linkPreview: BotApiRichLinkPreview;
  /** Present only when the block carries a valid style beside a `url` preview. */
  linkPreviewStyle?: BotApiRichLinkPreviewStyle;
}

const KNOWN_BUTTON_KINDS = new Set(["url", "route", "reply"]);
const KNOWN_ACTION_KINDS = new Set(["url", "route"]);
const LOWERCASE_KIND_TOKEN = /^[a-z][a-z0-9_-]{0,31}$/u;

function isRecord(value: unknown): value is Record<string, unknown> {
  return Boolean(value) && typeof value === "object" && !Array.isArray(value);
}

/**
 * R5 button degradation: an unknown lowercase `kind` becomes a `url` button if
 * it carries valid `label` + `url`, else is removed. Known kinds pass through
 * untouched so R6 strict validation rejects malformed known shapes.
 */
function degradeButton(raw: unknown): { keep: boolean; value?: unknown } {
  if (!isRecord(raw)) return { keep: true, value: raw };
  const kind = raw.kind;
  if (typeof kind !== "string" || KNOWN_BUTTON_KINDS.has(kind)) {
    return { keep: true, value: raw };
  }
  if (!LOWERCASE_KIND_TOKEN.test(kind)) {
    return { keep: true, value: raw };
  }
  const label = singleLine(64).safeParse(raw.label);
  const url = richButtonUrlSchema.safeParse(raw.url);
  if (label.success && url.success) {
    return { keep: true, value: { kind: "url", label: label.data, url: url.data } };
  }
  return { keep: false };
}

function degradeAction(raw: unknown): { keep: boolean; value?: unknown } {
  if (raw === undefined) return { keep: false };
  if (!isRecord(raw)) return { keep: true, value: raw };
  const kind = raw.kind;
  if (typeof kind !== "string" || KNOWN_ACTION_KINDS.has(kind)) {
    return { keep: true, value: raw };
  }
  if (!LOWERCASE_KIND_TOKEN.test(kind)) {
    return { keep: true, value: raw };
  }
  const url = richButtonUrlSchema.safeParse(raw.url);
  if (url.success) {
    return { keep: true, value: { kind: "url", url: url.data } };
  }
  return { keep: false };
}

function degradeKeyboard(raw: unknown): unknown {
  if (!Array.isArray(raw) || raw.length === 0) return raw;
  const rows: unknown[][] = [];
  for (const rawRow of raw) {
    if (!Array.isArray(rawRow) || rawRow.length === 0) return raw;
    const row: unknown[] = [];
    for (const rawButton of rawRow) {
      const degraded = degradeButton(rawButton);
      if (degraded.keep) row.push(degraded.value);
    }
    if (row.length > 0) rows.push(row);
  }
  return rows.length > 0 ? rows : undefined;
}

function degradeCards(raw: unknown): unknown {
  if (!Array.isArray(raw) || raw.length === 0) return raw;
  const cards: unknown[] = [];
  for (const rawCard of raw) {
    if (!isRecord(rawCard)) return raw;
    const kind = rawCard.kind;
    if (typeof kind === "string" && kind !== "card" && LOWERCASE_KIND_TOKEN.test(kind)) {
      continue;
    }
    const nextCard: Record<string, unknown> = { ...rawCard };
    if ("action" in nextCard) {
      const degradedAction = degradeAction(nextCard.action);
      if (degradedAction.keep) nextCard.action = degradedAction.value;
      else delete nextCard.action;
    }
    if ("buttons" in nextCard) {
      if (!Array.isArray(nextCard.buttons) || nextCard.buttons.length === 0) return raw;
      const nextButtons: unknown[] = [];
      for (const rawButton of nextCard.buttons) {
        const degraded = degradeButton(rawButton);
        if (degraded.keep) nextButtons.push(degraded.value);
      }
      if (nextButtons.length > 0) nextCard.buttons = nextButtons;
      else delete nextCard.buttons;
    }
    cards.push(nextCard);
  }
  return cards.length > 0 ? cards : undefined;
}

/**
 * Pure reference parser implementing Reader Rules R1–R7 identically across
 * Desktop and iOS conformance fixtures.
 *
 * Returns `null` whenever the rich block is absent, unauthorised, requires an
 * unsupported feature, or fails strict validation — callers MUST fall back to
 * frozen v1 rendering without discarding the message.
 */
export function parseBotApiRichRenderModel(
  eventContent: Record<string, unknown>,
  v1Auth: BotApiRichV1Authorization,
  options?: { supportedFeatures?: ReadonlySet<string> },
): BotApiRichRenderModel | null {
  const rawRich = eventContent[BOT_API_MATRIX_RICH_KEY];
  if (!isRecord(rawRich)) return null;

  // R1 & R2: v1 authorization must be valid and match rich block binding.
  const body = typeof eventContent.body === "string" ? eventContent.body : null;
  if (!body || !uuidSchema.safeParse(v1Auth.botId).success || !positiveSafeIntSchema.safeParse(v1Auth.publicMessageId).success) {
    return null;
  }
  if (rawRich.version !== BOT_API_MATRIX_RICH_VERSION) return null;
  if (typeof rawRich.bot_id !== "string" || rawRich.bot_id.toLowerCase() !== v1Auth.botId.toLowerCase()) {
    return null;
  }
  if (rawRich.public_message_id !== v1Auth.publicMessageId) return null;

  // R3: `requires` capability gate.
  const supported = options?.supportedFeatures ?? new Set<string>();
  if (rawRich.requires !== undefined) {
    const parsedRequires = z.array(BotApiRichFeatureNameSchema).max(BOT_API_RICH_MAX_REQUIRES).safeParse(rawRich.requires);
    if (!parsedRequires.success) return null;
    for (const feature of parsedRequires.data) {
      if (!supported.has(feature)) return null;
    }
  }

  // R4 & R5: ignore unknown top-level keys; degrade unknown element kinds alone.
  const candidate: Record<string, unknown> = {
    version: rawRich.version,
    bot_id: rawRich.bot_id.toLowerCase(),
    public_message_id: rawRich.public_message_id,
  };
  if (rawRich.requires !== undefined) candidate.requires = rawRich.requires;
  if (rawRich.text_html !== undefined) candidate.text_html = rawRich.text_html;
  if (rawRich.notify !== undefined) candidate.notify = rawRich.notify;
  if (rawRich.push_preview !== undefined) candidate.push_preview = rawRich.push_preview;
  if (rawRich.link_preview !== undefined) candidate.link_preview = rawRich.link_preview;
  // Additive layout hints degrade alone: an invalid style is dropped, never the block.
  if (rawRich.link_preview_style !== undefined
    && isRecord(rawRich.link_preview)
    && rawRich.link_preview.mode === "url"
    && BotApiRichLinkPreviewStyleSchema.safeParse(rawRich.link_preview_style).success) {
    candidate.link_preview_style = rawRich.link_preview_style;
  }

  if (rawRich.keyboard !== undefined) {
    const keyboard = degradeKeyboard(rawRich.keyboard);
    if (keyboard !== undefined) candidate.keyboard = keyboard;
  }
  if (rawRich.cards !== undefined) {
    const cards = degradeCards(rawRich.cards);
    if (cards !== undefined) {
      candidate.cards = cards;
      if (rawRich.layout !== undefined) candidate.layout = rawRich.layout;
    }
  } else if (rawRich.layout !== undefined) {
    candidate.layout = rawRich.layout;
  }

  // R6: strict validation of known shapes.
  const parsed = BotApiMatrixRichSchema.safeParse(candidate);
  if (!parsed.success) return null;
  const rich = parsed.data;

  // R7: clean text_html if provided, else plain body (never draws v1 formatted_body tail).
  const cards = rich.cards ?? [];
  const layout = cards.length === 0 ? null : (rich.layout ?? (cards.length > 1 ? "carousel" : "stack"));

  return {
    text: rich.text_html !== undefined
      ? { kind: "html", html: rich.text_html }
      : { kind: "plain", body },
    cards,
    layout,
    keyboard: rich.keyboard ?? [],
    notify: rich.notify ?? "default",
    pushPreview: rich.push_preview ?? null,
    linkPreview: rich.link_preview ?? { mode: "off" },
    ...(rich.link_preview_style !== undefined ? { linkPreviewStyle: rich.link_preview_style } : {}),
  };
}
