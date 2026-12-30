import { botPanelMethod } from "./panel";
import { createHash, randomBytes } from "node:crypto";
import { isIP } from "node:net";

import {
  BotApiAdminIssueTokenSchema,
  BotApiAdminDeliveryActionSchema,
  BotApiAdminPauseSchema,
  BotApiAdminRevokeTokenSchema,
  BotApiAdminRotateTokenSchema,
  type BotApiFeatureNameSchema,
  BotApiHealthSummarySchema,
  BotApiSendMessageRequestSchema,
  BotApiSendPhotoRequestSchema,
  BotApiSetChatChipsRequestSchema,
} from "@atum/protocol/bot-api";
import { ZodError, type z } from "zod";

import { isAdminUser } from "@/lib/admin";
import { PRIVATE_NO_STORE_HEADERS, UUID_V15_RE } from "@/lib/http-guards";
import { createClient } from "@/lib/supabase/server";
import { BotApiHttpError, BotApiRpcRefusalError, botApiFailure, botApiJson } from "./errors";
import {
  assertHtmlFullRenderedLimits,
  collectBotApiMessageLinks,
  formatBotApiText,
  formattedBodyRequiresHtmlFull,
} from "./formatting";
import { assertPublicBotApiNetworkUrl, fetchRemoteBotApiPhoto, type NormalizedBotApiPhoto } from "./media";
import {
  collectChipRouteTargets,
  composeStoredChatChips,
  isBotApiChipsEmitEnabled,
  isBotApiChipRefreshEmitEnabled,
  resolveApprovedChatChipsSurface,
  type ChatChipsSurfaceResolver,
} from "./chips";
import {
  assertHtmlFullPostHostFitsBeforeReserve,
  assertRichFeaturesAllowed,
  collectRouteTargets,
  composeRichSendMessage,
  composeRichSendPhoto,
  decideBotLinkPreview,
  hasRichFeaturesInMessage,
  hasRichFeaturesInPhoto,
  isBotApiLinkPreviewDefaultEnabled,
  isBotApiRichEmitEnabled,
  isBotApiHtmlFullEmitEnabled,
  resolveDefaultAppLaunchSurface,
  validateRouteTargets,
  type AppLaunchRouteSurface,
} from "./rich";
import { isPanelContextGranted } from "./panel-context";
import { assertMethodResult, keyboardFallback } from "./serialization";
import {
  createBotApiService,
  type BotApiReservation,
  type BotApiService,
  type PreparedBotApiPhoto,
} from "./service";
import { parseBotToken } from "./security";
import { parseIdempotencyKey, parseMethodRequest } from "./validation";

type BotApiSendMessageRequest = z.infer<typeof BotApiSendMessageRequestSchema>;
type BotApiSendPhotoRequest = z.infer<typeof BotApiSendPhotoRequestSchema>;
type BotApiSetChatChipsRequest = z.infer<typeof BotApiSetChatChipsRequestSchema>;
type BotApiFeatureName = z.infer<typeof BotApiFeatureNameSchema>;
type PhotoFetcher = (url: string, ownHostnames: ReadonlySet<string>) => Promise<NormalizedBotApiPhoto>;
type NetworkUrlValidator = (url: string, ownHostnames: ReadonlySet<string>) => Promise<void>;
type AppLaunchSurfaceResolver = (appId: string) => Promise<AppLaunchRouteSurface | null>;

let defaultBotApiService: BotApiService | undefined;
function serviceOrDefault(service?: BotApiService): BotApiService {
  if (service) return service;
  return defaultBotApiService ??= createBotApiService();
}

function ownHostnames(request: Request): ReadonlySet<string> {
  const values = ["api.atumplatform.com", new URL(request.url).hostname, process.env.ATUM_API_HOSTNAME]
    .filter((value): value is string => Boolean(value))
    .map((value) => value.toLowerCase().replace(/\.$/u, ""));
  return new Set(values);
}

function clientIp(request: Request): string | undefined {
  for (const name of ["x-vercel-forwarded-for", "cf-connecting-ip", "x-real-ip"]) {
    const value = request.headers.get(name)?.split(",", 1)[0]?.trim();
    if (value && isIP(value)) return value;
  }
  return undefined;
}

export async function handleBotMethod(
  request: Request,
  tokenValue: string,
  methodName: string,
  suppliedService?: BotApiService,
  fetchPhoto: PhotoFetcher = fetchRemoteBotApiPhoto,
  validateNetworkUrl: NetworkUrlValidator = assertPublicBotApiNetworkUrl,
  resolveLaunchSurface: AppLaunchSurfaceResolver = resolveDefaultAppLaunchSurface,
  resolveChatChipsSurface: ChatChipsSurfaceResolver = resolveApprovedChatChipsSurface,
): Promise<Response> {
  try {
    const service = serviceOrDefault(suppliedService);
    const parsedToken = parseBotToken(tokenValue);
    // Authentication intentionally precedes method/body/chat probing.
    const auth = await service.authenticate(parsedToken, clientIp(request));
    const { method, body } = await parseMethodRequest(request, methodName);

    if (method === "redeemLaunch" || method === "getLinkAttempt" || method === "completeLink" || method === "reportBinding" || method === "authorizeLaunch") {
      return botApiJson(assertMethodResult(method, await botPanelMethod(method, parsedToken, body)));
    }
    if (method === "getMe") return botApiJson(assertMethodResult(method, await service.botUser(auth)));
    if (method === "getCapabilities") {
      const richEnabled = isBotApiRichEmitEnabled();
      let chipsEnabled = false;
      if (isBotApiChipsEmitEnabled()) {
        const surface = await resolveChatChipsSurface(auth.app_id);
        if (surface.status === "unavailable") {
          throw new BotApiHttpError(503, "Service Unavailable: bot API unavailable");
        }
        chipsEnabled = surface.status === "approved";
      }
      const features: BotApiFeatureName[] = [];
      if (richEnabled) features.push("rich");
      if (chipsEnabled) features.push("chat_chips");
      if (isBotApiHtmlFullEmitEnabled()) features.push("html_full");
      if (isBotApiLinkPreviewDefaultEnabled()) features.push("link_preview_default");
      if (chipsEnabled && isBotApiChipRefreshEmitEnabled()
        && (await service.getWebhookInfo(auth)).allowed_updates.some(kind => kind === "chip_refresh")) {
        features.push("chip_refresh");
      }
      if (isPanelContextGranted(auth.app_id)) features.push("panel_context");
      const specLevel = chipsEnabled ? "atum.bot-api/1.3" : richEnabled ? "atum.bot-api/1.2" : "atum.bot-api/1.1";
      return botApiJson(assertMethodResult(method, { spec_level: specLevel, features }));
    }
    if (method === "setWebhook") {
      if (body.url) await validateNetworkUrl(body.url, ownHostnames(request));
      return botApiJson(assertMethodResult(method, await service.setWebhook(auth, body)));
    }
    if (method === "setChatChips") {
      if (!isBotApiChipsEmitEnabled()) {
        throw new BotApiHttpError(400, "Bad Request: unsupported_method: setChatChips");
      }
      const req = body as BotApiSetChatChipsRequest;
      const chipRoutes = collectChipRouteTargets(req.chips);
      const [approvedOutcome, launchOutcome] = await Promise.allSettled([
        resolveChatChipsSurface(auth.app_id),
        chipRoutes.length > 0 ? resolveLaunchSurface(auth.app_id) : Promise.resolve(null),
      ]);
      if (approvedOutcome.status === "rejected") throw approvedOutcome.reason;
      const approved = approvedOutcome.value;
      if (approved.status === "unavailable") {
        throw new BotApiHttpError(503, "Service Unavailable: bot API unavailable");
      }
      if (approved.status !== "approved") {
        throw new BotApiHttpError(403, "Forbidden: chat_chips capability is not approved");
      }
      if (!service.setChatChips) {
        throw new BotApiHttpError(503, "Service Unavailable: bot API unavailable");
      }
      if (chipRoutes.length > 0) {
        if (launchOutcome.status === "rejected") throw launchOutcome.reason;
        const launchSurface = launchOutcome.value;
        if (!launchSurface) throw new BotApiHttpError(503, "Service Unavailable: bot API unavailable");
        validateRouteTargets(chipRoutes, launchSurface);
      }
      const composed = composeStoredChatChips(req.chips, Date.now(), approved.routeIconsById);
      const committed = await service.setChatChips(auth, {
        expectedAppVersionId: approved.appVersionId,
        chatId: req.chat_id,
        chips: composed.chips,
        contentSha256: composed.contentSha256,
        expectedRevision: req.expected_revision ?? null,
        expectedBindingRevision: req.expected_binding_revision ?? null,
        expiresAt: composed.maxExpiresAtIso,
      });
      return botApiJson(assertMethodResult(method, committed));
    }
    if (method === "deleteWebhook") {
      const result = await service.setWebhook(auth, {
        url: "",
        allowed_updates: ["message"],
        drop_pending_updates: body.drop_pending_updates,
        max_connections: 8,
      });
      return botApiJson(assertMethodResult(method, result));
    }
    if (method === "getWebhookInfo") {
      return botApiJson(assertMethodResult(method, await service.getWebhookInfo(auth)));
    }
    if (method === "getFile") {
      return botApiJson(assertMethodResult(method, await service.getFile(auth, body.file_id)));
    }

    const idempotencyKey = parseIdempotencyKey(request);
    const input: Record<string, unknown> = { ...body };
    const richEnabled = isBotApiRichEmitEnabled();
    const htmlFull = isBotApiHtmlFullEmitEnabled();
    const linkPreviewDefault = isBotApiLinkPreviewDefaultEnabled();
    const routeTargets = method === "sendMessage" || method === "sendPhoto"
      ? collectRouteTargets(body as { atum?: BotApiSendMessageRequest["atum"]; reply_markup?: BotApiSendMessageRequest["reply_markup"] })
      : [];
    const hasExplicitPreviewOption = method === "sendMessage"
      && Boolean((body as BotApiSendMessageRequest).link_preview_options)
      && (body as BotApiSendMessageRequest).disable_web_page_preview !== true;
    // With link_preview_default on, options without an explicit `url` ask only
    // for the best-effort default preview: an origin-lookup failure must never
    // fail the send. An explicit `url` keeps the existing fail-loud lookup.
    const previewOptions = (body as BotApiSendMessageRequest).link_preview_options;
    const explicitPreviewUrl = typeof previewOptions === "object" && previewOptions !== null
      && (previewOptions as { url?: unknown }).url !== undefined;
    const previewLookupMayFail = linkPreviewDefault && !explicitPreviewUrl;
    let renderedMessage: ReturnType<typeof formatBotApiText> | undefined;
    let renderedPhotoCaption: ReturnType<typeof formatBotApiText> | undefined;
    let messageLinks: string[] | undefined;
    let wantsDefaultPreview = false;
    const validateAndFormat = () => {
      if (method === "sendMessage") {
        const message = body as BotApiSendMessageRequest;
        assertRichFeaturesAllowed(message, richEnabled);
        renderedMessage = formatBotApiText(message.text, message.parse_mode, { htmlFull });
        if (htmlFull) {
          assertHtmlFullRenderedLimits(renderedMessage, "message");
          assertHtmlFullPostHostFitsBeforeReserve(renderedMessage, message.reply_markup, "message");
        }
        input.text = renderedMessage.body;
        input.rendered = renderedMessage;
        input.fallback_text = keyboardFallback(message.reply_markup);
        if (richEnabled && (hasRichFeaturesInMessage(message) || message.disable_notification === true || message.disable_web_page_preview !== undefined || message.link_preview_options !== undefined || formattedBodyRequiresHtmlFull(renderedMessage.formattedBody))) {
          const composed = composeRichSendMessage({
            rendered: renderedMessage,
            atum: message.atum,
            replyMarkup: message.reply_markup,
            disableNotification: message.disable_notification,
            disableWebPagePreview: message.disable_web_page_preview,
            linkPreviewOptions: message.link_preview_options,
          });
          input.rendered = composed.rendered;
          input.rich_template = composed.richTemplate;
          if (composed.legacyReplyMarkup) input.reply_markup = composed.legacyReplyMarkup;
          else delete input.reply_markup;
        }
        if (linkPreviewDefault) {
          // Origin-blind pre-check only: the decision that is stored is made
          // after preflight, once the app's own web origins are known.
          messageLinks = collectBotApiMessageLinks(renderedMessage);
          wantsDefaultPreview = decideBotLinkPreview({
            disableWebPagePreview: message.disable_web_page_preview,
            linkPreviewOptions: message.link_preview_options,
            messageLinks,
          }).mode === "url";
        }
      } else if (method === "sendPhoto") {
        const photo = body as BotApiSendPhotoRequest;
        assertRichFeaturesAllowed(photo, richEnabled);
        if (photo.caption) {
          renderedPhotoCaption = formatBotApiText(photo.caption, photo.parse_mode, { htmlFull });
          if (htmlFull) {
            assertHtmlFullRenderedLimits(renderedPhotoCaption, "caption");
            assertHtmlFullPostHostFitsBeforeReserve(renderedPhotoCaption, photo.reply_markup, "caption");
          }
          input.caption = renderedPhotoCaption.body;
          input.rendered_caption = renderedPhotoCaption;
        }
        input.fallback_text = keyboardFallback(photo.reply_markup);
        if (richEnabled && (hasRichFeaturesInPhoto(photo) || photo.disable_notification === true || formattedBodyRequiresHtmlFull(renderedPhotoCaption?.formattedBody))) {
          const composed = composeRichSendPhoto({
            renderedCaption: renderedPhotoCaption,
            atum: photo.atum,
            replyMarkup: photo.reply_markup,
            disableNotification: photo.disable_notification,
          });
          input.rich_template = composed.richTemplate;
          if (composed.legacyReplyMarkup) input.reply_markup = composed.legacyReplyMarkup;
          else delete input.reply_markup;
        }
      }
    };
    const preflight = await service.preflightSend(
      auth,
      method,
      body.chat_id,
      idempotencyKey,
      body,
      validateAndFormat,
    );
    if (preflight.duplicate) return botApiJson(assertMethodResult(method, preflight.duplicate.result));
    if (richEnabled && (routeTargets.length > 0 || hasExplicitPreviewOption || wantsDefaultPreview)) {
      // A default (Telegram first-link) preview is best-effort: if the app's own
      // origins cannot be resolved the preview is simply off, never a 503.
      const surface = await resolveLaunchSurface(auth.app_id).catch((error: unknown) => {
        if (routeTargets.length > 0 || (hasExplicitPreviewOption && !previewLookupMayFail)) throw error;
        return null;
      });
      if (routeTargets.length > 0) {
        if (!surface) throw new BotApiHttpError(503, "Service Unavailable: bot API unavailable");
        validateRouteTargets(routeTargets, surface);
      }
      if (method === "sendMessage" && (hasExplicitPreviewOption || wantsDefaultPreview) && renderedMessage) {
        const message = body as BotApiSendMessageRequest;
        // Fail closed: if no trusted web origins could be verified, disable preview.
        const hasVerifiedOrigins = Boolean(surface && surface.allowedWebOrigins.size > 0);
        const composedBefore = input.rich_template !== undefined;
        const rendered = renderedMessage;
        const compose = (links: string[] | undefined) => composeRichSendMessage({
          rendered,
          atum: message.atum,
          replyMarkup: message.reply_markup,
          disableNotification: message.disable_notification,
          disableWebPagePreview: hasVerifiedOrigins ? message.disable_web_page_preview : true,
          linkPreviewOptions: hasVerifiedOrigins ? message.link_preview_options : undefined,
          ownWebOrigins: surface?.allowedWebOrigins,
          ...(links ? { messageLinks: links } : {}),
        });
        // A message that needed the rich block only for a default preview keeps
        // its exact non-rich shape when no link is eligible, or when the added
        // rich block would push it past the content bound (preview dropped, the
        // send itself never newly fails).
        const links = hasVerifiedOrigins ? messageLinks : undefined;
        let recomposed: ReturnType<typeof composeRichSendMessage> | undefined;
        try { recomposed = compose(links); } catch (error) {
          // Size refusals arrive as BotApiHttpError (composition bounds) or
          // ZodError (template schema); either way an optional preview is dropped.
          if (!(error instanceof BotApiHttpError || error instanceof ZodError)) throw error;
          if (composedBefore) recomposed = compose(undefined);
        }
        if (recomposed && (composedBefore || recomposed.richTemplate.link_preview?.mode === "url")) {
          input.rendered = recomposed.rendered;
          input.rich_template = recomposed.richTemplate;
          if (!composedBefore) {
            if (recomposed.legacyReplyMarkup) input.reply_markup = recomposed.legacyReplyMarkup;
            else delete input.reply_markup;
          }
        }
      }
    }
    let preparedPhoto: PreparedBotApiPhoto | undefined;
    if (method === "sendPhoto") {
      const photo = body as BotApiSendPhotoRequest;
      // The remote resource is resolved, pinned, downloaded, decoded,
      // normalized and stripped before either media registration or reserve.
      const normalized = await fetchPhoto(photo.photo, ownHostnames(request));
      preparedPhoto = await service.preparePhoto(auth, photo.chat_id, normalized);
      delete input.photo;
      input.photo_sizes = [preparedPhoto.descriptor];
    }
    let reservation: BotApiReservation;
    try {
      reservation = await service.reserve(auth, method, input, idempotencyKey, body, preflight);
    } catch (error) {
      // A typed SQL refusal proves its transaction rolled back. Network errors,
      // lost responses and malformed replies are ambiguous and may follow a
      // successful commit, so their uploaded bytes must remain reconcilable by
      // the stable idempotency key (or eventually by the orphan sweeper).
      if (preparedPhoto && error instanceof BotApiRpcRefusalError) {
        await service.discardPhoto(preparedPhoto).catch(() => undefined);
      }
      throw error;
    }
    if (preparedPhoto && reservation.discardPreparedPhoto) {
      await service.discardPhoto(preparedPhoto).catch(() => undefined);
    }
    return botApiJson(assertMethodResult(method, reservation.result));
  } catch (error) { return botApiFailure(error); }
}

function filePath(pathParts: readonly string[]): string {
  const path = pathParts.join("/");
  if (!/^media\/[A-Za-z0-9/_.-]{1,384}$/u.test(path) || path.includes("//")
    || path.split("/").some((part) => part === "." || part === "..")) {
    throw new BotApiHttpError(404, "Not Found");
  }
  return path;
}

function fileRedirect(signedUrl: string): Response {
  return new Response(null, { status: 302, headers: {
    ...PRIVATE_NO_STORE_HEADERS,
    location: signedUrl,
  } });
}

export async function handleBotFile(
  request: Request,
  tokenValue: string,
  pathParts: readonly string[],
  suppliedService?: BotApiService,
): Promise<Response> {
  try {
    if (request.method !== "GET") throw new BotApiHttpError(405, "Method Not Allowed");
    const service = serviceOrDefault(suppliedService);
    const auth = await service.authenticate(parseBotToken(tokenValue), clientIp(request));
    const path = filePath(pathParts);
    if (!path.startsWith(`media/${auth.app_id}/`)) throw new BotApiHttpError(404, "Not Found");
    return fileRedirect(await service.signedPhotoUrl(path, auth.app_id));
  } catch (error) { return botApiFailure(error); }
}

export async function handleBotCapabilityFile(
  request: Request,
  pathParts: readonly string[],
  suppliedService?: BotApiService,
): Promise<Response> {
  try {
    if (request.method !== "GET") throw new BotApiHttpError(405, "Method Not Allowed");
    const service = serviceOrDefault(suppliedService);
    return fileRedirect(await service.signedPhotoUrl(filePath(pathParts)));
  } catch (error) { return botApiFailure(error); }
}

async function requestJson(request: Request): Promise<unknown> {
  if (request.headers.get("content-type")?.split(";", 1)[0]?.trim() !== "application/json") {
    throw new BotApiHttpError(400, "Bad Request");
  }
  try { return await request.json(); } catch { throw new BotApiHttpError(400, "Bad Request"); }
}

async function adminUser(): Promise<string> {
  const auth = await createClient();
  const { data } = auth ? await auth.auth.getUser() : { data: { user: null } };
  if (!data.user) throw new BotApiHttpError(401, "Unauthorized");
  if (!isAdminUser(data.user.id)) throw new BotApiHttpError(404, "Not Found");
  return data.user.id;
}

function credential(): { keyId: string; token: string; digest: string } {
  const keyId = randomBytes(6).toString("hex");
  const token = `atum_${keyId}_${randomBytes(32).toString("base64url")}`;
  return { keyId, token, digest: createHash("sha256").update(token).digest("hex") };
}

export async function handleAdminTokens(request: Request, suppliedService?: BotApiService): Promise<Response> {
  try {
    await adminUser();
    const service = serviceOrDefault(suppliedService);
    if (request.method === "POST") {
      const parsed = BotApiAdminIssueTokenSchema.safeParse(await requestJson(request));
      if (!parsed.success) throw new BotApiHttpError(400, "Bad Request");
      const created = credential();
      await service.issueToken({
        appId: parsed.data.app_id,
        expiresAt: parsed.data.expires_at,
        keyId: created.keyId,
        digest: created.digest,
      });
      return botApiJson({ token: created.token, key_id: created.keyId }, 201);
    }
    if (request.method === "PATCH") {
      const parsed = BotApiAdminRotateTokenSchema.safeParse(await requestJson(request));
      if (!parsed.success || !/^[A-Za-z0-9]{12}$/u.test(parsed.data.predecessor_key_id)) {
        throw new BotApiHttpError(400, "Bad Request");
      }
      const created = credential();
      const revokeAt = parsed.data.overlap_seconds === 0
        ? null
        : new Date(Date.now() + parsed.data.overlap_seconds * 1000).toISOString();
      await service.rotateToken({
        appId: parsed.data.app_id,
        predecessorKeyId: parsed.data.predecessor_key_id,
        keyId: created.keyId,
        digest: created.digest,
        expiresAt: null,
        revokePredecessorAt: revokeAt,
      });
      return botApiJson({ token: created.token, key_id: created.keyId }, 201);
    }
    if (request.method === "DELETE") {
      const parsed = BotApiAdminRevokeTokenSchema.safeParse(await requestJson(request));
      if (!parsed.success) throw new BotApiHttpError(400, "Bad Request");
      return botApiJson(await service.revokeToken(parsed.data.app_id, parsed.data.key_id));
    }
    throw new BotApiHttpError(405, "Method Not Allowed");
  } catch (error) { return botApiFailure(error); }
}

export async function handleAdminHealth(request: Request, suppliedService?: BotApiService): Promise<Response> {
  try {
    if (request.method !== "GET") throw new BotApiHttpError(405, "Method Not Allowed");
    await adminUser();
    const appId = new URL(request.url).searchParams.get("app_id");
    if (!appId || !UUID_V15_RE.test(appId)) {
      throw new BotApiHttpError(400, "Bad Request");
    }
    const summary = BotApiHealthSummarySchema.safeParse(await serviceOrDefault(suppliedService).healthSummary(appId));
    if (!summary.success) throw new BotApiHttpError(503, "Service Unavailable: bot API unavailable");
    return botApiJson(summary.data);
  } catch (error) { return botApiFailure(error); }
}

export async function handleAdminEndpointAction(
  request: Request,
  action: "pause" | "resume",
  suppliedService?: BotApiService,
): Promise<Response> {
  try {
    if (request.method !== "POST") throw new BotApiHttpError(405, "Method Not Allowed");
    await adminUser();
    const parsed = BotApiAdminPauseSchema.safeParse(await requestJson(request));
    if (!parsed.success) throw new BotApiHttpError(400, "Bad Request");
    const service = serviceOrDefault(suppliedService);
    const result = action === "pause"
      ? await service.pauseEndpoint(parsed.data.app_id, parsed.data.reason)
      : await service.resumeEndpoint(parsed.data.app_id, parsed.data.reason);
    return botApiJson(result);
  } catch (error) { return botApiFailure(error); }
}

export async function handleAdminDeliveryAction(
  request: Request,
  action: "drop" | "replay",
  suppliedService?: BotApiService,
): Promise<Response> {
  try {
    if (request.method !== "POST") throw new BotApiHttpError(405, "Method Not Allowed");
    await adminUser();
    const parsed = BotApiAdminDeliveryActionSchema.safeParse(await requestJson(request));
    if (!parsed.success) throw new BotApiHttpError(400, "Bad Request");
    const service = serviceOrDefault(suppliedService);
    const result = action === "drop"
      ? await service.dropDelivery(parsed.data.app_id, parsed.data.delivery_id, parsed.data.reason)
      : await service.replayDelivery(parsed.data.app_id, parsed.data.delivery_id, parsed.data.reason);
    return botApiJson(result);
  } catch (error) { return botApiFailure(error); }
}
