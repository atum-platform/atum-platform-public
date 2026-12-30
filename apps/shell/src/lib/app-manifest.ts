import "server-only";

import { createHash } from "node:crypto";
import { readFileSync, realpathSync, statSync } from "node:fs";
import { join, resolve, sep } from "node:path";

import type { SupabaseClient } from "@supabase/supabase-js";
import {
  type AppManage,
  type AppPanel,
  APP_LAUNCH_PROFILE as REMOTE_APP_LAUNCH_PROFILE,
  REMOTE_APP_MANIFEST_PROFILE,
  RemoteAppManifestSchema,
  RemoteAppNetworkOriginsSchema,
  PANEL_CONTEXT_PROFILE,
  AppAccentSchema,
  type AppDescriptor,
  type ParticipantRef,
  type RemoteAppManifest,
  type RemoteAppNetworkOrigin,
} from "@atum/protocol";

import { logCatalogOmitted } from "@/lib/app-catalog-omission";
import { isIosCommerceRoute, resolveAppRegistration } from "@/lib/app-registration";
import {
  appRegistrationResolution,
  appRegistryMode,
  recordAppRegistryShadowFollowUp,
  resolveVerifiedApp,
  servedDeclarationEqual,
  type RegisteredAppListing,
  type ServedDeclarationKind,
  type VerifiedAppResolution,
} from "@/lib/app-registry";
import { APP_ICON_LOOK_ASSET_PATH_PREFIX } from "@/lib/app-registration-projection";
import {
  readAppLinkState,
  readMatrixAppConnectionState,
  readOwnedAppParticipant,
  type MatrixAppConnectionStateEntry,
} from "@/lib/app-link-state";
import { negotiateSpecialistCapabilities } from "@/lib/specialists/capabilities";
import { applyAppRosterPolicy, type RosterPolicy } from "./roster-policy";
import { isPanelContextGranted, panelContextSurface, type PanelContextSurface } from "./bot-api/panel-context";
import { lookAssetPathDigest, publishedBot } from "./app-bots/user";
import {
  projectAppManage,
  projectAppManageWithTransportResolver,
  projectAppPanel,
  projectSurfaceRoutes,
  type AppManageRule5Transport,
} from "./app-manifest-projection";

export { projectAppManage, projectAppPanel };


/**
 * Server-authored `atum.remote-app-manifest/1` for one member and one app.
 *
 * This is the S6 F1 consolidation: the desktop stops merging a compile-time
 * catalog with a bare surface response and instead receives one
 * account-filtered declaration whose availability, verification, link state,
 * capabilities, and routes are server truth. The manifest deliberately
 * carries no origin; the approved origin travels beside it in a companion
 * field that Electron main keeps and never forwards to the renderer.
 *
 * Reviewed declaration bytes are bound to the existing approved app version.
 * The catalog shares this projection and does not require a web surface.
 */
export const APP_MANIFEST_VERSION = "1.0.0";

const SEMVER_PATTERN = /^\d+\.\d+\.\d+$/u;

export type AppCatalogEntry = {
  app: string; app_id: string; app_version_id: string;
  name: { vi: string; en: string }; subtitle: { vi: string; en: string } | null;
  icon: RemoteAppManifest["app"]["icon"]; verified: boolean; availability: "available" | "unavailable";
  supported_modes: ("direct" | "private_group" | "shared_group")[];
  link: RemoteAppManifest["link"];
};

export type AppManifestResolution =
  | { status: "ready"; app_panel?: AppPanel; app_manage?: AppManage; panel_context?: { profile: typeof PANEL_CONTEXT_PROFILE }; manifest: RemoteAppManifest; web_origin: string; network_origins: RemoteAppNetworkOrigin[]; participantRef?: ParticipantRef | null; catalog: AppCatalogEntry; descriptor: AppDescriptor;
      /** Reviewed projection only: the launchable route ids (reviewed, variants substituted); hold-only routes excluded. */
      reviewedRouteIds?: ReadonlySet<string> }
  | { status: "not_found" | "feature_unavailable" | "forbidden" | "temporarily_unavailable" };

export type AppManifestInput = {
  app: string;
  service: SupabaseClient;
  environment?: NodeJS.ProcessEnv;
  /** The shell's own HTTPS origin, used only to address bundled icon assets. */
  publicOrigin: string;
  /** Only an explicit v2 capability exposes v2 launch/embed metadata. */
  launchProfileV2?: boolean;
  includeAppPanel?: boolean;
  /** Only a desktop client that sent the exact profile may receive the granted app's `panel_context` sibling. */
  includePanelContext?: boolean;
  /** Only negotiated native clients receive the version's `app_manage` sibling. */
  includeAppManage?: boolean;
  /** Trusted transport flag derived from the admitted MAS client id; iOS requires `reviewedRoutes` for `app_manage`. */
  iosTransport?: boolean;
  /** Only negotiated native clients receive the version's intake declaration. */
  includeIntakeProfile?: boolean;
  /** Only negotiated native clients receive static starter_chips when BOT_API_CHIPS_EMIT is enabled. */
  includeChatChips?: boolean;
  /**
   * iOS reviewed-route projection (`Atum-App-Route-Review: ios-non-commerce/1`).
   * The caller sets it only for a trusted iOS transport that sent the exact
   * header; routes are then limited to `surface.ios_non_commerce_route_ids`
   * after each item's `ios_route` variant replaces it.
   */
  reviewedRoutes?: boolean;
  /** Override for tests; defaults to `<cwd>/public`. */
  publicDirectory?: string;
  /** Trusted-main capability; resolve the ref and public link state from one read. */
  includeParticipantRef?: boolean;
  /**
   * The owner's already-resolved effective roster policy (Matrix-native callers
   * only). Absent means no overlay: the reviewed registration/base presentation
   * is the fallback, and legacy user-scoped routes remain byte-identical.
   */
  rosterPolicy?: RosterPolicy;
  /**
   * One `readPublishedAppIcons` result shared by a whole listing, so a catalog
   * makes one metadata read for all its content-addressed icons. Absent, a
   * content-addressed icon is checked with its own read; a bundled icon never reads.
   */
  publishedIcons?: PublishedAppIcons;
} & ({ userId: string; principal?: never } | { principal: string; userId?: never });

/**
 * Digest cache keyed by the real file path plus its size and mtime, so two
 * public directories, a symlinked asset, or a replaced file at the same path
 * never share an entry. Bundled assets are immutable per deployment; the
 * identity key is defence against a long-lived development process.
 */
const iconDigests = new Map<string, string>();

/**
 * The last logged icon state per app. A steady condition (an icon that was never
 * published, a metadata outage) would otherwise print on every catalog read; one
 * line per state change keeps the signal. Bounded, and cleared by a served icon.
 */
const iconStates = new Map<string, string>();
function logIconState(app: string, state: string | null): void {
  if (state === null) { iconStates.delete(app); return; }
  if (iconStates.get(app) === state) return;
  if (iconStates.size >= 256) iconStates.clear();
  iconStates.set(app, state);
  console.warn(`[app-icon] ${state} app=${app}`);
}

/** Test seam: forget cached digests and logged icon states. */
export function resetAppManifestIconCache(): void {
  iconDigests.clear();
  iconStates.clear();
}

/**
 * Resolve a bundled asset strictly inside the public directory. Both sides are
 * taken through `realpath`, so a symlinked file or directory that points
 * outside the public tree is refused rather than digested and advertised.
 */
function containedRegularFile(publicDirectory: string, avatarSrc: string): string | null {
  try {
    const root = realpathSync(publicDirectory);
    const candidate = realpathSync(resolve(root, `.${avatarSrc}`));
    if (candidate !== root && !candidate.startsWith(`${root}${sep}`)) return null;
    return statSync(candidate).isFile() ? candidate : null;
  } catch {
    return null;
  }
}

export function bundledAppIcon(avatarSrc: string | null | undefined, publicOrigin: string, publicDirectory: string) {
  if (!avatarSrc || !avatarSrc.startsWith("/") || avatarSrc.includes("\\")) return null;
  const file = containedRegularFile(publicDirectory, avatarSrc);
  if (file === null) return null;
  let digest: string | undefined;
  try {
    const identity = statSync(file);
    const key = `${file}|${identity.size}|${identity.mtimeMs}`;
    digest = iconDigests.get(key);
    if (digest === undefined) {
      digest = createHash("sha256").update(readFileSync(file)).digest("hex");
      iconDigests.set(key, digest);
    }
  } catch {
    return null;
  }
  return { url: `${publicOrigin}${avatarSrc}`, sha256: digest };
}

/** The icon rendition every native loader accepts; `canonicalAppIcon` emits exactly this. */
const CONTENT_ADDRESSED_ICON_MIME = "image/png";
const CONTENT_ADDRESSED_ICON_MAX_BYTES = 131_072;
/** `atum.look_assets_exist` takes at most this many digests per call. */
const LOOK_ASSETS_EXIST_BATCH = 128;

/**
 * Publication metadata for content-addressed icons. `unavailable` is a failed
 * read and is never treated as "no icon was published": the two are logged
 * differently, though both serve `icon: null`.
 */
export type PublishedAppIcons =
  | { status: "ready"; assets: ReadonlyMap<string, { mime: string; bytes: number; approvedAppIds: ReadonlySet<string> }> }
  | { status: "unavailable" };

const record = (value: unknown): Record<string, unknown> | null =>
  value !== null && typeof value === "object" && !Array.isArray(value) ? value as Record<string, unknown> : null;

/**
 * One batched `atum.look_assets_exist` read (plug-and-play §2.4/§2.7): for each
 * digest that has a stored look asset, its mime, byte size and the apps whose
 * publisher approval covers it. A digest the store does not hold is absent.
 * Rows are `{ sha256, mime, bytes, approvals: [{ publisher_kind, app_id }] }`,
 * as an array or keyed by digest. A row that does not decode is dropped, which
 * resolves that icon to null; it never widens what is served.
 */
export async function readPublishedAppIcons(service: SupabaseClient, digests: readonly string[]): Promise<PublishedAppIcons> {
  const wanted = [...new Set(digests)].sort();
  const assets = new Map<string, { mime: string; bytes: number; approvedAppIds: ReadonlySet<string> }>();
  try {
    for (let start = 0; start < wanted.length; start += LOOK_ASSETS_EXIST_BATCH) {
      const batch = wanted.slice(start, start + LOOK_ASSETS_EXIST_BATCH);
      const { data, error } = await service.schema("atum").rpc("look_assets_exist", { p_sha256: batch });
      if (error) return { status: "unavailable" };
      const rows = Array.isArray(data) ? data
        : Object.entries(record(data) ?? {}).map(([sha256, value]) => {
          const row = record(value);
          return row && (!("sha256" in row) || row.sha256 === sha256) ? { ...row, sha256 } : null;
        });
      for (const value of rows) {
        const row = record(value);
        if (!row || typeof row.sha256 !== "string" || !batch.includes(row.sha256)
          || ("stored" in row && row.stored !== true) || row.stored_at === null
          || typeof row.mime !== "string" || typeof row.bytes !== "number" || !Array.isArray(row.approvals)) continue;
        const approvedAppIds = new Set<string>();
        for (const approval of row.approvals) {
          const entry = record(approval);
          // 0318 also creates pending approval rows at registration; those are not grants.
          if (entry?.publisher_kind !== "app" || typeof entry.app_id !== "string"
            || ("approved" in entry && entry.approved !== true) || entry.approved_at === null
            || ("canonical_sha256" in entry && entry.canonical_sha256 !== row.sha256)) continue;
          approvedAppIds.add(entry.app_id);
        }
        assets.set(row.sha256, { mime: row.mime, bytes: row.bytes, approvedAppIds });
      }
    }
  } catch {
    return { status: "unavailable" };
  }
  return { status: "ready", assets };
}

/**
 * The icon a registration's `avatarSrc` names.
 *
 * A content-addressed path (`/api/matrix/v1/look-assets/<sha256>`) carries its
 * own digest, but a string cannot prove the bytes were published. It resolves
 * only when `published` reports that digest stored as a PNG within the loader
 * budget and approved for this app; anything else is `null` with a log line and
 * the app is still served. An icon that was staged but never published has no
 * row, so it is never advertised here and the asset route answers 404 for it.
 *
 * Every other path is a bundled asset, resolved exactly as before.
 */
export function resolveAppIcon(input: {
  app: string;
  appId: string;
  avatarSrc: string | null | undefined;
  publicOrigin: string;
  publicDirectory: string;
  published?: PublishedAppIcons | undefined;
}): { url: string; sha256: string } | null {
  const digest = lookAssetPathDigest(input.avatarSrc);
  if (digest === null) {
    // A malformed look-asset path is never looked up on disk as if it were bundled.
    if (input.avatarSrc?.startsWith(APP_ICON_LOOK_ASSET_PATH_PREFIX)) return null;
    return bundledAppIcon(input.avatarSrc, input.publicOrigin, input.publicDirectory);
  }
  if (input.published?.status !== "ready") {
    logIconState(input.app, `icon_metadata_unavailable sha256=${digest}`);
    return null;
  }
  const asset = input.published.assets.get(digest);
  const reason = !asset ? "missing"
    : asset.mime !== CONTENT_ADDRESSED_ICON_MIME ? "not_png"
    : !Number.isSafeInteger(asset.bytes) || asset.bytes < 1 || asset.bytes > CONTENT_ADDRESSED_ICON_MAX_BYTES ? "over_budget"
    : !asset.approvedAppIds.has(input.appId) ? "unapproved"
    : null;
  logIconState(input.app, reason === null ? null : `icon_omitted sha256=${digest} reason=${reason}`);
  if (reason !== null) return null;
  return { url: `${input.publicOrigin}${APP_ICON_LOOK_ASSET_PATH_PREFIX}${digest}`, sha256: digest };
}

/**
 * One `readPublishedAppIcons` read for every content-addressed icon a listing
 * serves (both verified apps and any coming-soon placeholders). `undefined` when
 * the listing names none, or in `off` when no extra placeholder digests are passed.
 */
export async function readListingAppIcons(
  service: SupabaseClient,
  listing: Extract<RegisteredAppListing, { status: "ready" }>,
  extraDigests: readonly string[] = [],
): Promise<PublishedAppIcons | undefined> {
  const digests = [
    ...listing.apps.flatMap(app => {
      const digest = app.resolution ? lookAssetPathDigest(app.resolution.registration.specialist.avatarSrc) : null;
      return digest === null ? [] : [digest];
    }),
    ...extraDigests,
  ];
  return digests.length === 0 ? undefined : readPublishedAppIcons(service, digests);
}

/** The owner's `app_bot_catalog` rows, or a failed read. */
export type AppBotCatalogRead = { status: "ready"; rows: unknown } | { status: "unavailable" };

/**
 * A listing's one `app_bot_catalog(principal)` read, made the first time an entry needs it and
 * shared by every entry of that listing. It belongs to one owner and one listing: it is never
 * cached beyond the call that created it and never shared between owners.
 */
export function appBotCatalogOnce(service: SupabaseClient, principal: string): () => Promise<AppBotCatalogRead> {
  let read: Promise<AppBotCatalogRead> | null = null;
  return () => read ??= (async (): Promise<AppBotCatalogRead> => {
    try {
      const { data, error } = await service.schema("atum").rpc("app_bot_catalog", { p_principal: principal });
      return error || !Array.isArray(data) ? { status: "unavailable" } : { status: "ready", rows: data };
    } catch {
      return { status: "unavailable" };
    }
  })();
}

/** `resolveAppCatalogEntry`'s input. Listing-only fields are never accepted by the manifest. */
export type AppCatalogEntryInput = AppManifestInput & {
  /**
   * The listing's verified `enforce` or served bundled `shadow` resolution for this slug. Only a
   * catalog listing passes it; any other value, or any other mode, is ignored and the slug is
   * resolved afresh.
   */
  resolved?: VerifiedAppResolution;
  /**
   * The listing's shared bot-catalog read (`appBotCatalogOnce`). With it, a malformed bot row
   * omits only this app (`bot_row_invalid`) instead of failing the whole catalog.
   */
  botCatalog?: () => Promise<AppBotCatalogRead>;
  /**
   * The listing's 0680 batched connection-state preload (`readMatrixAppConnectionStatesBatch`).
   * Absent (e.g. during pre-0680 fallback or direct calls), each entry reads its own state.
   * When `"unavailable"`, every entry fails closed without silently issuing per-app reads.
   */
  preloadedConnectionStates?: ReadonlyMap<string, MatrixAppConnectionStateEntry> | "unavailable";
};

/** Shared identity/link projection. A chat-only provider needs no web origin. */
export async function resolveAppCatalogEntry(input: AppCatalogEntryInput) {
  const environment = input.environment ?? process.env;
  const mode = appRegistryMode(environment);
  // `off` is today's call, unchanged. In `shadow` and `enforce` the same resolution also carries
  // what the registry verified, which `resolveAppManifest` serves or compares. A listing in
  // `enforce` hands over the resolution it verified, so one listing is one snapshot.
  const listed = input.resolved?.status === "ready" && input.resolved.mode === mode
    && ((mode === "enforce" && input.resolved.verified !== null) || (mode === "shadow" && input.resolved.verified === null))
    && input.resolved.specialist.id === input.app.trim().toLowerCase()
    ? input.resolved : null;
  const registry = listed ?? (mode === "off" ? null : await resolveVerifiedApp(input.app, input.service, environment));
  const registered = registry ? appRegistrationResolution(registry) : await resolveAppRegistration(input.app, input.service, environment);
  if (registered.status !== "ready") return registered;
  const { registration, specialist, appId, appVersionId } = registered;
  let link: RemoteAppManifest["link"] = { mode: "none", state: "never_linked" };
  let participantRef: ParticipantRef | null = null;
  if (input.principal !== undefined) {
    const connection = input.preloadedConnectionStates === "unavailable"
      ? { error: "link_state_unavailable" as const }
      : input.preloadedConnectionStates?.has(appId)
        ? input.preloadedConnectionStates.get(appId)!
        : await readMatrixAppConnectionState(input.principal, input.service, appId);
    if ("error" in connection) return { status: "temporarily_unavailable" as const };
    if (!connection.available) {
      logCatalogOmitted(specialist.id, "connection_unavailable");
      return { status: "feature_unavailable" as const };
    }
    if (registration.connection !== null) link = { mode: "external_account", state: connection.state };
    else if (connection.state !== "never_linked") return { status: "temporarily_unavailable" as const };
  } else if (registration.connection !== null) {
    const state = input.includeParticipantRef
      ? await readOwnedAppParticipant(input.userId, input.service, appId)
      : { ...await readAppLinkState(input.userId, input.service, appId), ref: null };
    if ("error" in state) return { status: state.error === "membership_inactive" ? "forbidden" as const : "temporarily_unavailable" as const };
    link = { mode: "external_account", state: state.state };
    participantRef = state.ref;
  }
  const iconDigest = lookAssetPathDigest(specialist.avatarSrc);
  const catalog: AppCatalogEntry = {
    app: specialist.id, app_id: appId, app_version_id: appVersionId,
    name: { vi: specialist.name, en: specialist.name }, subtitle: specialist.subtitle,
    icon: resolveAppIcon({
      app: specialist.id, appId, avatarSrc: specialist.avatarSrc, publicOrigin: input.publicOrigin,
      publicDirectory: input.publicDirectory ?? join(process.cwd(), "public"),
      published: iconDigest === null ? undefined
        : input.publishedIcons ?? await readPublishedAppIcons(input.service, [iconDigest]),
    }),
    verified: specialist.verified, availability: "available",
    supported_modes: [
      ...(registration.ordinaryProfile ? ["direct" as const] : []),
      ...(registered.advisoryProfile === "atum.turn-advisory/1" ? ["private_group" as const] : []),
      ...(registered.roomProfile === "atum.turn-room/2" ? ["shared_group" as const] : []),
    ], link,
  };
  const presentation = registration.presentation;
  const accent = AppAccentSchema.safeParse(presentation?.accent === undefined ? specialist.accent : presentation.accent);
  const descriptor: AppDescriptor = {
    ...catalog,
    bot: null,
    matrix_room_context: registered.runtimeKind === "remote" && registered.roomProfile === "atum.turn-room/1"
      ? "addressed_only" : null,
    name: presentation?.name ?? catalog.name,
    subtitle: presentation?.subtitle === undefined ? catalog.subtitle : presentation.subtitle,
    description: presentation?.description === undefined ? registration.specialist.bio?.description ?? null : presentation.description,
    accent: accent.success ? accent.data : null,
    affiliation: presentation?.affiliation ?? null,
    // The registry's tier (spec/app-catalog/v1): official and verified draw a mark; unverified is null.
    verification: registered.verificationTier === "official" || registered.verificationTier === "verified"
      ? registered.verificationTier : null,
    roster_default: presentation?.roster_default ?? false,
    roster_order: specialist.rosterOrder,
    has_surface: Boolean(registration.surface && (registration.surface.panel_menu.length || registration.surface.composer_actions.length)),
    has_history: Boolean(registration.history),
    ...(input.principal !== undefined && registration.intake_profile
      ? { intake_profile: registration.intake_profile } : {}),
  };
  let botTransportMode: "bot_api" | "legacy_turn" | null = null;
  if (input.principal !== undefined && (input.environment ?? process.env).ATUM_APP_BOTS_ENABLED === "true") {
    let data: any;
    if (input.botCatalog) {
      const read = await input.botCatalog();
      if (read.status !== "ready") return { status: "temporarily_unavailable" as const };
      data = read.rows;
    } else {
      const { data: rows, error } = await input.service.schema("atum").rpc("app_bot_catalog", {
        p_principal: input.principal,
      });
      if (error) return { status: "temporarily_unavailable" as const };
      data = rows;
    }
    const rawBot = Array.isArray(data) ? data.find(entry => entry?.slug === specialist.id) ?? null : null;
    if (rawBot && (rawBot.transport_mode === "bot_api" || rawBot.transport_mode === "legacy_turn")) {
      botTransportMode = rawBot.transport_mode;
    }
    if (input.botCatalog) {
      // In a listing, one malformed row omits its own app; the healthy apps are still served.
      try {
        descriptor.bot = publishedBot(rawBot, input.publicOrigin);
      } catch {
        logCatalogOmitted(specialist.id, "bot_row_invalid");
        return { status: "feature_unavailable" as const };
      }
      // A bot avatar is another path to the same content-addressed icon. Do not
      // re-advertise a digest that failed this app's approval check through `bot`.
      if (mode === "enforce" && descriptor.bot) {
        const avatar = descriptor.bot.avatar;
        const digest = lookAssetPathDigest(new URL(avatar.url).pathname);
        if (digest !== null && (digest !== catalog.icon?.sha256 || digest !== avatar.sha256)) descriptor.bot = null;
      }
    } else {
      descriptor.bot = publishedBot(rawBot, input.publicOrigin);
    }
    // Purchase routes are promoted independently. Until then Open uses signed chat.
    if (descriptor.bot) descriptor.bot.purchase_route_id = "chat";
  }
  return { status: "ready" as const, registered, catalog, botTransportMode,
    descriptor: applyAppRosterPolicy(descriptor, input.rosterPolicy), participantRef, registry };
}

/**
 * Declarations bound at use (plug-and-play P0-1). In `enforce` the launch, network and panel
 * projections are the ones `resolveVerifiedApp` verified, from its one snapshot: there is no
 * second read, so nothing that changed after verification can be served. `off` reads each
 * function as before. `shadow` also reads, and records each result, absence included, against
 * the registry's snapshot. Null means `enforce` served no verified binding.
 */
function servedDeclarationReader(registry: VerifiedAppResolution | null, service: SupabaseClient, appId: string):
  ((kind: ServedDeclarationKind) => Promise<{ data: any; error: unknown }>) | null {
  const enforced = registry?.mode === "enforce" && registry.status === "ready";
  if (enforced && !registry.verified) return null;
  return async kind => {
    if (enforced) return { data: registry.verified!.served[kind], error: null };
    const read = await service.schema("atum").rpc(DECLARATION_FUNCTIONS[kind], { target_app_id: appId });
    if (registry?.status === "ready" && registry.mode === "shadow") {
      const difference = read.error ? `${kind}_lookup_failed`
        : registry.shadow?.status === "ready" && !servedDeclarationEqual(kind, read.data, registry.shadow.verified.served[kind])
          ? `${kind}_declaration_drift` : null;
      recordAppRegistryShadowFollowUp(registry, "manifest", difference);
    }
    return read;
  };
}

/**
 * The pages one app's `atum.panel-context/1` value may name (spec/bot-api/v1.7), for the bot
 * host's ingress. No person is involved: the current digest-verified registration for the bound
 * slug must name this app id, and the declarations must belong to its active version. Any
 * disagreement, malformed row or failed read is null, and the message is admitted without context.
 */
export async function resolvePanelContextSurface(
  slug: string, appId: string, service: SupabaseClient, environment: Record<string, string | undefined> = process.env,
): Promise<PanelContextSurface | null> {
  const registry = await resolveVerifiedApp(slug, service, environment);
  if (registry.status !== "ready" || registry.appId !== appId || registry.specialist.id !== slug) return null;
  const surface = registry.registration.surface;
  const readDeclaration = servedDeclarationReader(registry, service, appId);
  if (!surface || !readDeclaration) return null;
  const [launch, panel] = await Promise.all([readDeclaration("launch"), readDeclaration("panel")]);
  if (launch.error || panel.error || !panel.data || panel.data.app_version_id !== registry.appVersionId) return null;
  if (launch.data && (launch.data.app_version_id !== registry.appVersionId || typeof launch.data.path !== "string")) return null;
  const projected = projectSurfaceRoutes({
    panelMenu: surface.panel_menu,
    composerActions: surface.composer_actions,
    sessionRouteIds: Array.isArray(launch.data?.session_route_ids)
      ? launch.data.session_route_ids.filter((route: unknown): route is string => typeof route === "string") : [],
    isCommerceRoute: isIosCommerceRoute,
  });
  if (!projected.ok) return null;
  // `app_bots.open_route` can only be `chat`, and `purchase_route` only `chat`, `top-up` or
  // `purchase`. The policy excludes chat and every commerce id, so neither needs a read here.
  const appPanel = projectAppPanel({ panel: panel.data.panel, routes: projected.routes, openRouteId: "chat" });
  if (!appPanel.ok) return null;
  return panelContextSurface({
    appId,
    appVersionId: registry.appVersionId,
    routes: projected.routes,
    panelRouteIds: appPanel.appPanel.pages.map(page => page.route_id),
    excludedRouteIds: [surface.manage?.account_route_id, surface.manage?.settings_route_id],
    launchPath: launch.data?.path ?? null,
  });
}

const DECLARATION_FUNCTIONS = {
  launch: "app_launch_declaration", network: "app_network_declaration", panel: "app_panel_declaration",
} as const satisfies Record<ServedDeclarationKind, string>;

export async function resolveAppManifest(input: AppManifestInput): Promise<AppManifestResolution> {
  const environment = input.environment ?? process.env;
  // The manifest always resolves its own slug: a listing's snapshot, bot read, or batch state never reaches it.
  const {
    resolved: _resolved,
    botCatalog: _botCatalog,
    preloadedConnectionStates: _preloadedConnectionStates,
    ...own
  } = input as AppCatalogEntryInput;
  const projection = await resolveAppCatalogEntry(own as AppManifestInput);
  if (projection.status !== "ready") return projection;
  const { registered, catalog, descriptor, participantRef, botTransportMode, registry } = projection;
  const { registration, specialist, appId, appVersionId } = registered;
  if (input.principal !== undefined && registered.runtimeKind !== "remote") return { status: "feature_unavailable" };
  if (!registration.surface) return { status: "feature_unavailable" };
  const surface = registration.surface;
  const slug = specialist.id;
  const link = catalog.link;

  const readDeclaration = servedDeclarationReader(registry, input.service, appId);
  if (!readDeclaration) return { status: "temporarily_unavailable" };

  // The launch declaration is the same version-bound row issuance reads; the
  // manifest never decides session eligibility from source declarations.
  const { data: declarationRow, error: declarationError } = await readDeclaration("launch");
  if (declarationError) return { status: "temporarily_unavailable" };
  const declaration = declarationRow && typeof declarationRow === "object" && !Array.isArray(declarationRow)
    ? declarationRow as { path?: unknown; session_route_ids?: unknown; app_version_id?: unknown; profile?: unknown; embed?: unknown }
    : null;
  const sessionRouteIds = declaration && Array.isArray(declaration.session_route_ids)
    ? declaration.session_route_ids.filter((route): route is string => typeof route === "string")
    : [];
  if (declaration && (typeof declaration.path !== "string" || declaration.app_version_id !== appVersionId)) {
    return { status: "temporarily_unavailable" };
  }

  const projectedSurface = projectSurfaceRoutes({
    panelMenu: surface.panel_menu,
    composerActions: surface.composer_actions,
    iosNonCommerceRouteIds: surface.ios_non_commerce_route_ids,
    sessionRouteIds,
    reviewedRoutes: input.reviewedRoutes,
    purchaseRouteId: descriptor.bot?.purchase_route_id ?? null,
    isCommerceRoute: isIosCommerceRoute,
  });
  if (!projectedSurface.ok) {
    if (projectedSurface.stage === "merge") {
      console.error("app-manifest: route declarations disagree", { app: slug, reason: projectedSurface.reason });
    } else if (projectedSurface.stage === "reviewed_merge") {
      console.error("app-manifest: reviewed route declarations disagree", { app: slug, reason: projectedSurface.reason });
    } else {
      console.error("app-manifest: launch declaration names an undeclared route", { app: slug });
    }
    return { status: "temporarily_unavailable" };
  }
  const { routes, reviewedRouteIds, parentVariant, variantParent } = projectedSurface;
  // A starter chip names the item it opens: resolve it to the id this reader
  // receives for that item (the variant on a reviewed projection, the parent
  // otherwise) and drop one whose route is not projected, so the manifest's
  // starter-chip invariant holds. Without variants this is the identity. A
  // reviewed reader's chips open reviewed routes only, never hold-only ones.
  const projectedIds = reviewedRouteIds ?? new Set(routes.map((route) => route.id));
  const starterChips = surface.starter_chips?.flatMap((chip) => {
    if (chip.action.kind !== "route") return [chip];
    const routeId = (input.reviewedRoutes ? parentVariant : variantParent).get(chip.action.route_id) ?? chip.action.route_id;
    if (!projectedIds.has(routeId)) return [];
    return [routeId === chip.action.route_id ? chip : { ...chip, action: { ...chip.action, route_id: routeId } }];
  });

  // Network reach is read for the pinned version only, like the launch
  // declaration above it. A malformed row fails the manifest rather than
  // shipping a grant nobody can account for.
  const { data: networkRow, error: networkError } = await readDeclaration("network");
  if (networkError) return { status: "temporarily_unavailable" };
  const networkDeclaration = networkRow && typeof networkRow === "object" && !Array.isArray(networkRow)
    ? networkRow as { app_version_id?: unknown; network_origins?: unknown }
    : null;
  // A repin can land between reading the app row and reading this. Pairing one
  // version's id with another version's grants is precisely the thing version
  // binding exists to prevent, so a disagreement fails the request.
  if (networkDeclaration && networkDeclaration.app_version_id !== appVersionId) {
    return { status: "temporarily_unavailable" };
  }
  const networkOrigins = networkDeclaration && Array.isArray(networkDeclaration.network_origins)
    ? networkDeclaration.network_origins
    : [];

  let appPanel: AppPanel | undefined;
  if (input.includeAppPanel) {
    const { data, error } = await readDeclaration("panel");
    if (error) return { status: "temporarily_unavailable" };
    if (data !== null) {
      if (!data || data.app_version_id !== appVersionId) return { status: "temporarily_unavailable" };
      // A reviewed reader's panel may name reviewed routes only, never hold-only ones.
      const panel = projectAppPanel({
        panel: data.panel,
        routes,
        reviewedRouteIds,
        openRouteId: descriptor.bot?.open_route_id,
      });
      if (panel.ok) {
        appPanel = panel.appPanel;
      } else {
        console.error("app-manifest: app_panel invalid");
      }
    }
  }

  // Desktop's `atum.panel-context/1` sibling: the grant, a published Bot API bot and at least
  // one page the policy lets a context name. Anything less leaves the workspace unchanged.
  const panelContext = Boolean(input.includePanelContext) && !input.iosTransport && !input.reviewedRoutes
    && appPanel !== undefined && descriptor.bot?.transport_mode === "bot_api"
    && isPanelContextGranted(appId, environment)
    && panelContextSurface({
      appId, appVersionId, routes, panelRouteIds: appPanel.pages.map(page => page.route_id),
      excludedRouteIds: [descriptor.bot.open_route_id, descriptor.bot.purchase_route_id,
        surface.manage?.account_route_id, surface.manage?.settings_route_id],
      launchPath: declaration ? declaration.path as string : null,
    }).eligible.size > 0;

  let appManage: AppManage | undefined;
  if (input.includeAppManage && surface.manage) {
    const openRouteId = descriptor.bot?.open_route_id ?? null;
    // Lock-free, read-only transport lookup for Rule 5 / Revision 3 R3-A1 using
    // `atum.app_bot_catalog` only (no `bot_api_health`, which locks the app row `FOR UPDATE`).
    // Fails closed (`"unknown"`) whenever an app has no catalog row with an explicit transport
    // (non-bot, unbound/hidden bot, unknown transport, or lookup error).
    let cachedRule5Transport: AppManageRule5Transport | undefined;
    const resolveRule5Transport = async (): Promise<AppManageRule5Transport> => {
      if (cachedRule5Transport !== undefined) return cachedRule5Transport;
      if (botTransportMode === "bot_api" || botTransportMode === "legacy_turn") {
        cachedRule5Transport = botTransportMode;
        return botTransportMode;
      }
      if (input.principal !== undefined && environment.ATUM_APP_BOTS_ENABLED !== "true") {
        try {
          const { data, error } = await input.service.schema("atum").rpc("app_bot_catalog", {
            p_principal: input.principal,
          });
          if (!error && Array.isArray(data)) {
            const rawBot = data.find(entry => entry && typeof entry === "object" && entry.slug === slug) ?? null;
            const transportMode = rawBot?.transport_mode;
            if (transportMode === "legacy_turn" || transportMode === "bot_api") {
              cachedRule5Transport = transportMode;
              return transportMode;
            }
          }
        } catch {
          // Fail closed below.
        }
      }
      cachedRule5Transport = "unknown";
      return "unknown";
    };
    const manageResult = await projectAppManageWithTransportResolver({
      manage: surface.manage,
      routes,
      reviewedRouteIds,
      parentVariant,
      sessionRouteIds,
      hasLaunchDeclaration: Boolean(declaration),
      declarationProfile: typeof declaration?.profile === "string" ? declaration.profile : null,
      openRouteId,
      iosTransport: input.iosTransport,
      reviewedRoutes: input.reviewedRoutes,
      resolveTransportMode: resolveRule5Transport,
    });
    for (const drop of manageResult.dropped) {
      console.error("app-manifest: app_manage role dropped", { app: slug, role: drop.role, rule: drop.rule });
    }
    if (manageResult.appManage !== undefined) {
      appManage = manageResult.appManage;
    } else if (manageResult.invalid) {
      console.error("app-manifest: app_manage invalid", { app: slug });
    }
  }

  const minimum = environment.ATUM_DESKTOP_MINIMUM_VERSION;
  const candidate = {
    profile: REMOTE_APP_MANIFEST_PROFILE,
    manifest_version: APP_MANIFEST_VERSION,
    app: {
      id: appId,
      slug,
      app_version_id: appVersionId,
      name: catalog.name,
      icon: catalog.icon,
      verified: specialist.verified,
      availability: "available",
    },
    compatibility: {
      desktop: {
        minimum: minimum && SEMVER_PATTERN.test(minimum) ? minimum : "0.0.0",
        maximum_exclusive: null,
      },
      provider_protocol_header: "0",
      provider_profiles: registration.ordinaryProfile ? [registration.ordinaryProfile] : [],
    },
    link,
    agent: {
      mode: "remote_turn",
      profile: slug,
      context_profile: "app-thread/1",
      capabilities: negotiateSpecialistCapabilities(specialist).enabled,
    },
    launch: declaration ? { profile: input.launchProfileV2 ? declaration.profile ?? REMOTE_APP_LAUNCH_PROFILE : REMOTE_APP_LAUNCH_PROFILE, path: declaration.path as string } : null,
    ...(input.launchProfileV2 && declaration?.embed ? { embed: declaration.embed } : {}),
    ...(input.includeIntakeProfile && registration.intake_profile
      ? { intake_profile: registration.intake_profile } : {}),
    ...(input.includeChatChips && environment.BOT_API_CHIPS_EMIT === "true" && starterChips?.length
      ? { starter_chips: starterChips } : {}),
    routes,
    artifacts: { profile: "atum.resource-ref/0" },
  };

  const parsed = RemoteAppManifestSchema.safeParse(candidate);
  if (!parsed.success) {
    // Never ship a manifest the protocol would reject; the desktop must not
    // learn to tolerate a lenient server.
    console.error("app-manifest: server-authored manifest failed its own schema", {
      app: slug,
      issue_count: parsed.error.issues.length,
    });
    return { status: "temporarily_unavailable" };
  }
  // Origins travel beside the manifest, like `web_origin`: the manifest
  // describes the app and names no origin, while these are resolved by the
  // platform for main to enforce. A malformed row fails the request rather
  // than shipping a grant nobody can account for.
  const network = RemoteAppNetworkOriginsSchema.safeParse(networkOrigins);
  if (!network.success) {
    console.error("app-manifest: network declaration failed its own schema", {
      app: slug,
      issue_count: network.error.issues.length,
    });
    return { status: "temporarily_unavailable" };
  }

  return {
    status: "ready",
    manifest: parsed.data,
    ...(appPanel === undefined ? {} : { app_panel: appPanel }),
    ...(appManage === undefined ? {} : { app_manage: appManage }),
    ...(panelContext ? { panel_context: { profile: PANEL_CONTEXT_PROFILE } } : {}),
    catalog,
    descriptor,
    web_origin: surface.web_origin,
    network_origins: network.data,
    ...(input.includeParticipantRef ? { participantRef } : {}),
    ...(reviewedRouteIds ? { reviewedRouteIds } : {}),
  };
}
