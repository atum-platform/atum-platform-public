import "server-only";
import { z } from "zod";
import {
  APP_BOT_CHAT_CHIPS_PROFILE,
  AppBotChatChipsDismissRequestSchema,
  AppBotChatChipsDismissResponseSchema,
  AppBotChatChipsResponseSchema,
  AppBotChatChipsStoredReadSchema,
  AppBotConsentRequestSchema,
  AppSlugSchema,
  AppBotSchema,
  filterEffectiveChatChips,
  type AppBot,
} from "@atum/protocol";
import {
  isBotApiChipsEmitEnabled,
  isBotApiChipRefreshEmitEnabled,
  resolveApprovedChatChipsSurface,
  type ChatChipsSurfaceResolver,
} from "../bot-api/chips";
import type { DomainIdentity, MatrixNativeTransport, Rpc } from "../matrix-authority";
import { MatrixAuthorityError } from "../matrix-authority";
import { AppIntakeError, DIRECT_INTAKE_UPGRADE, readAppIntake, requireLegacyAppIntake, submitAppIntake } from "../app-intake";
import { handleNativeAppIntake, intakeBusyResponse } from "../app-intake-direct";
import { consumeAppSurface } from "../rate-limit";
import { createServiceRoleClient } from "../supabase/service";
import { canonicalRoomId, canonicalRoomStartRequest, canonicalRoomStartResponse } from "../canonical-room.ts";
import { APP_ICON_LOOK_ASSET_PATH_PREFIX } from "../app-registration-projection";
import { AppBotError, botBody, botJson } from "./input";
import { settleAppIdLookup, type AppIdLookup } from "../app-identity-lookup";

export interface AppBotUserResource { kind: "app-bot"; slug: string; action: "status" | "start" | "consent" | "intake" | "intake-setup" | "intake-authority" | "intake-complete" | "outcome" | "chips" | "chips-dismiss" }
export type AppBotsUserDomain = (owner: DomainIdentity, request: Request, resource: AppBotUserResource,
  transport: MatrixNativeTransport) => Promise<Response>;
const PRIVATE_CHIPS_HEADERS = {
  "Cache-Control": "private, no-store",
  "Content-Type": "application/json; charset=utf-8",
  "X-Content-Type-Options": "nosniff",
  "Referrer-Policy": "no-referrer",
} as const;
const chipsJson = (value: unknown, status = 200) =>
  new Response(JSON.stringify(value), { status, headers: PRIVATE_CHIPS_HEADERS });
const PAIRWISE_SUBJECT = /^ps_[A-Za-z0-9_-]{43}$/u;
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/iu;
/**
 * The digest of a content-addressed icon path, `/api/matrix/v1/look-assets/<sha256>`
 * exactly, else null. The same path is a registration's `avatarSrc` and a bot's `avatar_path`.
 */
export function lookAssetPathDigest(path: string | null | undefined): string | null {
  if (!path?.startsWith(APP_ICON_LOOK_ASSET_PATH_PREFIX)) return null;
  const digest = path.slice(APP_ICON_LOOK_ASSET_PATH_PREFIX.length);
  return /^[a-f0-9]{64}$/u.test(digest) ? digest : null;
}
/**
 * Where this request's client must fetch the avatar. `app_bot_status` returns the
 * bare path; `app_bot_catalog` prefixes the fixed production origin (0629:169).
 * A bundled `/specialists/` path and a content-addressed look-asset path are both
 * rebuilt on the request's public origin, because the bot runtime and the desktop
 * accept an avatar only from their own platform origin. In production the result
 * is unchanged. An absolute bundled URL from the production catalog stays unchanged.
 */
function avatarUrl(url: string, publicOrigin: string): string {
  const parsed = new URL(url, publicOrigin);
  // Path only: a query, fragment or credential on a content-addressed URL is never forwarded.
  if (lookAssetPathDigest(parsed.pathname) !== null) return new URL(parsed.pathname, publicOrigin).href;
  // The schema checks HTTPS alone. Never pass through a malformed look path or a third-party URL.
  if (!parsed.pathname.startsWith("/specialists/") || parsed.username || parsed.password || parsed.hash
    || (parsed.origin !== new URL(publicOrigin).origin && parsed.origin !== "https://api.atumplatform.com")) {
    throw new MatrixAuthorityError(503);
  }
  return url.startsWith("/specialists/") ? parsed.href : url;
}
export function publishedBot(value: unknown, publicOrigin: string): AppBot | null {
  if (value === null) return null;
  const raw = value as any;
  if (!raw || typeof raw !== "object" || typeof raw.avatar?.url !== "string") throw new MatrixAuthorityError(503);
  let parsed: ReturnType<typeof AppBotSchema.safeParse>;
  try {
    const bot = { ...raw, avatar: { ...raw.avatar, url: avatarUrl(raw.avatar.url, publicOrigin) } };
    parsed = AppBotSchema.safeParse(bot);
  } catch { throw new MatrixAuthorityError(503); }
  if (!parsed.success) throw new MatrixAuthorityError(503);
  return parsed.data;
}
export function appBotsUser(rpc: Rpc, options: { enabled(): boolean;
  /** Typed identity lookup (plan 2.6): `missing` is 404, `unavailable` is 503. */
  appId: AppIdLookup;
  publicOrigin(): string | null;
  verifyStartRoom?: (owner: DomainIdentity, roomId: string, botUserId: string) => Promise<boolean>;
  resolveChatChipsSurface?: ChatChipsSurfaceResolver;
  budget?: (principal: string) => Promise<void> }): AppBotsUserDomain {
  const budget = options.budget ?? (async principal => {
    const service = createServiceRoleClient(); if (!service) throw new MatrixAuthorityError(503);
    const rate = await consumeAppSurface(service, `matrix:${principal}`);
    if (!rate.allowed) throw new MatrixAuthorityError(429, undefined, rate.retryAfterSeconds);
  });
  const handle: AppBotsUserDomain = async (owner, request, resource, transport) => {
    if (!options.enabled()) throw new MatrixAuthorityError(503);
    const requestUrl = new URL(request.url);
    if (resource.action !== "chips" && requestUrl.search) throw new MatrixAuthorityError(400);
    await budget(owner.principal);
    const common = { p_principal: owner.principal, p_slug: resource.slug };
    let result;
    if (resource.action === "start") {
      if (request.method !== "POST") throw new MatrixAuthorityError(400);
      const parsed = canonicalRoomStartRequest(await botBody(request, 4096));
      const args = { ...common, p_request: parsed.requestId, p_room: null };
      const initial = canonicalRoomStartResponse(await rpc("app_bot_start", args));
      if (parsed.roomId === undefined || initial.state === "unavailable") return botJson(initial);
      if (initial.state === "ready" && parsed.roomId === initial.roomId) return botJson(initial);
      if (!options.verifyStartRoom) throw new MatrixAuthorityError(503);
      let replaceRoom: string | null = null;
      if (initial.state === "ready") {
        if (await options.verifyStartRoom(owner, initial.roomId, initial.botUserId)) return botJson(initial);
        replaceRoom = initial.roomId;
      }
      if (!await options.verifyStartRoom(owner, parsed.roomId, initial.botUserId)) throw new MatrixAuthorityError(403);
      const committed = canonicalRoomStartResponse(await rpc("app_bot_start", {
        ...args,
        p_room: parsed.roomId,
        p_replace_room: replaceRoom,
      }));
      if (committed.state !== "ready") throw new MatrixAuthorityError(503);
      return botJson(committed);
    }
    if (resource.action === "intake-setup" || resource.action === "intake-authority" || resource.action === "intake-complete") {
      if (request.method !== (resource.action === "intake-setup" ? "GET" : "POST") || !AppSlugSchema.safeParse(resource.slug).success) throw new MatrixAuthorityError(400);
      return handleNativeAppIntake(owner.principal, request, resource.slug, resource.action, rpc);
    }
    const origin = options.publicOrigin();
    if (!origin) throw new MatrixAuthorityError(503);
    const lookup = await settleAppIdLookup(options.appId, resource.slug);
    if (lookup.status === "unavailable") throw new MatrixAuthorityError(503);
    if (lookup.status === "missing") throw new MatrixAuthorityError(404);
    const appId = lookup.appId;
    if (resource.action === "chips" || resource.action === "chips-dismiss") {
      const resolveChips = options.resolveChatChipsSurface ?? resolveApprovedChatChipsSurface;
      const emptyChips = () => chipsJson({ profile: APP_BOT_CHAT_CHIPS_PROFILE, revision: 0, cleared: false, chips: [] });

      if (resource.action === "chips") {
        if (request.method !== "GET" || !AppSlugSchema.safeParse(resource.slug).success) throw new MatrixAuthorityError(400);
        const roomIds = requestUrl.searchParams.getAll("room_id");
        const extraParams = [...requestUrl.searchParams.keys()].filter((key) => key !== "room_id");
        if (extraParams.length > 0 || roomIds.length !== 1) throw new MatrixAuthorityError(400);
        const roomId = roomIds[0]!;
        if (!roomId.startsWith("!") || roomId.length < 3 || roomId.length > 255 || /[\u0000-\u001f\u007f]/u.test(roomId)) {
          throw new MatrixAuthorityError(400);
        }
        if (!isBotApiChipsEmitEnabled()) return emptyChips();

        const approved = await resolveChips(appId);
        if (approved.status === "unavailable") throw new MatrixAuthorityError(503);
        if (approved.status !== "approved") return emptyChips();

        if (!options.verifyStartRoom) throw new MatrixAuthorityError(503);
        const status = await rpc("app_bot_status", common);
        if (status?.profile !== "atum.app-bot-status/1" || typeof status.bot?.user_id !== "string") {
          throw new MatrixAuthorityError(503);
        }
        const canonical = canonicalRoomId(status.room_id);
        if (canonical !== roomId) return emptyChips();
        if (!await options.verifyStartRoom(owner, roomId, status.bot.user_id)) return emptyChips();

        const raw = await rpc("matrix_app_bot_chat_chips_read", {
          p_principal: owner.principal,
          p_app: appId,
          p_expected_app_version_id: approved.appVersionId,
          p_room_ref: roomId,
          // 0627: only this opt-in read returns the stored input-only `lang`. The
          // legacy 4-argument read strips it, so a rolled-back Shell decodes every row.
          p_include_langs: true,
          ...(isBotApiChipRefreshEmitEnabled() ? { p_request_refresh: true } : {}),
        });
        // Stored chips may carry the input-only `lang` (1.5); the filter strips it.
        const parsed = AppBotChatChipsStoredReadSchema.safeParse(raw);
        if (!parsed.success) throw new MatrixAuthorityError(503);
        const locale = request.headers.get("accept-language")?.toLowerCase().startsWith("en") ? "en" : "vi";
        const reviewedRouteLabels = new Map<string, string>();
        for (const [routeId, labels] of approved.routeLabelsById.entries()) {
          reviewedRouteLabels.set(routeId, labels[locale]);
        }
        const reviewedChipLabels = new Map<string, string>();
        for (const [chipId, labels] of approved.chipLabelsById?.entries() ?? []) {
          reviewedChipLabels.set(chipId, labels[locale]);
        }
        const effectiveChips = filterEffectiveChatChips(parsed.data.chips, {
          nowMs: Date.now(),
          platform: transport === "ios" ? "ios" : "desktop",
          allowedRouteIds: approved.iosNonCommerceRouteIds,
          reviewedRouteLabels,
          reviewedChipLabels,
          chipLabelInstanceRoutes: approved.chipLabelInstanceRoutes,
          reviewedRouteLabelSets: approved.routeLabelsById,
          reviewedChipLabelSets: approved.chipLabelsById,
          locale,
        });
        // Strict-decode clients (iOS 1.0.12-1.0.16) drop a chip with any unknown
        // key: the response is re-checked against the closed `atum.chat-chips/1` shape.
        // The filter already validates every projected label per chip (dropping
        // only a chip with no valid reviewed label), so this backstop never fires
        // for registration data; it guards against a future filter regression.
        const response = AppBotChatChipsResponseSchema.safeParse({ ...parsed.data, chips: effectiveChips });
        if (!response.success) throw new MatrixAuthorityError(503);
        return chipsJson(response.data);
      }

      if (request.method !== "POST" || !AppSlugSchema.safeParse(resource.slug).success) throw new MatrixAuthorityError(400);
      if (!isBotApiChipsEmitEnabled()) throw new MatrixAuthorityError(503);
      const parsedBody = AppBotChatChipsDismissRequestSchema.safeParse(await botBody(request, 4096));
      if (!parsedBody.success) throw new MatrixAuthorityError(400);

      const approved = await resolveChips(appId);
      if (approved.status === "unavailable") throw new MatrixAuthorityError(503);
      if (approved.status !== "approved") throw new MatrixAuthorityError(403);

      if (!options.verifyStartRoom) throw new MatrixAuthorityError(503);
      const status = await rpc("app_bot_status", common);
      if (status?.profile !== "atum.app-bot-status/1" || typeof status.bot?.user_id !== "string") {
        throw new MatrixAuthorityError(503);
      }
      const canonical = canonicalRoomId(status.room_id);
      if (canonical !== parsedBody.data.room_id) throw new MatrixAuthorityError(403);
      if (!await options.verifyStartRoom(owner, parsedBody.data.room_id, status.bot.user_id)) {
        throw new MatrixAuthorityError(403);
      }

      const raw = await rpc("matrix_app_bot_chat_chips_dismiss", {
        p_principal: owner.principal,
        p_app: appId,
        p_expected_app_version_id: approved.appVersionId,
        p_room_ref: parsedBody.data.room_id,
        p_instance_id: parsedBody.data.instance_id,
        p_expected_revision: parsedBody.data.expected_revision,
      });
      if (raw && typeof raw === "object" && (raw as { conflict?: unknown }).conflict === true) {
        const rev = (raw as { revision?: unknown }).revision;
        return chipsJson({ error: "revision_mismatch", revision: typeof rev === "number" ? rev : 0 }, 409);
      }
      const parsed = AppBotChatChipsDismissResponseSchema.safeParse(raw);
      if (!parsed.success) throw new MatrixAuthorityError(503);
      return chipsJson(parsed.data);
    }
    if (resource.action === "status") {
      if (request.method !== "GET") throw new MatrixAuthorityError(400);
      result = await rpc("app_bot_status", common);
    } else if (resource.action === "consent") {
      if (request.method === "DELETE") {
        if ((await request.text()) !== "") throw new MatrixAuthorityError(400);
        await rpc("app_bot_consent_revoke", common);
        result = await rpc("app_bot_status", common);
      } else {
        if (request.method !== "POST") throw new MatrixAuthorityError(400);
        const parsed = AppBotConsentRequestSchema.safeParse(await botBody(request, 16384));
        if (!parsed.success) throw new MatrixAuthorityError(400);
        result = await rpc("app_bot_consent", { ...common, p_version: parsed.data.disclosure_version,
          p_locale: parsed.data.locale, p_accepted_via: transport });
      }
    } else if (resource.action === "intake") {
      if (request.method !== "GET" && request.method !== "POST") throw new MatrixAuthorityError(400);
      try {
        const fields = await requireLegacyAppIntake(resource.slug);
        const status = await rpc("app_bot_status", common);
        if (status?.profile !== "atum.app-bot-status/1" || !status.bot
          || status.consent?.state !== "accepted" || status.link?.state !== "linked"
          || status.link?.ready !== true || status.link?.available !== true) throw new MatrixAuthorityError(403);
        const link = await rpc("matrix_app_connection_state", {
          target_principal: owner.principal,
          target_app_id: appId,
        });
        if (link?.state !== "linked" || link.available !== true || link.readiness !== "ready"
          || !PAIRWISE_SUBJECT.test(link.pairwise_subject ?? "")
          || !UUID.test(link.installation_id ?? "")
          || !Number.isSafeInteger(link.link_epoch) || link.link_epoch < 1) throw new MatrixAuthorityError(403);
        const language = status.consent.locale === "en" ? "en" : "vi";
        return botJson(request.method === "GET"
          ? await readAppIntake(resource.slug, link.pairwise_subject, language, fields)
          : await submitAppIntake(resource.slug, link.pairwise_subject, language, await botBody(request, 16384), fields));
      } catch (error) {
        if (!(error instanceof AppIntakeError)) throw error;
        if (error.status === 400) return botJson({ error: "invalid_request", ...(error.field ? { field: error.field } : {}) }, 400);
        if (error.status === 404) return botJson({ error: "not_found" }, 404);
        if (error.status === 409) return botJson(DIRECT_INTAKE_UPGRADE, 409);
        return botJson({ error: "unavailable" }, 503);
      }
    } else {
      if (request.method !== "POST") throw new MatrixAuthorityError(400);
      const parsed = z.object({ room_id: z.string().min(3).max(1024).startsWith("!"),
        event_id: z.string().min(2).max(1024).startsWith("$") }).strict().safeParse(await botBody(request, 16384));
      if (!parsed.success) throw new MatrixAuthorityError(400);
      result = await rpc("app_bot_turn_outcome", { ...common, p_room: parsed.data.room_id, p_event: parsed.data.event_id });
      return botJson(result);
    }
    if (result?.profile !== "atum.app-bot-status/1") throw new MatrixAuthorityError(503);
    // Contract 5: the canonical room is required, explicit null or a full
    // server-qualified room ID. A missing or malformed value is incompatible.
    return botJson({ ...result, room_id: canonicalRoomId(result.room_id), bot: publishedBot(result.bot, origin) });
  };
  return async (owner, request, resource, transport) => {
    try { return await handle(owner, request, resource, transport); }
    catch (error) {
      if (error instanceof AppBotError && error.code === "app_intake_busy") return intakeBusyResponse();
      if (error instanceof AppBotError) throw new MatrixAuthorityError(
        [400, 401, 403, 404, 409, 429].includes(error.status) ? error.status as 400 | 401 | 403 | 404 | 409 | 429 : 503);
      throw error;
    }
  };
}
