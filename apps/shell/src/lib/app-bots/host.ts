import "server-only";
import { createHash, randomBytes } from "node:crypto";
import {
  BOT_API_INGRESS_UPLOAD_TTL_SECONDS,
  BOT_API_SIGNED_MEDIA_URL_TTL_SECONDS,
  BotApiHostIngressAdmitRequestSchema,
  BotApiHostIngressPhotoUploadRequestSchema,
  BotApiHostIngressPhotoUploadResponseSchema,
  BotApiHostOutboundClaimRequestSchema,
  BotApiHostOutboundCompleteRequestSchema,
  BotApiHostOutboundPhotoSchema,
  BotApiHostWebhookClaimRequestSchema,
  BotApiHostWebhookCompleteRequestSchema,
  BotApiIngressAdmitResponseSchema,
  BotApiOutboundClaimResponseSchema,
  BotApiOutboundPhotoInputSchema,
  BotApiOutboundPublishResponseSchema,
  BotApiWebhookClaimResponseSchema,
  BotApiWebhookCompleteResponseSchema,
  PANEL_CONTEXT_NEGOTIATION_HEADER,
  PANEL_CONTEXT_PROFILE,
} from "@atum/protocol/bot-api";
import { z } from "zod";
import type { MasAuthority, MatrixAuthorityConfig, Rpc } from "../matrix-authority";
import { AppBotError, BOT_HEADERS, BotUuid, botBody, botCredentials, botJson, parseBotTurn } from "./input";
import { botFailure } from "./errors";
import { dispatchBotTurn, type BotDispatchOptions, type BotTerminal } from "./dispatch";
import {
  BOT_OUTCOME_ACTION_KIND_SET,
  BOT_OUTCOME_CODE_SET,
  botAction,
  legacyBotPolicy,
  type BotOutcomeActionKind,
  type BotOutcomeCode,
  type BotPolicy,
} from "./outcomes";
import { defaultBotApiObjectStore, type BotApiObjectStore } from "../bot-api/service";
import { BotApiHttpError } from "../bot-api/errors";
import { hydrateClaimedMatrixContent } from "../bot-api/rich";
import { admitPanelContext, detachPanelContext, type PanelContextSurfaceResolver } from "../bot-api/panel-context";
import { resolvePanelContextSurface } from "../app-manifest";
import { createServiceRoleClient } from "../supabase/service";

import { authorizeAppOnboardingFirstValue, prepareAppOnboardingFirstValue, type FirstValueOptions } from "../app-onboarding-first-value";

const instance = z.object({ instance: BotUuid });
const generation = z.number().int().positive().max(2147483647);
const key = z.string().regex(/^[A-Za-z0-9+/]{43}$/u);
const undeliverable = z.enum(["not_in_room", "forbidden", "too_large", "encryption_failed", "sender_left",
  "privacy_changed", "readback_incomplete", "generation_lost", "replay_mismatch", "replay_unavailable"]);
function parse<T>(schema: z.ZodType<T>, value: unknown): T {
  const result = schema.safeParse(value);
  if (!result.success) throw new AppBotError(400, "invalid_request");
  return result.data;
}
function milliseconds(value: unknown): number {
  const result = typeof value === "number" ? value : typeof value === "string" ? Date.parse(value) : NaN;
  if (!Number.isFinite(result)) throw new AppBotError(503, "unavailable");
  return result;
}
/** Select fields explicitly: the service RPC carries MAS custody which must never reach a host.
 * `group_member`, `notice_code_set`, `transport_mode`, `bot_id`, `retrieval_enabled` and
 * `guest_enabled` pass through exactly as SQL
 * returned them, never defaulted: the runtime refuses or keeps its last validated row on a damaged
 * one (plan section 4.2), and before 0629 the two declared keys are simply absent. */
export function hostBotCatalog(value: any, origin: string) {
  if (value?.profile !== "atum.app-bots-host/1" || !Array.isArray(value.bots)) throw new AppBotError(503, "unavailable");
  return { profile: value.profile, bots: value.bots.map((bot: any) => ({
    slug: bot.slug, app_id: bot.app_id, user_id: bot.user_id, display_name: bot.display_name,
    transport_mode: bot.transport_mode, bot_id: bot.bot_id,
    group_member: bot.group_member, notice_code_set: bot.notice_code_set,
    avatar: { url: new URL(bot.avatar.url, origin).href, sha256: bot.avatar.sha256 },
    device_id: bot.device_id, device_generation: bot.device_generation, device_published: bot.device_published,
    state: bot.state, groups_enabled: bot.groups_enabled, retrieval_enabled: bot.retrieval_enabled,
    guest_enabled: bot.guest_enabled,
    direct_profile: bot.direct_profile === "atum.turn-memory/2" ? "atum.turn-memory/2" : "atum.turn-memory/1",
    devices: (bot.devices ?? []).filter((device: any) => device.published_at !== null).map((device: any) => ({
      generation: device.generation, device_id: device.device_id, ed25519: device.ed25519,
      curve25519: device.curve25519, published_at: milliseconds(device.published_at),
      retired_at: device.retired_at === null ? null : milliseconds(device.retired_at),
    })),
    limits: { direct_text: 20000, group_text: 4000, quote_text: 4000, joins_per_inviter_per_day: 20, rooms: 5000, targets: 8 },
    timeouts_ms: { direct: 300000, group: 120000 },
  })) };
}
export interface BotHostOptions extends BotDispatchOptions {
  fetchPlan?: FirstValueOptions["fetchPlan"];
  enabled(): boolean;
  publicOrigin(): string | null;
  conversationKey(): Uint8Array | null;
  botApiObjects?: BotApiObjectStore;
  /** The pages a granted app's panel context may name; defaults to its verified registration. */
  panelContextSurface?: PanelContextSurfaceResolver;
}
const defaultPanelContextSurface: PanelContextSurfaceResolver = async (slug, appId) => {
  const service = createServiceRoleClient();
  return service ? resolvePanelContextSurface(slug, appId, service) : null;
};

export interface BotApiAppBinding { appId: string; botId: string; mode: "legacy_turn" | "bot_api" }
interface CachedHostBots { value: unknown; expiresAt: number }

const HOST_BOTS_CACHE_TTL_MS = 30_000;
const BOT_SLUG_RE = /^[a-z][a-z0-9_-]{0,63}$/u;
// Only the proven pre-execution refusals in app-bots v1 §5.6c permit a new execution.
const safeRetryCodes = z.array(z.enum(["turn_busy", "busy"])).max(64).readonly();
const BOT_POLICY_KEYS = ["open_shared_memory", "safe_retry_codes", "canonical_retrieval", "outcome_actions"] as const;
const hostBotsCaches = new WeakMap<Rpc, Map<string, CachedHostBots>>();

function findHostBot(value: unknown, slug: string): Record<string, unknown> {
  if (!value || typeof value !== "object" || (value as Record<string, unknown>).profile !== "atum.app-bots-host/1"
    || !Array.isArray((value as Record<string, unknown>).bots)) {
    throw new AppBotError(503, "unavailable");
  }
  if (!BOT_SLUG_RE.test(slug)) throw new AppBotError(404, "unknown_bot");
  const bots = (value as Record<string, unknown>).bots as unknown[];
  const matches = bots.filter(
    (candidate): candidate is Record<string, unknown> =>
      Boolean(candidate) && typeof candidate === "object" && (candidate as Record<string, unknown>).slug === slug,
  );
  if (matches.length === 0) {
    // A damaged row with no usable slug cannot establish that this bot is absent.
    if (bots.some(row => !row || typeof row !== "object" || !("slug" in row)
      || typeof row.slug !== "string" || !BOT_SLUG_RE.test(row.slug))) throw new AppBotError(503, "unavailable");
    throw new AppBotError(404, "unknown_bot");
  }
  if (matches.length > 1) throw new AppBotError(503, "unavailable");
  const bot = matches[0]!;
  if (!BotUuid.safeParse(bot.app_id).success) throw new AppBotError(503, "unavailable");
  return bot;
}

/**
 * Parses server-owned turn-outcome policy from an `app_bot_host_bots` projection without inspecting
 * Bot API transport fields (`bot_id` / `transport_mode`), so legacy turns with null transport rows
 * resolve cleanly. Falls back to the frozen legacy table only when all four keys are absent.
 */
export function botPolicy(value: unknown, slug: string): BotPolicy {
  return botPolicyBinding(value, slug).policy;
}

function botPolicyBinding(value: unknown, slug: string) {
  const bot = findHostBot(value, slug);
  return { appId: bot.app_id as string, policy: policyForBot(bot, slug) };
}

function policyForBot(bot: Record<string, unknown>, slug: string): BotPolicy {
  const presentCount = BOT_POLICY_KEYS.filter(key => Object.hasOwn(bot, key)).length;
  if (presentCount === 0) return legacyBotPolicy(slug);
  if (presentCount !== BOT_POLICY_KEYS.length) throw new AppBotError(503, "unavailable");
  const openSharedMemory = bot.open_shared_memory;
  const canonicalRetrieval = bot.canonical_retrieval;
  const retryCodes = internal(safeRetryCodes, bot.safe_retry_codes);
  const rawOutcomeActions = bot.outcome_actions;
  if (typeof openSharedMemory !== "boolean" || typeof canonicalRetrieval !== "boolean") {
    throw new AppBotError(503, "unavailable");
  }
  if (rawOutcomeActions === null || typeof rawOutcomeActions !== "object" || Array.isArray(rawOutcomeActions)) {
    throw new AppBotError(503, "unavailable");
  }
  const proto = Object.getPrototypeOf(rawOutcomeActions);
  if (proto !== Object.prototype && proto !== null) throw new AppBotError(503, "unavailable");
  const outcomeActions: Partial<Record<BotOutcomeCode, BotOutcomeActionKind>> = {};
  for (const [code, action] of Object.entries(rawOutcomeActions as Record<string, unknown>)) {
    if (!BOT_OUTCOME_CODE_SET.has(code) || typeof action !== "string" || !BOT_OUTCOME_ACTION_KIND_SET.has(action)) {
      throw new AppBotError(503, "unavailable");
    }
    outcomeActions[code as BotOutcomeCode] = action as BotOutcomeActionKind;
  }
  return Object.freeze({
    open_shared_memory: openSharedMemory,
    safe_retry_codes: retryCodes,
    canonical_retrieval: canonicalRetrieval,
    outcome_actions: Object.freeze(outcomeActions),
  });
}

export function botApiAppBinding(value: unknown, slug: string): BotApiAppBinding {
  const bot = findHostBot(value, slug);
  if (!BotUuid.safeParse(bot.bot_id).success
    || (bot.transport_mode !== "legacy_turn" && bot.transport_mode !== "bot_api")) {
    throw new AppBotError(503, "unavailable");
  }
  return { appId: bot.app_id as string, botId: bot.bot_id as string, mode: bot.transport_mode };
}

async function readHostBots<T>(
  rpc: Rpc,
  auth: { p_host: string; p_digest: string },
  now: () => number,
  parseEntry: (value: unknown) => T,
): Promise<T> {
  let cache = hostBotsCaches.get(rpc);
  if (!cache) {
    cache = new Map();
    hostBotsCaches.set(rpc, cache);
  }
  const key = `${auth.p_host}:${auth.p_digest}`;
  const started = now();
  for (const [credential, entry] of cache) {
    if (entry.expiresAt <= started) cache.delete(credential);
  }
  const cached = cache.get(key);
  if (cached) {
    // A successful read for one slug or transport says nothing about the others.
    // Recheck a miss or malformed entry once against SQL before returning an error.
    try { return parseEntry(cached.value); }
    catch (error) {
      if (!(error instanceof AppBotError)) throw error;
      cache.delete(key);
    }
  }
  const value = await rpc("app_bot_host_bots", auth);
  const parsed = parseEntry(value);
  const expiresAt = started + HOST_BOTS_CACHE_TTL_MS;
  if (expiresAt > now() && expiresAt > (cache.get(key)?.expiresAt ?? 0)) cache.set(key, { value, expiresAt });
  return parsed;
}

function cachedBotApiAppBinding(
  rpc: Rpc,
  auth: { p_host: string; p_digest: string },
  slug: string,
  now: () => number,
): Promise<BotApiAppBinding> {
  return readHostBots(rpc, auth, now, value => botApiAppBinding(value, slug));
}

function cachedBotPolicy(
  rpc: Rpc,
  auth: { p_host: string; p_digest: string },
  slug: string,
  now: () => number,
): Promise<{ appId: string; policy: BotPolicy }> {
  return readHostBots(rpc, auth, now, value => botPolicyBinding(value, slug));
}

function internal<T>(schema: z.ZodType<T>, value: unknown): T {
  const result = schema.safeParse(value);
  if (!result.success) throw new AppBotError(503, "unavailable");
  return result.data;
}

function photoExtension(mime: "image/jpeg" | "image/png" | "image/webp"): "jpg" | "png" | "webp" {
  return mime === "image/jpeg" ? "jpg" : mime === "image/png" ? "png" : "webp";
}

function photoMime(bytes: Uint8Array): "image/jpeg" | "image/png" | "image/webp" | null {
  if (bytes.byteLength >= 3 && bytes[0] === 0xff && bytes[1] === 0xd8 && bytes[2] === 0xff) return "image/jpeg";
  if (bytes.byteLength >= 8 && bytes[0] === 0x89 && bytes[1] === 0x50 && bytes[2] === 0x4e
    && bytes[3] === 0x47 && bytes[4] === 0x0d && bytes[5] === 0x0a && bytes[6] === 0x1a && bytes[7] === 0x0a) {
    return "image/png";
  }
  if (bytes.byteLength >= 12 && Buffer.from(bytes.subarray(0, 4)).toString("ascii") === "RIFF"
    && Buffer.from(bytes.subarray(8, 12)).toString("ascii") === "WEBP") return "image/webp";
  return null;
}

function ingressPhotoUploadPath(
  appId: string,
  input: z.infer<typeof BotApiHostIngressPhotoUploadRequestSchema>,
  expiresAtSeconds: number,
): string {
  return `bot-api-ingress/${appId}/${expiresAtSeconds}_${input.size}_${input.sha256}_${randomBytes(24).toString("base64url")}.${photoExtension(input.mime)}`;
}

function ingressPhotoGrant(
  appId: string,
  objectRef: string,
  mime: "image/jpeg" | "image/png" | "image/webp",
): { expiresAt: number; size: number; sha256: string } | null {
  const prefix = `bot-api-ingress/${appId}/`;
  if (!objectRef.startsWith(prefix)) return null;
  const match = /^([1-9][0-9]{9})_([1-9][0-9]{0,7})_([a-f0-9]{64})_[A-Za-z0-9_-]{32}\.(jpg|png|webp)$/u
    .exec(objectRef.slice(prefix.length));
  if (!match || match[4] !== photoExtension(mime)) return null;
  const expiresAt = Number(match[1]) * 1000;
  const size = Number(match[2]);
  return Number.isSafeInteger(expiresAt) && Number.isSafeInteger(size)
    ? { expiresAt, size, sha256: match[3]! } : null;
}

async function verifyIngressPhotos(
  appId: string,
  photos: z.infer<typeof BotApiHostIngressAdmitRequestSchema>["photo"],
  store: BotApiObjectStore,
  now: () => number,
) {
  let previousPixels = 0;
  for (const photo of photos ?? []) {
    const grant = ingressPhotoGrant(appId, photo.object_ref, photo.mime);
    const pixels = photo.width * photo.height;
    if (!grant || grant.expiresAt <= now() || grant.size !== photo.size || grant.sha256 !== photo.sha256
      || pixels < previousPixels) {
      throw new AppBotError(400, "invalid_request");
    }
    let object: Awaited<ReturnType<BotApiObjectStore["download"]>>;
    try {
      object = await store.download(photo.object_ref);
    } catch (error) {
      if (error instanceof BotApiHttpError && error.status === 404) throw new AppBotError(400, "invalid_request");
      throw error;
    }
    if (object.contentType !== photo.mime || object.bytes.byteLength !== photo.size
      || createHash("sha256").update(object.bytes).digest("hex") !== photo.sha256
      || photoMime(object.bytes) !== photo.mime) {
      throw new AppBotError(400, "invalid_request");
    }
    previousPixels = pixels;
  }
  return photos ?? [];
}

function renderedRequestBody(request: Record<string, unknown>, method: string): Record<string, unknown> {
  const renderedKey = method === "sendPhoto" ? "rendered_caption" : "rendered";
  const rendered = request[renderedKey];
  const parsed = rendered && typeof rendered === "object" && !Array.isArray(rendered)
    ? rendered as Record<string, unknown> : {};
  const fallback = method === "sendPhoto" ? request.caption ?? "photo" : request.text;
  const body = typeof parsed.body === "string" ? parsed.body : fallback;
  return {
    ...request,
    ...(typeof body === "string" ? { body } : {}),
    ...(typeof parsed.formattedBody === "string" ? { formatted_body: parsed.formattedBody } : {}),
  };
}

class DeterministicOutboundHydrationError extends Error {}

async function bridgeOutboundLease(
  lease: z.infer<typeof BotApiOutboundClaimResponseSchema>[number],
  store: BotApiObjectStore,
) {
  const baseRequest = renderedRequestBody(lease.request, lease.method);
  const matrix = hydrateClaimedMatrixContent({
    bot_id: lease.bot_id,
    method: lease.method,
    message: lease.message,
    request: baseRequest,
  });
  const request = matrix ? { ...baseRequest, matrix } : baseRequest;
  if (lease.method !== "sendPhoto") return { ...lease, request };
  const candidates = Array.isArray(request.photo_sizes) ? request.photo_sizes : [];
  const descriptor = internal(BotApiOutboundPhotoInputSchema, candidates.at(-1));
  const sizes = lease.message?.photo;
  const publicSize = Array.isArray(sizes) ? sizes.at(-1) : undefined;
  if (!publicSize?.file_unique_id) throw new AppBotError(503, "unavailable");
  let object: Awaited<ReturnType<BotApiObjectStore["download"]>>;
  try {
    object = await store.download(descriptor.object_ref);
  } catch (error) {
    if (error instanceof BotApiHttpError && error.status === 404) {
      throw new DeterministicOutboundHydrationError("object_missing");
    }
    throw error;
  }
  if (object.contentType !== descriptor.mime || object.bytes.byteLength !== descriptor.size
    || createHash("sha256").update(object.bytes).digest("hex") !== descriptor.sha256) {
    throw new DeterministicOutboundHydrationError("object_integrity_mismatch");
  }
  const photo = internal(BotApiHostOutboundPhotoSchema, {
    url: await store.signUrl(descriptor.object_ref, BOT_API_SIGNED_MEDIA_URL_TTL_SECONDS),
    mime_type: descriptor.mime,
    file_ref: `mref_${publicSize.file_unique_id.slice(3)}`,
    width: descriptor.width,
    height: descriptor.height,
    sha256: descriptor.sha256,
    size: descriptor.size,
  });
  return { ...lease, request: { ...request, photo } };
}
export function appBotsHost(config: Pick<MatrixAuthorityConfig, "issuer">, mas: MasAuthority, options: BotHostOptions) {
  const rpc = options.rpc;
  const now = options.now ?? Date.now;
  return async (request: Request, path: readonly string[]): Promise<Response> => {
    try {
      if (!options.enabled()) throw new AppBotError(503, "unavailable");
      const credential = botCredentials(request);
      const auth = { p_host: credential.host, p_digest: credential.digest };
      const url = new URL(request.url);
      if (path.length === 1 && path[0] === "bots" && request.method === "GET") {
        if (url.search || !options.publicOrigin()) throw new AppBotError(400, "invalid_request");
        const response = botJson(hostBotCatalog(await rpc("app_bot_host_bots", auth), options.publicOrigin()!));
        // Parser support only (spec/bot-api/v1.7): this Shell accepts `draft.panel_context`. It names no
        // app and grants nothing; a host that does not see it leaves the field out.
        response.headers.set(PANEL_CONTEXT_NEGOTIATION_HEADER, PANEL_CONTEXT_PROFILE);
        return response;
      }
      if (path[0] !== "bots" || !BOT_SLUG_RE.test(path[1] ?? "")) {
        throw new AppBotError(404, "unknown_bot");
      }
      const slug = path[1]!;
      const scoped = { ...auth, p_slug: slug };
      if (path.length === 5 && path[2] === "bot-api") {
        if (request.method !== "POST" || url.search) throw new AppBotError(400, "invalid_request");
        const binding = await cachedBotApiAppBinding(rpc, auth, slug, now);
        if (binding.mode !== "bot_api") throw new AppBotError(409, "bot_api_not_active");
        const route = `${path[3]}/${path[4]}`;
        const body = await botBody(request, route.startsWith("ingress/") ? 64 * 1024 : 128 * 1024,
          route.startsWith("ingress/") ? { status: 413, code: "request_too_large" } : undefined);
        const store = options.botApiObjects ?? defaultBotApiObjectStore;
        if (route === "ingress/photo-upload") {
          const input = parse(BotApiHostIngressPhotoUploadRequestSchema, body);
          const expiresAtSeconds = Math.floor(now() / 1000) + BOT_API_INGRESS_UPLOAD_TTL_SECONDS;
          const objectRef = ingressPhotoUploadPath(binding.appId, input, expiresAtSeconds);
          return botJson(internal(BotApiHostIngressPhotoUploadResponseSchema, {
            upload_url: await store.signUploadUrl(objectRef),
            object_ref: objectRef,
            expires_at: new Date(expiresAtSeconds * 1000).toISOString(),
          }));
        }
        if (route === "ingress/admit") {
          const detached = detachPanelContext(body);
          const input = parse(BotApiHostIngressAdmitRequestSchema, detached.body);
          if ((input.draft.kind === "photo") !== Boolean(input.photo?.length)) {
            throw new AppBotError(400, "invalid_request");
          }
          // Optional and bounded: runs beside the photo check and can only remove itself.
          const panelContext = admitPanelContext({
            context: detached.context, slug, binding, request: input,
            resolve: options.panelContextSurface ?? defaultPanelContextSurface,
          });
          let verified: NonNullable<typeof input.photo> = [];
          try {
            verified = await verifyIngressPhotos(binding.appId, input.photo, store, now);
          } catch (error) {
            if (error instanceof AppBotError && error.status === 400) {
              const owned = (input.photo ?? []).filter(photo =>
                ingressPhotoGrant(binding.appId, photo.object_ref, photo.mime) !== null);
              await Promise.allSettled(owned.map(photo => store.delete(photo.object_ref)));
            }
            throw error;
          }
          const context = await panelContext;
          // Once SQL is called, an ambiguous transport failure keeps the uploaded
          // object: deleting it could break a committed admission.
          let admitted: z.infer<typeof BotApiIngressAdmitResponseSchema>;
          try {
            admitted = internal(BotApiIngressAdmitResponseSchema, await rpc("bot_api_ingress_admit", {
              p_app: binding.appId,
              p_source_transport: "client_sync",
              p_room_ref: input.room_ref,
              p_event_ref: input.event_ref,
              p_source_kind: input.source_kind,
              p_admitted_room_ref: input.admitted_room_ref,
              p_draft: { ...input.draft, ...(verified.length ? { photo: verified } : {}),
                ...(context ? { panel_context: context } : {}) },
            }));
          } catch (error) {
            if (error instanceof AppBotError && [400, 403, 409].includes(error.status)) {
              await Promise.allSettled(verified.map(photo => store.delete(photo.object_ref)));
            }
            throw error;
          }
          const updateId = admitted.update?.update_id;
          if (admitted.mode !== "bot_api" || !Number.isSafeInteger(updateId) || Number(updateId) < 1) {
            throw new AppBotError(503, "unavailable");
          }
          return botJson({ duplicate: admitted.duplicate, update_id: updateId });
        }
        if (route === "ingress/eligibility") {
          // Read-only: the same SQL predicate admission uses (0629). The controller sends a
          // media-rejection notice only on an explicit true; before 0629 this answers 503.
          const input = parse(z.object({ sender_principal_ref: z.string().min(1).max(1024) }).strict(), body);
          const eligible = await rpc("bot_api_sender_eligible", {
            p_app: binding.appId, p_sender_principal_ref: input.sender_principal_ref,
          });
          if (typeof eligible !== "boolean") throw new AppBotError(503, "unavailable");
          return botJson({ eligible });
        }
        if (route === "webhook/claim") {
          const input = parse(BotApiHostWebhookClaimRequestSchema, body);
          return botJson(internal(BotApiWebhookClaimResponseSchema, await rpc("bot_api_webhook_claim", {
            p_app: binding.appId, p_lease_owner: input.owner, p_limit: input.limit,
          })));
        }
        if (route === "webhook/complete") {
          const input = parse(BotApiHostWebhookCompleteRequestSchema, body);
          return botJson(internal(BotApiWebhookCompleteResponseSchema, await rpc("bot_api_webhook_complete", {
            p_app: binding.appId, p_delivery: input.delivery_id, p_lease_owner: input.lease_owner,
            p_lease_fence: input.lease_fence, p_config_epoch: input.config_epoch, p_outcome: input.outcome,
            p_retry_at: input.retry_at ?? null, p_reason: input.reason ?? null, p_http_status: input.http_status ?? null,
          })));
        }
        if (route === "outbound/claim") {
          const input = parse(BotApiHostOutboundClaimRequestSchema, body);
          const leases = internal(BotApiOutboundClaimResponseSchema, await rpc("bot_api_outbound_claim", {
            p_app: binding.appId, p_owner: input.owner, p_limit: input.limit,
          }));
          const bridged = await Promise.all(leases.map(async (lease) => {
            try {
              return await bridgeOutboundLease(lease, store);
            } catch (error) {
              if (!(error instanceof DeterministicOutboundHydrationError)) throw error;
              internal(BotApiOutboundPublishResponseSchema, await rpc("bot_api_outbound_publish", {
                p_app: binding.appId, p_bot_id: lease.bot_id, p_outbound: lease.outbound_id,
                p_owner: lease.lease_owner, p_fence: lease.lease_fence, p_outcome: "failed",
                p_matrix_event_ref: null,
              }));
              return null;
            }
          }));
          return botJson(bridged.filter(lease => lease !== null));
        }
        if (route === "outbound/complete") {
          const input = parse(BotApiHostOutboundCompleteRequestSchema, body);
          if (input.bot_id !== binding.botId) throw new AppBotError(400, "invalid_request");
          return botJson(internal(BotApiOutboundPublishResponseSchema, await rpc("bot_api_outbound_publish", {
            p_app: binding.appId, p_bot_id: binding.botId, p_outbound: input.outbound_id,
            p_owner: input.lease_owner, p_fence: input.lease_fence, p_outcome: input.outcome,
            p_matrix_event_ref: input.matrix_event_ref ?? null,
          })));
        }
        throw new AppBotError(404, "unknown_bot");
      }
      if (path.length === 4 && path[2] === "turns" && path[3] === "unpublished" && request.method === "GET") {
        if ([...url.searchParams.keys()].some(name => !["instance", "since", "cursor"].includes(name))
          || [...url.searchParams.keys()].some(name => url.searchParams.getAll(name).length !== 1)) throw new AppBotError(400, "invalid_request");
        const instanceId = parse(BotUuid, url.searchParams.get("instance"));
        const since = url.searchParams.get("since");
        if (!since || !/^\d{1,16}$/u.test(since) || Number(since) > now() || Number(since) > 8640000000000000)
          throw new AppBotError(400, "invalid_request");
        const cursor = url.searchParams.get("cursor");
        let after: { admitted_at: string; turn_id: string } | null = null;
        if (cursor !== null) {
          if (cursor.length > 512 || !/^[A-Za-z0-9_-]+$/u.test(cursor)) throw new AppBotError(400, "invalid_request");
          let decoded: unknown;
          try { decoded = JSON.parse(new TextDecoder("utf-8", { fatal: true }).decode(Buffer.from(cursor, "base64url"))); }
          catch { throw new AppBotError(400, "invalid_request"); }
          after = parse(z.object({ admitted_at: z.iso.datetime({ offset: true }), turn_id: BotUuid }).strict(), decoded);
        }
        const result = await rpc("app_bot_turns_unpublished", { ...scoped, p_instance: instanceId,
          p_since: new Date(Number(since)).toISOString(), p_after_created_at: after?.admitted_at ?? null,
          p_after_turn: after?.turn_id ?? null, p_limit: 200 });
        if (!Array.isArray(result?.turns) || result.turns.length > 200) throw new AppBotError(503, "unavailable");
        return botJson({ turns: result.turns, cursor: result.next_cursor === null ? null
          : Buffer.from(JSON.stringify(result.next_cursor), "utf8").toString("base64url") });
      }
      if (request.method !== "POST" || url.search) throw new AppBotError(400, "invalid_request");
      const operation = path[2];
      const body = await botBody(request, operation === "turns" && path.length === 3 ? 128 * 1024 : 16 * 1024);
      if (path.length === 3 && operation === "first-value") {
        const input = parse(z.discriminatedUnion("operation", [
          instance.extend({ operation: z.literal("claim") }).strict(),
          instance.extend({ operation: z.literal("authorize"), delivery_id: BotUuid, lease_token: BotUuid }).strict(),
          instance.extend({ operation: z.literal("settle"), delivery_id: BotUuid, lease_token: BotUuid,
            event_id: z.string().min(2).max(1024).regex(/^\$[!-~]+$/u) }).strict(),
        ]), body);
        const common = { ...scoped, p_instance: input.instance };
        if (input.operation === "claim") return botJson({ delivery: await prepareAppOnboardingFirstValue(common, options) });
        if (input.operation === "authorize") {
          const work = await authorizeAppOnboardingFirstValue(rpc, common, { ...input, app_slug: slug });
          if (!work) throw new AppBotError(503, "unavailable");
          return botJson(work);
        }
        return botJson(await rpc("app_bot_onboarding_first_value", { ...common, p_operation: input.operation,
          p_delivery: input.delivery_id, p_lease: input.lease_token, p_event_id: input.event_id }));
      }
      if (path.length === 3 && operation === "lease") {
        const input = parse(instance.extend({ operation: z.enum(["acquire", "renew", "release"]) }).strict(), body);
        return botJson(await rpc("app_bot_lease", { ...scoped, p_instance: input.instance, p_operation: input.operation }));
      }
      if (path.length === 3 && operation === "session") {
        const input = parse(instance.extend({ operation: z.enum(["create", "rotate"]), device_generation: generation }).strict(), body);
        const common = { ...scoped, p_instance: input.instance };
        let binding = await rpc("app_bot_session_binding", common);
        if (binding?.issuer !== config.issuer || typeof binding.mas_user !== "string"
          || !/^[A-Za-z0-9]{1,64}$/u.test(binding.mas_user)) throw new AppBotError(503, "bot_not_provisioned");
        if (binding.device_generation !== input.device_generation) throw new AppBotError(412, "device_generation_changed");
        // MAS bounds each request to five seconds. Recheck SQL custody after slow reads
        // and before every mutation so an expired holder cannot mint or revoke sessions.
        const assertMasLease = async (operationId: string | null) => {
          const current = await rpc("app_bot_session_binding", common);
          if (current?.device_generation !== input.device_generation
            || current.session_operation_id !== operationId
            || milliseconds(current.lease_expires_at) - now() < 6000)
            throw new AppBotError(503, "session_reconciling", 30000);
        };
        const status = await mas.userStatus({ issuer: binding.issuer, masUser: binding.mas_user });
        if (status === "locked" || status === "deactivated") throw new AppBotError(403, "bot_account_locked");
        if (status !== "active") throw new AppBotError(503, "unavailable");
        if (binding.session_state === "reconciling") {
          let absent = false;
          try {
            if (!mas.personalSessions) throw new Error("session_list_unavailable");
            const sessions = await mas.personalSessions({ masUser: binding.mas_user, deviceId: binding.device_id });
            const deviceScope = `urn:matrix:org.matrix.msc2967.client:device:${binding.device_id}`;
            for (const session of sessions) {
              if (session.humanName.endsWith(` op ${binding.session_operation_id}`)
                || session.id !== binding.session_id && session.scope.split(/\s+/u).includes(deviceScope)) {
                await assertMasLease(binding.session_operation_id);
                await mas.session("revoke", { sessionId: session.id });
              }
            }
            absent = true;
          } catch { /* A lost/incomplete list is not proof of absence. SQL enforces the 3660s wait. */ }
          await rpc("app_bot_session_reconcile", { ...common, p_absent: absent });
          binding = await rpc("app_bot_session_binding", common);
        }
        const begun = await rpc("app_bot_session_begin", { ...common, p_operation: input.operation, p_generation: input.device_generation });
        if (!BotUuid.safeParse(begun?.operation_id).success || begun.issuer !== binding.issuer
          || begun.mas_user !== binding.mas_user || begun.device_generation !== input.device_generation
          || begun.device_id !== `ATUM_APP_BOT_${slug.toUpperCase()}_${input.device_generation}`) throw new AppBotError(503, "session_reconciling", 30000);
        const custody = { kind: "app_bot", slug, masUser: binding.mas_user, deviceId: begun.device_id,
          deviceGeneration: input.device_generation, operationId: begun.operation_id, sessionId: begun.session_id };
        let result: any;
        try {
          // A known create response lost to the host is revoked only after this request owns the fence.
          if (input.operation === "create" && begun.session_id) {
            await assertMasLease(begun.operation_id);
            await mas.session("revoke", custody);
          }
          if (input.operation === "rotate" && !begun.session_id) throw new Error("session_missing");
          await assertMasLease(begun.operation_id);
          result = await mas.session(input.operation, custody);
          const id = result?.data?.id, attrs = result?.data?.attributes;
          const expiry = milliseconds(attrs?.expires_at);
          if (typeof id !== "string" || !/^[A-Za-z0-9]{1,255}$/u.test(id)
            || input.operation === "rotate" && id !== begun.session_id
            || typeof attrs?.access_token !== "string" || attrs.access_token.length < 1 || attrs.access_token.length > 8192
            || expiry <= now() || expiry > now() + 3605000) throw new Error("session_invalid");
          if (await rpc("app_bot_session_finish", { ...common, p_operation: begun.operation_id,
            p_session_id: id, p_expires_at: new Date(expiry).toISOString() }) !== true) throw new Error("session_finish_refused");
          return botJson({ user_id: begun.user_id, device_id: begun.device_id, device_generation: input.device_generation,
            access_token: attrs.access_token, expires_at: expiry });
        } catch {
          await rpc("app_bot_session_abandon", { ...common, p_operation: begun.operation_id }).catch(() => undefined);
          // Rotation or a usable create response identifies the session to revoke. Unknown create waits for reconciliation.
          const ids = new Set<string>();
          if (typeof result?.data?.id === "string" && /^[A-Za-z0-9]{1,255}$/u.test(result.data.id)) ids.add(result.data.id);
          if (input.operation === "rotate" && begun.session_id) ids.add(begun.session_id);
          if (ids.size) {
            let revoked = true;
            for (const id of ids) {
              try {
                await assertMasLease(begun.operation_id);
                await mas.session("revoke", { sessionId: id });
              } catch { revoked = false; }
            }
            if (revoked) await rpc("app_bot_session_reconcile", { ...common, p_absent: true }).catch(() => undefined);
          }
          throw new AppBotError(503, "session_reconciling", 30000);
        }
      }
      if (path.length === 3 && operation === "device") {
        const input = parse(instance.extend({ device_generation: generation, device_id: z.string().min(1).max(255),
          ed25519: key, curve25519: key }).strict(), body);
        const published = await rpc("app_bot_device_publish", { ...scoped, p_instance: input.instance,
          p_generation: input.device_generation, p_device_id: input.device_id, p_ed25519: input.ed25519, p_curve25519: input.curve25519 });
        return botJson({ published_at: milliseconds(published) });
      }
      if (path.length === 3 && operation === "maintenance") {
        const input = parse(instance.strict(), body);
        return botJson({ purged: await rpc("app_bot_maintenance", { ...scoped, p_instance: input.instance }) });
      }
      if (path.length === 5 && operation === "turns" && path[4] === "published") {
        const turn = parse(BotUuid, path[3]);
        const input = parse(z.union([
          instance.extend({ event_ids: z.array(z.string().min(2).max(1024).startsWith("$")).min(1).max(4) }).strict(),
          instance.extend({ undeliverable }).strict(),
        ]), body);
        return botJson(await rpc("app_bot_turn_published", { ...scoped, p_instance: input.instance, p_turn: turn,
          p_event_ids: "event_ids" in input ? input.event_ids : null, p_undeliverable: "undeliverable" in input ? input.undeliverable : null }));
      }
      if (path.length !== 3 || operation !== "turns" || request.headers.get("accept") !== "text/event-stream") throw new AppBotError(400, "invalid_request");
      const input = parseBotTurn(slug, body);
      const secret = options.conversationKey();
      if (!secret || secret.byteLength !== 32) throw new AppBotError(503, "unavailable");
      const { appId, policy } = await cachedBotPolicy(rpc, auth, slug, now);
      const admitted = await rpc("app_bot_turn_begin", { ...scoped, p_instance: input.instance,
        p_room_id: input.room_id, p_event_id: input.event_id, p_event_at: new Date(input.event_ts).toISOString(),
        p_sender_matrix_user: input.sender, p_sender_device: input.sender_device, p_room_kind: input.room.kind,
        p_invocation_kind: input.invocation.kind, p_invocation_utf16: input.invocation.text.length,
        p_quote_source: input.quote?.source ?? null, p_quote_event_id: input.quote?.event_id ?? null,
        p_request_hash: input.request_hash, p_conversation_key: `\\x${Buffer.from(secret).toString("hex")}` });
      if (admitted.grant && admitted.grant.app_id !== appId) {
        hostBotsCaches.get(rpc)?.delete(`${auth.p_host}:${auth.p_digest}`);
        throw new AppBotError(503, "unavailable");
      }
      const encoder = new TextEncoder();
      const abort = new AbortController();
      const signal = AbortSignal.any([request.signal, abort.signal]);
      return new Response(new ReadableStream<Uint8Array>({
        start(controller) {
          let open = true;
          const emit = (event: string, data: unknown) => { if (open) controller.enqueue(encoder.encode(`event: ${event}\ndata: ${JSON.stringify(data)}\n\n`)); };
          if (admitted.turn_id) emit("accepted", { turn_id: admitted.turn_id, replay: admitted.replay === true });
          const typing = setInterval(() => emit("typing", {}), 10000);
          void (async () => {
            try {
              let terminal: BotTerminal;
              if (admitted.grant && (admitted.outcome === null || admitted.outcome === "reply" && admitted.state === "answered"))
                terminal = await dispatchBotTurn({ host: credential.host, digest: credential.digest, slug, instance: input.instance, policy },
                  admitted.grant, input, { code: admitted.outcome, reply_sha256: admitted.reply_sha256 }, signal, options);
              else {
                const code = admitted.state === "published" ? "already_published" : admitted.state === "undeliverable" ? "undeliverable"
                  : admitted.outcome ?? "outcome_unknown";
                const silent = input.room.kind === "group" || ["superseded", "conflict", "notice_throttled", "sender_not_person", "bot_starting", "already_published", "undeliverable"].includes(code);
                terminal = { event: silent ? "silent" : "notice", data: { turn_id: admitted.turn_id ?? null, code,
                  ...(!silent ? { locale: admitted.locale ?? "vi", action: botAction(code, slug, policy) } : {}) } };
              }
              emit(terminal.event, terminal.data);
            } catch (error) {
              const code = error instanceof AppBotError ? error.code : "unavailable";
              emit("error", { code, retryable: ["unavailable", "turn_in_progress", "turn_reconciling"].includes(code) });
            } finally { clearInterval(typing); if (open) { open = false; controller.close(); } }
          })();
        }, cancel() { abort.abort(); },
      }), { headers: { ...BOT_HEADERS, "Content-Type": "text/event-stream", "X-Accel-Buffering": "no" } });
    } catch (error) { return botFailure(error); }
  };
}
