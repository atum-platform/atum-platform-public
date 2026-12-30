import {
  BOT_API_MATRIX_METADATA_VERSION,
  BOT_API_MATRIX_RICH_KEY,
  BOT_API_MATRIX_RICH_VERSION,
  BOT_API_RICH_FEATURE_HTML_FULL,
  BOT_API_RICH_MAX_CONTENT_BYTES,
  BotApiLinkPreviewOptionsSchema,
  BotApiRichLinkPreviewSchema,
  BotApiRichTemplateSchema,
  hydrateBotApiRichBlock,
  type BotApiAtumSendMessage,
  type BotApiAtumSendPhoto,
  type BotApiLinkPreviewOptions,
  type BotApiRichLinkPreview,
  type BotApiRichLinkPreviewStyle,
  type BotApiRichMatrixButton,
  type BotApiRichMatrixCard,
  type BotApiRichTemplate,
} from "@atum/protocol/bot-api";
import type { z } from "zod";
import type { BotApiInlineKeyboardMarkupSchema } from "@atum/protocol/bot-api";

import { resolveAppRegistration } from "@/lib/app-registration";
import { createServiceRoleClient } from "@/lib/supabase/service";
import { BotApiHttpError } from "./errors";
import { formattedBodyRequiresHtmlFull, type FormattedText } from "./formatting";

type InlineKeyboardMarkup = z.infer<typeof BotApiInlineKeyboardMarkupSchema>;
type InlineKeyboardButton = InlineKeyboardMarkup["inline_keyboard"][number][number];

const MAX_FORMATTED_BODY_UTF16 = 16_384;
const CREDENTIAL_PARAM_NAME = /(?:^|[_-])(?:token|code|key|sig|signature|nonce|auth|session|otp|secret|password|ticket)(?:$|[_-])/iu;
const LONG_BEARER_VALUE = /^[A-Za-z0-9_-]{24,}$/u;

export interface AppLaunchRouteSurface {
  sessionRouteIds: ReadonlySet<string>;
  allowedWebOrigins: ReadonlySet<string>;
}

/**
 * Resolve an app's active session-required routes and digest-verified web origin
 * via the existing `atum.app_launch_declaration` RPC + `resolveAppRegistration`.
 * Zero new registries or tables; fails closed when unapproved or unavailable.
 */
export async function resolveDefaultAppLaunchSurface(appId: string): Promise<AppLaunchRouteSurface | null> {
  const client = createServiceRoleClient();
  if (!client) return null;
  const [{ data: declarationData, error: declarationError }, { data: appRow, error: appError }] = await Promise.all([
    client.schema("atum").rpc("app_launch_declaration", { target_app_id: appId }),
    client.schema("atum").from("apps").select("slug").eq("id", appId).maybeSingle(),
  ]);
  if (declarationError || appError) throw new BotApiHttpError(503, "Service Unavailable: bot API unavailable");
  const row = declarationData && typeof declarationData === "object" && !Array.isArray(declarationData)
    ? declarationData as { session_route_ids?: unknown; app_version_id?: unknown }
    : null;
  const sessionRouteIds = new Set<string>(
    row && Array.isArray(row.session_route_ids)
      ? row.session_route_ids.filter((route): route is string => typeof route === "string")
      : [],
  );
  const allowedWebOrigins = new Set<string>();
  const slug = typeof appRow?.slug === "string" ? appRow.slug : null;
  if (slug) {
    const resolved = await resolveAppRegistration(slug, client);
    if (resolved.status === "temporarily_unavailable") {
      throw new BotApiHttpError(503, "Service Unavailable: bot API unavailable");
    }
    if (resolved.status === "ready"
      && resolved.appId === appId
      && (row?.app_version_id === undefined || resolved.appVersionId === row.app_version_id)) {
      const origin = resolved.registration.surface?.web_origin
        ? canonicalOrigin(resolved.registration.surface.web_origin)
        : null;
      if (origin) allowedWebOrigins.add(origin);
    }
  }
  return { sessionRouteIds, allowedWebOrigins };
}

export function isBotApiRichEmitEnabled(env: NodeJS.ProcessEnv = process.env): boolean {
  return env.BOT_API_RICH_EMIT === "true";
}

/**
 * `html_full`: `parse_mode: "HTML"` admits the wider Matrix HTML subset.
 * Default OFF. A Matrix event is shared by every client and the shipped iOS
 * renderer drops the whole formatted body to plain `body` on any tag outside
 * its allow-list, so this stays off until the Desktop and iOS renderers ship.
 * Effective only with `BOT_API_RICH_EMIT`: wider HTML must always travel with
 * a rich block carrying `requires: ["html_full"]`.
 */
export function isBotApiHtmlFullEmitEnabled(env: NodeJS.ProcessEnv = process.env): boolean {
  return isBotApiRichEmitEnabled(env) && env.BOT_API_HTML_FULL_EMIT === "true";
}

/**
 * `link_preview_default`: Telegram's default of previewing the first eligible
 * link, emitted as an explicit `link_preview: { mode: "url" }`. Default OFF and
 * effective only with `BOT_API_RICH_EMIT`, because the preview travels in the
 * rich block.
 */
export function isBotApiLinkPreviewDefaultEnabled(env: NodeJS.ProcessEnv = process.env): boolean {
  return isBotApiRichEmitEnabled(env) && env.BOT_API_LINK_PREVIEW_EMIT === "true";
}

function escHtml(value: string): string {
  return value.replace(/&/gu, "&amp;").replace(/</gu, "&lt;").replace(/>/gu, "&gt;");
}

function escAttr(value: string): string {
  return escHtml(value).replace(/"/gu, "&quot;");
}

function hostEscapeHtml(value: string): string {
  return value.replace(/[&<>"']/gu, (character) => ({
    "&": "&amp;",
    "<": "&lt;",
    ">": "&gt;",
    '"': "&quot;",
    "'": "&#39;",
  })[character]!);
}

function hostNormalizeUrl(raw: string): string {
  try {
    return new URL(raw).toString();
  } catch {
    return raw;
  }
}

function escapePlainToHtml(value: string): string {
  return escHtml(value).replace(/\r?\n/gu, "<br>");
}

export function hasRichFeaturesInMessage(input: {
  atum?: BotApiAtumSendMessage | undefined;
  reply_markup?: InlineKeyboardMarkup | undefined;
}): boolean {
  if (input.atum !== undefined) return true;
  if (!input.reply_markup) return false;
  return input.reply_markup.inline_keyboard
    .flat()
    .some((button) => "atum_route" in button || "atum_reply" in button);
}

export function hasRichFeaturesInPhoto(input: {
  atum?: BotApiAtumSendPhoto | undefined;
  reply_markup?: InlineKeyboardMarkup | undefined;
}): boolean {
  if (input.atum !== undefined) return true;
  if (!input.reply_markup) return false;
  return input.reply_markup.inline_keyboard
    .flat()
    .some((button) => "atum_route" in button || "atum_reply" in button);
}

/**
 * When `BOT_API_RICH_EMIT` is off, reject additive 1.2 fields with exact 1.1
 * HTTP errors before reservation so rolling deploys remain fail-loud.
 */
export function assertRichFeaturesAllowed(
  input: { atum?: unknown; reply_markup?: InlineKeyboardMarkup | undefined },
  richEnabled: boolean,
): void {
  if (richEnabled) return;
  if (input.atum !== undefined) {
    throw new BotApiHttpError(400, "Bad Request: unsupported_parameter: atum");
  }
  for (const button of input.reply_markup?.inline_keyboard.flat() ?? []) {
    if ("atum_route" in button) {
      throw new BotApiHttpError(400, "Bad Request: unsupported_button_type: atum_route");
    }
    if ("atum_reply" in button) {
      throw new BotApiHttpError(400, "Bad Request: unsupported_button_type: atum_reply");
    }
  }
}

export function collectRouteTargets(input: {
  atum?: BotApiAtumSendMessage | undefined;
  reply_markup?: InlineKeyboardMarkup | undefined;
}): Array<{ routeId: string; url: string }> {
  const targets: Array<{ routeId: string; url: string }> = [];
  for (const button of input.reply_markup?.inline_keyboard.flat() ?? []) {
    if ("atum_route" in button) {
      targets.push({ routeId: button.atum_route.route_id, url: button.url });
    }
  }
  for (const card of input.atum?.cards ?? []) {
    if (card.action && "atum_route" in card.action) {
      targets.push({ routeId: card.action.atum_route.route_id, url: card.action.url });
    }
    for (const button of card.buttons ?? []) {
      if ("atum_route" in button) {
        targets.push({ routeId: button.atum_route.route_id, url: button.url });
      }
    }
  }
  return targets;
}

function canonicalOrigin(value: string): string | null {
  try {
    const parsed = new URL(value);
    if (parsed.protocol !== "https:" || parsed.username || parsed.password) return null;
    return parsed.origin.toLowerCase();
  } catch {
    return null;
  }
}

/**
 * Validate every `atum_route` button/action against the calling app's active
 * launch declaration (session-required route IDs + registered web origin).
 */
export function validateRouteTargets(
  targets: readonly { routeId: string; url: string }[],
  surface: AppLaunchRouteSurface,
): void {
  for (const target of targets) {
    if (!surface.sessionRouteIds.has(target.routeId)) {
      throw new BotApiHttpError(400, "Bad Request: BUTTON_ROUTE_INVALID");
    }
    const origin = canonicalOrigin(target.url);
    if (!origin || !surface.allowedWebOrigins.has(origin)) {
      throw new BotApiHttpError(400, "Bad Request: BUTTON_URL_INVALID");
    }
  }
}

function isCredentialShapedUrl(url: URL): boolean {
  if (url.username || url.password) return true;
  for (const [key, value] of url.searchParams.entries()) {
    if (CREDENTIAL_PARAM_NAME.test(key) || LONG_BEARER_VALUE.test(value)) return true;
  }
  return false;
}

function eligiblePreviewUrl(raw: string, ownWebOrigins?: ReadonlySet<string>): string | null {
  let url: URL;
  try {
    url = new URL(raw);
  } catch {
    return null;
  }
  if (url.protocol !== "https:" || isCredentialShapedUrl(url)) return null;
  if (ownWebOrigins?.has(url.origin.toLowerCase())) return null;
  const preview = BotApiRichLinkPreviewSchema.safeParse({ mode: "url", url: url.toString() });
  return preview.success && preview.data.mode === "url" ? preview.data.url : null;
}

interface LinkPreviewDecisionInput {
  disableWebPagePreview?: boolean | undefined;
  linkPreviewOptions?: unknown;
  ownWebOrigins?: ReadonlySet<string> | undefined;
  /**
   * The message's own links in reading order (`collectBotApiMessageLinks`).
   * Supplied only while `link_preview_default` is on; its presence switches
   * on Telegram's default of previewing the first eligible link.
   */
  messageLinks?: readonly string[] | undefined;
}

function resolveBotLinkPreview(input: LinkPreviewDecisionInput): {
  preview: BotApiRichLinkPreview;
  style?: BotApiRichLinkPreviewStyle | undefined;
} {
  const off = { preview: { mode: "off" as const } };
  if (input.disableWebPagePreview === true) return off;
  let options: BotApiLinkPreviewOptions = {};
  if (input.linkPreviewOptions !== undefined) {
    const parsed = BotApiLinkPreviewOptionsSchema.safeParse(input.linkPreviewOptions);
    if (!parsed.success || parsed.data.is_disabled === true) return off;
    options = parsed.data;
  } else if (input.messageLinks === undefined) {
    return off;
  }
  let url: string | null = null;
  if (options.url) url = eligiblePreviewUrl(options.url, input.ownWebOrigins);
  else if (input.messageLinks) {
    for (const link of input.messageLinks) {
      // With html_full off, an HTML href keeps its raw `&amp;` (frozen path), so
      // eligibility is also judged on the entity-decoded form.
      if (link.includes("&amp;") && !eligiblePreviewUrl(link.replace(/&amp;/gu, "&"), input.ownWebOrigins)) continue;
      url = eligiblePreviewUrl(link, input.ownWebOrigins);
      if (url) break;
    }
  }
  if (!url) return off;
  const preview = { mode: "url" as const, url };
  if (input.messageLinks === undefined) return { preview };
  // Telegram: media-size hints apply only to an explicitly specified URL.
  const explicit = Boolean(options.url);
  const style: BotApiRichLinkPreviewStyle = {
    ...(options.show_above_text === true ? { show_above_text: true as const } : {}),
    ...(explicit && options.prefer_small_media === true && options.prefer_large_media !== true
      ? { prefer_small_media: true as const } : {}),
    ...(explicit && options.prefer_large_media === true && options.prefer_small_media !== true
      ? { prefer_large_media: true as const } : {}),
  };
  return Object.keys(style).length > 0 ? { preview, style } : { preview };
}

/**
 * Server-decided link preview policy:
 * - Without `messageLinks` (flag off) the default for ALL bot messages is
 *   `{ mode: "off" }` and only an explicit `link_preview_options.url` previews.
 * - With `messageLinks` (`link_preview_default` on) Telegram semantics apply:
 *   absent options, or options without `url`, preview the first eligible link
 *   of the message itself; `is_disabled` / `disable_web_page_preview` turn it
 *   off; an explicit `url` wins.
 * - Eligible means HTTPS, no credentials or credential-shaped params, and an
 *   origin that is NOT one of the sending app's own registered web origins.
 * - Never fetches anything server-side: clients resolve the emitted URL
 *   through Synapse's authenticated `preview_url`.
 */
export function decideBotLinkPreview(input: LinkPreviewDecisionInput): BotApiRichLinkPreview {
  return resolveBotLinkPreview(input).preview;
}

/**
 * Formatted text beyond the frozen Telegram subset is gated in the rich block
 * by `requires: ["html_full"]`, so a reader that cannot render it falls back
 * to v1 rendering instead of showing it half-rendered.
 */
function htmlFullRequires(formattedBody: string | undefined): { requires?: [typeof BOT_API_RICH_FEATURE_HTML_FULL] } {
  return formattedBodyRequiresHtmlFull(formattedBody) ? { requires: [BOT_API_RICH_FEATURE_HTML_FULL] } : {};
}

function toMatrixButton(button: InlineKeyboardButton): BotApiRichMatrixButton {
  if ("atum_route" in button) {
    return {
      kind: "route",
      label: button.text,
      route_id: button.atum_route.route_id,
      ...(button.atum_route.start_param !== undefined ? { start_param: button.atum_route.start_param } : {}),
      url: button.url,
    };
  }
  if ("atum_reply" in button) {
    return {
      kind: "reply",
      label: button.text,
      text: button.atum_reply.text ?? button.text,
    };
  }
  return { kind: "url", label: button.text, url: button.url };
}

/**
 * Legacy URL-only projection stored in `request.reply_markup` so an older host
 * can still publish without failing post-reservation (F2).
 */
export function projectLegacyUrlReplyMarkup(
  markup?: InlineKeyboardMarkup,
): { inline_keyboard: Array<Array<{ text: string; url: string }>> } | undefined {
  if (!markup) return undefined;
  const rows: Array<Array<{ text: string; url: string }>> = [];
  for (const row of markup.inline_keyboard) {
    const projected: Array<{ text: string; url: string }> = [];
    for (const button of row) {
      if ("url" in button) projected.push({ text: button.text, url: button.url });
    }
    if (projected.length > 0) rows.push(projected);
  }
  return rows.length > 0 ? { inline_keyboard: rows } : undefined;
}

function buildLegacyCardsHtml(cards: readonly BotApiRichMatrixCard[]): string {
  return cards
    .map((card) => {
      const lines: string[] = [];
      let header = `<strong>${escHtml(card.title)}</strong>`;
      if (card.subtitle) header += ` — ${escHtml(card.subtitle)}`;
      if (card.badge) header += ` [${escHtml(card.badge.text)}]`;
      lines.push(header);
      for (const field of card.fields ?? []) {
        lines.push(`${escHtml(field.label)}: ${escHtml(field.value)}`);
      }
      if (card.footer) lines.push(`<em>${escHtml(card.footer)}</em>`);
      if (card.action) {
        lines.push(`<a href="${escAttr(card.action.url)}">${escHtml(card.title)}</a>`);
      }
      for (const button of card.buttons ?? []) {
        if (button.kind === "reply") lines.push(`› ${escHtml(button.label)}`);
        else lines.push(`<a href="${escAttr(button.url)}">${escHtml(button.label)}</a>`);
      }
      return lines.join("<br>");
    })
    .join("<br><br>");
}

function buildLegacyReplyOnlyHintsHtml(rows: readonly (readonly BotApiRichMatrixButton[])[]): string {
  return rows
    .map((row) =>
      row
        .filter((button) => button.kind === "reply")
        .map((button) => `› ${escHtml(button.label)}`)
        .join(" · "),
    )
    .filter((line) => line.length > 0)
    .join("<br>");
}

function hostUrlLinksHtml(markup?: { inline_keyboard: Array<Array<{ text: string; url: string }>> }): string {
  if (!markup) return "";
  return markup.inline_keyboard
    .map((row) =>
      row
        .map((button) => `<a href="${hostEscapeHtml(hostNormalizeUrl(button.url))}">${hostEscapeHtml(button.text)}</a>`)
        .join(" · "),
    )
    .join("<br>");
}

/**
 * html_full pre-reserve check of the publisher's 16,384 UTF-16 bound on the
 * formatted body AFTER the host appends URL keyboard links. It uses the same
 * projection `composeRichSendMessage`/`composeRichSendPhoto` already enforce,
 * so it also covers html_full input that normalizes to legacy tags and
 * therefore composes no rich block.
 */
export function assertHtmlFullPostHostFitsBeforeReserve(
  rendered: FormattedText,
  replyMarkup: InlineKeyboardMarkup | undefined,
  kind: "message" | "caption",
): void {
  const hostLinks = hostUrlLinksHtml(projectLegacyUrlReplyMarkup(replyMarkup));
  const postHost = hostLinks
    ? `${rendered.formattedBody ?? hostEscapeHtml(rendered.body).replace(/\n/gu, "<br>")}<br><br>${hostLinks}`
    : rendered.formattedBody;
  if (postHost !== undefined && postHost.length > MAX_FORMATTED_BODY_UTF16) {
    throw new BotApiHttpError(400, `Bad Request: ${kind} is too long`);
  }
}

export interface ComposedRichSendMessage {
  rendered: FormattedText;
  legacyReplyMarkup?: { inline_keyboard: Array<Array<{ text: string; url: string }>> } | undefined;
  richTemplate: BotApiRichTemplate;
}

/**
 * Compose a 1.2 `sendMessage` into:
 * - complete legacy `rendered` (`body` + `formattedBody` with card/keyboard digest)
 * - URL-only `legacyReplyMarkup` (safe for old hosts)
 * - reserve-time `richTemplate` (hydrated with authoritative lease IDs at claim)
 *
 * Enforces composed `formatted_body` UTF-16 and total serialized Matrix content
 * bounds BEFORE `outbound_reserve` so `ok: true` never fails later on size.
 */
export function composeRichSendMessage(input: {
  rendered: FormattedText;
  atum?: BotApiAtumSendMessage | undefined;
  replyMarkup?: InlineKeyboardMarkup | undefined;
  disableNotification?: boolean | undefined;
  disableWebPagePreview?: boolean | undefined;
  linkPreviewOptions?: unknown;
  ownWebOrigins?: ReadonlySet<string> | undefined;
  /** Only while `link_preview_default` is on; see `decideBotLinkPreview`. */
  messageLinks?: readonly string[] | undefined;
}): ComposedRichSendMessage {
  const cards: BotApiRichMatrixCard[] | undefined = input.atum?.cards?.map((card) => ({
    kind: "card" as const,
    ...(card.id !== undefined ? { id: card.id } : {}),
    ...(card.eyebrow !== undefined ? { eyebrow: card.eyebrow } : {}),
    title: card.title,
    ...(card.subtitle !== undefined ? { subtitle: card.subtitle } : {}),
    ...(card.fields !== undefined ? { fields: card.fields } : {}),
    ...(card.badge !== undefined ? { badge: card.badge } : {}),
    ...(card.footer !== undefined ? { footer: card.footer } : {}),
    ...(card.action !== undefined
      ? {
          action: "atum_route" in card.action
            ? {
                kind: "route" as const,
                route_id: card.action.atum_route.route_id,
                ...(card.action.atum_route.start_param !== undefined
                  ? { start_param: card.action.atum_route.start_param }
                  : {}),
                url: card.action.url,
              }
            : { kind: "url" as const, url: card.action.url },
        }
      : {}),
    ...(card.buttons !== undefined ? { buttons: card.buttons.map(toMatrixButton) } : {}),
  }));

  const keyboard = input.replyMarkup?.inline_keyboard.map((row) => row.map(toMatrixButton));
  const linkPreview = resolveBotLinkPreview({
    disableWebPagePreview: input.disableWebPagePreview,
    linkPreviewOptions: input.linkPreviewOptions,
    ownWebOrigins: input.ownWebOrigins,
    messageLinks: input.messageLinks,
  });

  const richTemplate = BotApiRichTemplateSchema.parse({
    version: BOT_API_MATRIX_RICH_VERSION,
    ...htmlFullRequires(input.rendered.formattedBody),
    ...(input.rendered.formattedBody !== undefined ? { text_html: input.rendered.formattedBody } : {}),
    ...(keyboard !== undefined ? { keyboard } : {}),
    ...(cards !== undefined ? { cards } : {}),
    ...(cards !== undefined && input.atum?.layout !== undefined ? { layout: input.atum.layout } : {}),
    ...(input.disableNotification === true ? { notify: "silent" as const } : {}),
    ...(input.atum?.push_preview !== undefined ? { push_preview: input.atum.push_preview } : {}),
    link_preview: linkPreview.preview,
    ...(linkPreview.style !== undefined ? { link_preview_style: linkPreview.style } : {}),
  });

  const legacyReplyMarkup = projectLegacyUrlReplyMarkup(input.replyMarkup);
  // The host already appends URL links from `reply_markup`; Shell appends only
  // card digests and reply-only hints so links are never doubled on publish.
  const tailParts: string[] = [];
  if (cards && cards.length > 0) tailParts.push(buildLegacyCardsHtml(cards));
  if (keyboard && keyboard.length > 0) {
    const replyHints = buildLegacyReplyOnlyHintsHtml(keyboard);
    if (replyHints) tailParts.push(replyHints);
  }
  const tailHtml = tailParts.join("<br><br>");

  const legacyFormattedBody = tailHtml
    ? `${input.rendered.formattedBody ?? escapePlainToHtml(input.rendered.body)}<br><br>${tailHtml}`
    : input.rendered.formattedBody;

  // Enforce the post-host 16,384 UTF-16 limit (matching BotApiWorker exact URL
  // normalization and HTML escaping when appending URL keyboard links).
  const hostLinks = hostUrlLinksHtml(legacyReplyMarkup);
  const postHostFormattedBody = hostLinks
    ? `${legacyFormattedBody ?? hostEscapeHtml(input.rendered.body).replace(/\n/gu, "<br>")}<br><br>${hostLinks}`
    : legacyFormattedBody;

  if (postHostFormattedBody !== undefined && postHostFormattedBody.length > MAX_FORMATTED_BODY_UTF16) {
    throw new BotApiHttpError(400, "Bad Request: message is too long");
  }

  // Upper-bound check of serialized Matrix event content using placeholder IDs
  // and worst-case reply relation metadata so Megolm-encrypted events (Base64
  // 4/3 expansion + outer m.room.encrypted/PDU envelope) stay safely under
  // Matrix's 65,536-byte event limit and the SDK's 48 KiB plaintext ceiling.
  const probeContent = {
    msgtype: "m.text",
    body: input.rendered.body,
    ...(postHostFormattedBody !== undefined
      ? { format: "org.matrix.custom.html", formatted_body: postHostFormattedBody }
      : {}),
    "m.relates_to": { "m.in_reply_to": { event_id: `$${"0".repeat(64)}` } },
    "io.atum.bot_api": {
      version: BOT_API_MATRIX_METADATA_VERSION,
      bot_id: "00000000-0000-4000-8000-000000000000",
      public_message_id: Number.MAX_SAFE_INTEGER,
      fallback_text: input.rendered.body,
    },
    [BOT_API_MATRIX_RICH_KEY]: hydrateBotApiRichBlock(richTemplate, {
      botId: "00000000-0000-4000-8000-000000000000",
      publicMessageId: Number.MAX_SAFE_INTEGER,
    }),
  };
  if (Buffer.byteLength(JSON.stringify(probeContent), "utf8") > BOT_API_RICH_MAX_CONTENT_BYTES) {
    throw new BotApiHttpError(400, "Bad Request: message is too long");
  }

  return {
    rendered: {
      body: input.rendered.body,
      ...(legacyFormattedBody !== undefined ? { formattedBody: legacyFormattedBody } : {}),
    },
    legacyReplyMarkup,
    richTemplate,
  };
}

export function composeRichSendPhoto(input: {
  renderedCaption?: FormattedText | undefined;
  atum?: BotApiAtumSendPhoto | undefined;
  replyMarkup?: InlineKeyboardMarkup | undefined;
  disableNotification?: boolean | undefined;
}): {
  legacyReplyMarkup?: { inline_keyboard: Array<Array<{ text: string; url: string }>> } | undefined;
  richTemplate: BotApiRichTemplate;
} {
  const keyboard = input.replyMarkup?.inline_keyboard.map((row) => row.map(toMatrixButton));
  const legacyReplyMarkup = projectLegacyUrlReplyMarkup(input.replyMarkup);
  const richTemplate = BotApiRichTemplateSchema.parse({
    version: BOT_API_MATRIX_RICH_VERSION,
    ...htmlFullRequires(input.renderedCaption?.formattedBody),
    ...(input.renderedCaption?.formattedBody !== undefined ? { text_html: input.renderedCaption.formattedBody } : {}),
    ...(keyboard !== undefined ? { keyboard } : {}),
    ...(input.disableNotification === true ? { notify: "silent" as const } : {}),
    ...(input.atum?.push_preview !== undefined ? { push_preview: input.atum.push_preview } : {}),
    link_preview: { mode: "off" },
  });
  const body = input.renderedCaption?.body ?? "photo";
  const caption = input.renderedCaption?.body;
  const hostLinks = hostUrlLinksHtml(legacyReplyMarkup);
  const postHostFormattedBody = hostLinks
    ? `${input.renderedCaption?.formattedBody ?? hostEscapeHtml(body).replace(/\n/gu, "<br>")}<br><br>${hostLinks}`
    : input.renderedCaption?.formattedBody;
  if (postHostFormattedBody !== undefined && postHostFormattedBody.length > MAX_FORMATTED_BODY_UTF16) {
    throw new BotApiHttpError(400, "Bad Request: message is too long");
  }
  const probeContent = {
    msgtype: "m.image",
    body,
    url: `mxc://matrix.atumplatform.com/${"0".repeat(64)}`,
    file: {
      url: `mxc://matrix.atumplatform.com/${"0".repeat(64)}`,
      v: "v2",
      key: { kty: "oct", key_ops: ["encrypt", "decrypt"], alg: "A256CTR", k: "0".repeat(44), ext: true },
      iv: "0".repeat(24),
      hashes: { sha256: "0".repeat(44) },
    },
    info: { mimetype: "image/webp", size: 10 * 1024 * 1024, w: 65535, h: 65535 },
    "m.relates_to": { "m.in_reply_to": { event_id: `$${"0".repeat(64)}` } },
    ...(postHostFormattedBody !== undefined
      ? { format: "org.matrix.custom.html", formatted_body: postHostFormattedBody }
      : {}),
    "io.atum.bot_api": {
      version: BOT_API_MATRIX_METADATA_VERSION,
      bot_id: "00000000-0000-4000-8000-000000000000",
      public_message_id: Number.MAX_SAFE_INTEGER,
      ...(caption !== undefined ? { fallback_text: caption } : {}),
      photo: {
        file_ref: `mref_${"0".repeat(192)}`,
        width: 65535,
        height: 65535,
        mime_type: "image/webp",
        ...(caption !== undefined ? { caption } : {}),
      },
    },
    [BOT_API_MATRIX_RICH_KEY]: hydrateBotApiRichBlock(richTemplate, {
      botId: "00000000-0000-4000-8000-000000000000",
      publicMessageId: Number.MAX_SAFE_INTEGER,
    }),
  };
  if (Buffer.byteLength(JSON.stringify(probeContent), "utf8") > BOT_API_RICH_MAX_CONTENT_BYTES) {
    throw new BotApiHttpError(400, "Bad Request: message is too long");
  }
  return {
    legacyReplyMarkup,
    richTemplate,
  };
}

/**
 * Hydrate complete Matrix `m.text` content from a claimed outbound lease,
 * binding the Postgres-allocated `public_message_id` and `bot_id` into both
 * frozen `io.atum.bot_api/1` and sibling `io.atum.bot_api.rich/1`.
 */
export function hydrateClaimedMatrixContent(lease: {
  bot_id: string;
  method: string;
  message?: { message_id: number } | undefined;
  request: Record<string, unknown>;
}): Record<string, unknown> | undefined {
  if (lease.method !== "sendMessage" && lease.method !== "sendPhoto") return undefined;
  const rawTemplate = lease.request.rich_template;
  if (!rawTemplate || !lease.message?.message_id) return undefined;
  const parsedTemplate = BotApiRichTemplateSchema.safeParse(rawTemplate);
  if (!parsedTemplate.success) return undefined;

  const rich = hydrateBotApiRichBlock(parsedTemplate.data, {
    botId: lease.bot_id,
    publicMessageId: lease.message.message_id,
  });

  if (lease.method === "sendPhoto") {
    return { [BOT_API_MATRIX_RICH_KEY]: rich };
  }

  const body = typeof lease.request.body === "string"
    ? lease.request.body
    : (typeof lease.request.text === "string" ? lease.request.text : "");
  const formattedBody = typeof lease.request.formatted_body === "string"
    ? lease.request.formatted_body
    : undefined;

  return {
    msgtype: "m.text",
    body,
    ...(formattedBody !== undefined
      ? { format: "org.matrix.custom.html", formatted_body: formattedBody }
      : {}),
    "io.atum.bot_api": {
      version: BOT_API_MATRIX_METADATA_VERSION,
      bot_id: lease.bot_id.toLowerCase(),
      public_message_id: lease.message.message_id,
      fallback_text: body,
    },
    [BOT_API_MATRIX_RICH_KEY]: rich,
  };
}
