import "server-only";

import { join } from "node:path";
import type { SupabaseClient } from "@supabase/supabase-js";
import { AppDescriptorSchema, type AppDescriptor } from "@atum/protocol";
import { lookAssetPathDigest } from "./app-bots/user";
import { resolveAppIcon, type PublishedAppIcons } from "./app-manifest";
import { appRegistrations, type AppRegistration } from "./app-registration";
import { APP_REGISTRY_LISTING_FRESH_MS, appRegistryMode } from "./app-registry";
import { parseAppRegistryTrustConfig } from "./app-registry-statement";
import { rosterPolicyEntry, type RosterPolicy } from "./roster-policy";

/**
 * Presentation-only roster entries. They reuse the existing client slugs and
 * the platform's owned, hashed icon serving; they are not `atum.apps` rows and
 * can never produce a bot, room, launch route, scope, consent or link
 * operation. Identity/copy is platform catalog data; default/order/state comes
 * only from the effective policy row for the owner's audience.
 *
 * `app_version_id` is a fixed, non-issuable presentation identifier: either no
 * app registration exists, or it has no active approved version, so
 * manifest/launch resolution refuses it before any grant. Catalog assembly
 * dedupes by client slug and app id, so a real active entry always wins.
 */
export interface RosterPlaceholderRow {
  readonly app: string;
  readonly app_id: string;
  readonly app_version_id: string;
  readonly name: { readonly vi: string; readonly en: string };
  readonly avatarSrc: string | null;
}

/**
 * Bundled fallback placeholder entries. Kept intact until a separate
 * post-production-readback PR confirms `atum_private.app_catalog_placeholders`
 * is seeded in production (Plug-and-Play Wave B · B6).
 */
export const ROSTER_PLACEHOLDER_APPS = Object.freeze([
  { app: "vneid", app_id: "6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1001",
    app_version_id: "6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1101",
    name: { vi: "VNeID", en: "VNeID" }, avatarSrc: "/specialists/vneid.png" },
  { app: "vssid", app_id: "6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1002",
    app_version_id: "6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1102",
    name: { vi: "VssID", en: "VssID" }, avatarSrc: "/specialists/vssid.png" },
  { app: "etax-mobile", app_id: "6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1003",
    app_version_id: "6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1103",
    name: { vi: "eTax Mobile", en: "eTax Mobile" }, avatarSrc: "/specialists/etax-mobile.png" },
  { app: "that-space", app_id: "6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1004",
    app_version_id: "6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1104",
    name: { vi: "Thật Space", en: "Thật Space" }, avatarSrc: "/specialists/that-space.png" },
  { app: "skinexa", app_id: "337ead93-5add-4977-b4c9-88a6cdc531bc",
    app_version_id: "6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1105",
    name: { vi: "Skinexa", en: "Skinexa" }, avatarSrc: "/specialists/skinexa-logo-full-canvas.png" },
] as const);

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/u;
const PLACEHOLDER_SLUG_RE = /^[a-z0-9][a-z0-9-]{1,62}$/u;
const PLACEHOLDER_AVATAR_RE = /^\/(specialists\/[A-Za-z0-9._-]{1,120}|api\/matrix\/v1\/look-assets\/[a-f0-9]{64})$/u;
const ALLOWED_DB_KEYS = new Set(["app_id", "slug", "placeholder_version_id", "name", "avatar_src", "updated_at"]);

/** Freshness window for `atum.app_catalog_placeholders_read()` cache, matching `app-registry.ts`. */
export const ROSTER_PLACEHOLDERS_FRESH_MS = APP_REGISTRY_LISTING_FRESH_MS;
const MAX_PLACEHOLDER_CACHE_KEYS = 8;

type Environment = Record<string, string | undefined>;

export interface ReadRosterPlaceholdersOptions {
  /** Test seam: clock in milliseconds for cache freshness. */
  clock?: () => number;
}

export interface RosterPlaceholdersReadResult {
  source: "bundled" | "database" | "database_cached" | "fallback_empty" | "fallback_error";
  rows: readonly RosterPlaceholderRow[];
}

interface CachedPlaceholderRead {
  at: number;
  empty: boolean;
  rows: readonly RosterPlaceholderRow[];
}

const placeholderCache = new Map<string, CachedPlaceholderRead>();
const inFlightPlaceholderReads = new Map<string, Promise<RosterPlaceholdersReadResult>>();

/** Test seam: clear cached placeholder reads and in-flight deduplication state. */
export function resetRosterPlaceholderCache(): void {
  placeholderCache.clear();
  inFlightPlaceholderReads.clear();
}

function record(value: unknown): Record<string, unknown> | null {
  return value !== null && typeof value === "object" && !Array.isArray(value)
    ? value as Record<string, unknown>
    : null;
}

/**
 * Strictly validate one row returned by `atum.app_catalog_placeholders_read()`.
 * Malformed rows return `null` and are rejected fail-closed.
 */
function parseDbPlaceholderRow(value: unknown): RosterPlaceholderRow | null {
  const row = record(value);
  if (!row) return null;
  for (const key of Object.keys(row)) {
    if (!ALLOWED_DB_KEYS.has(key)) return null;
  }
  const appId = typeof row.app_id === "string" && UUID_RE.test(row.app_id) ? row.app_id : null;
  const slug = typeof row.slug === "string" && PLACEHOLDER_SLUG_RE.test(row.slug) ? row.slug : null;
  const versionId = typeof row.placeholder_version_id === "string" && UUID_RE.test(row.placeholder_version_id)
    ? row.placeholder_version_id
    : null;
  if (!appId || !slug || !versionId || appId === versionId) return null;
  // 0651 accepts digit-leading slugs and a broader UUID shape than the catalog wire.
  const wire = AppDescriptorSchema.shape;
  if (!wire.app.safeParse(slug).success || !wire.app_id.safeParse(appId).success
    || !wire.app_version_id.safeParse(versionId).success) return null;

  const name = record(row.name);
  if (!name) return null;
  const nameKeys = Object.keys(name);
  if (nameKeys.length !== 2 || !Object.hasOwn(name, "vi") || !Object.hasOwn(name, "en")) return null;
  const vi = name.vi;
  const en = name.en;
  if (typeof vi !== "string" || vi.trim().length === 0 || vi.length > 1000) return null;
  if (typeof en !== "string" || en.trim().length === 0 || en.length > 1000) return null;

  let avatarSrc: string | null;
  if (row.avatar_src === null) {
    avatarSrc = null;
  } else if (typeof row.avatar_src === "string"
    && PLACEHOLDER_AVATAR_RE.test(row.avatar_src)
    && !row.avatar_src.includes("..")) {
    avatarSrc = row.avatar_src;
  } else {
    return null;
  }

  return Object.freeze({
    app: slug,
    app_id: appId,
    app_version_id: versionId,
    name: Object.freeze({ vi, en }),
    avatarSrc,
  });
}

function validateDbPlaceholderRows(data: readonly unknown[]): readonly RosterPlaceholderRow[] {
  const validated: RosterPlaceholderRow[] = [];
  const seenAppIds = new Set<string>();
  const seenSlugs = new Set<string>();
  const seenVersionIds = new Set<string>();

  for (const item of data) {
    const parsed = parseDbPlaceholderRow(item);
    if (!parsed
      || seenAppIds.has(parsed.app_id)
      || seenSlugs.has(parsed.app)
      || seenVersionIds.has(parsed.app_version_id)
      || seenVersionIds.has(parsed.app_id)
      || seenAppIds.has(parsed.app_version_id)) {
      console.warn("[apps] catalog_placeholder_row_invalid");
      continue;
    }
    seenAppIds.add(parsed.app_id);
    seenSlugs.add(parsed.app);
    seenVersionIds.add(parsed.app_version_id);
    validated.push(parsed);
  }
  return Object.freeze(validated);
}

function placeholderCacheKey(mode: "shadow" | "enforce", environment: Environment): string {
  const trust = parseAppRegistryTrustConfig(environment.ATUM_APP_REGISTRY_TRUST);
  return JSON.stringify([trust.ok ? trust.config.project : "", mode, trust.ok ? trust.generation : ""]);
}

/**
 * Read the effective placeholder row list for the catalog listing:
 *
 * - `off` (and `invalid`): returns `ROSTER_PLACEHOLDER_APPS` without reading the DB
 *   (byte-for-byte parity in `off`; `listRegisteredApps` fails closed on `invalid`).
 * - `shadow` / `enforce`: reads `atum.app_catalog_placeholders_read()` with a 15 s
 *   TTL cache and in-flight deduplication keyed by `(project, mode, trust_generation)`.
 *   Falls back to `ROSTER_PLACEHOLDER_APPS` ONLY when the table is empty or the read
 *   fails. Malformed rows in a populated table are rejected fail-closed.
 */
export async function readRosterPlaceholders(
  service: SupabaseClient | null,
  environment: Environment = process.env,
  options: ReadRosterPlaceholdersOptions = {},
): Promise<RosterPlaceholdersReadResult> {
  const mode = appRegistryMode(environment);
  if (mode === "off" || mode === "invalid") {
    return { source: "bundled", rows: ROSTER_PLACEHOLDER_APPS };
  }
  if (!service) {
    console.warn("[apps] catalog_placeholders_read_failed fallback=bundled");
    return { source: "fallback_error", rows: ROSTER_PLACEHOLDER_APPS };
  }

  const clock = options.clock ?? Date.now;
  const now = clock();
  const key = placeholderCacheKey(mode, environment);
  const cached = placeholderCache.get(key);
  const age = cached ? now - cached.at : Number.POSITIVE_INFINITY;
  if (cached && age >= 0 && age < ROSTER_PLACEHOLDERS_FRESH_MS) {
    return cached.empty
      ? { source: "fallback_empty", rows: ROSTER_PLACEHOLDER_APPS }
      : { source: "database_cached", rows: cached.rows };
  }

  const inFlight = inFlightPlaceholderReads.get(key);
  if (inFlight) return inFlight;

  const pending = (async (): Promise<RosterPlaceholdersReadResult> => {
    try {
      const { data, error } = await service.schema("atum").rpc("app_catalog_placeholders_read");
      if (error || !Array.isArray(data)) {
        console.warn("[apps] catalog_placeholders_read_failed fallback=bundled");
        return { source: "fallback_error", rows: ROSTER_PLACEHOLDER_APPS };
      }
      const fetchedAt = clock();
      if (data.length === 0) {
        console.warn("[apps] catalog_placeholders_empty fallback=bundled");
        if (!placeholderCache.has(key) && placeholderCache.size >= MAX_PLACEHOLDER_CACHE_KEYS) {
          placeholderCache.clear();
        }
        placeholderCache.set(key, { at: fetchedAt, empty: true, rows: ROSTER_PLACEHOLDER_APPS });
        return { source: "fallback_empty", rows: ROSTER_PLACEHOLDER_APPS };
      }
      const rows = validateDbPlaceholderRows(data);
      if (!placeholderCache.has(key) && placeholderCache.size >= MAX_PLACEHOLDER_CACHE_KEYS) {
        placeholderCache.clear();
      }
      placeholderCache.set(key, { at: fetchedAt, empty: false, rows });
      return { source: "database", rows };
    } catch {
      console.warn("[apps] catalog_placeholders_read_failed fallback=bundled");
      return { source: "fallback_error", rows: ROSTER_PLACEHOLDER_APPS };
    }
  })();

  inFlightPlaceholderReads.set(key, pending);
  try {
    return await pending;
  } finally {
    // A synchronous schema/rpc error can settle the promise before it is installed.
    if (inFlightPlaceholderReads.get(key) === pending) inFlightPlaceholderReads.delete(key);
  }
}

/**
 * How many placeholder rows this policy can append: an upper bound the listing reserves
 * out of the 100-entry catalog budget before it reads anything. Pass the same resolved
 * placeholder row list that `rosterPlaceholderApps` consumes so the budget matches.
 */
export function rosterPlaceholderCount(
  policy: RosterPolicy | undefined,
  placeholders: readonly RosterPlaceholderRow[] = ROSTER_PLACEHOLDER_APPS,
): number {
  return placeholders.filter(placeholder =>
    rosterPolicyEntry(policy, "app", placeholder.app_id)?.roster_state === "coming_soon").length;
}

function resolvePlaceholderRegistration(
  placeholder: RosterPlaceholderRow,
  resolvedRegistrations: ReadonlyMap<string, AppRegistration> | undefined,
  bundledBySlug: ReadonlyMap<string, AppRegistration>,
): AppRegistration | null {
  // Prefer a DB-pin-selected registration when provided (Guardrail G7); otherwise
  // fall back to the active bundled registration (never unpinned staged bytes).
  // A slug match with a different app id must not move metadata across app identities.
  const candidate = resolvedRegistrations?.get(placeholder.app) ?? bundledBySlug.get(placeholder.app);
  return candidate?.appId === placeholder.app_id ? candidate : null;
}

/**
 * Content-addressed `/api/matrix/v1/look-assets/<64-hex>` icon digests needed by
 * coming-soon placeholders in this listing, so `readListingAppIcons` can check them
 * in the same single batched `atum.look_assets_exist` call.
 */
export function rosterPlaceholderIconDigests(
  policy: RosterPolicy | undefined,
  placeholders: readonly RosterPlaceholderRow[] = ROSTER_PLACEHOLDER_APPS,
  environment: Environment = process.env,
  resolvedRegistrations?: ReadonlyMap<string, AppRegistration>,
): string[] {
  const bundledBySlug = new Map(appRegistrations(environment).map(registration => [registration.specialist.id, registration]));
  const digests: string[] = [];
  for (const placeholder of placeholders) {
    const entry = rosterPolicyEntry(policy, "app", placeholder.app_id);
    if (!entry || entry.roster_state !== "coming_soon") continue;
    const registration = resolvePlaceholderRegistration(placeholder, resolvedRegistrations, bundledBySlug);
    const avatarSrc = registration ? registration.specialist.avatarSrc : placeholder.avatarSrc;
    const digest = lookAssetPathDigest(avatarSrc);
    if (digest !== null) digests.push(digest);
  }
  return digests;
}

/**
 * Append the presentation-only rows the owner's audience may see. A row exists
 * only while that audience's explicitly written policy says `coming_soon`;
 * `available` suppresses it rather than falsely claiming executable availability.
 */
export function rosterPlaceholderApps(
  policy: RosterPolicy | undefined,
  publicOrigin: string,
  publicDirectory = join(process.cwd(), "public"),
  environment: Environment = process.env,
  resolvedRegistrations?: ReadonlyMap<string, AppRegistration>,
  placeholders: readonly RosterPlaceholderRow[] = ROSTER_PLACEHOLDER_APPS,
  publishedIcons?: PublishedAppIcons,
): AppDescriptor[] {
  const apps: AppDescriptor[] = [];
  // The bundled entries are the legacy seed (plan 2.6): metadata for an unpinned placeholder,
  // such as Skinexa before activation. A resolved registration always wins.
  const registrations = new Map(appRegistrations(environment).map(registration => [registration.specialist.id, registration]));
  for (const placeholder of placeholders) {
    const entry = rosterPolicyEntry(policy, "app", placeholder.app_id);
    if (!entry || entry.roster_state !== "coming_soon") continue;
    const registration = resolvePlaceholderRegistration(placeholder, resolvedRegistrations, registrations);
    const name = registration?.presentation?.name ?? (registration
      ? { vi: registration.specialist.name, en: registration.specialist.name }
      : placeholder.name);
    const subtitle = registration
      ? registration.presentation?.subtitle === undefined
        ? registration.specialist.subtitle
        : registration.presentation.subtitle
      : null;
    const description = registration
      ? registration.presentation?.description === undefined
        ? registration.specialist.bio?.description ?? null
        : registration.presentation.description
      : null;
    const avatarSrc = registration ? registration.specialist.avatarSrc : placeholder.avatarSrc;
    apps.push({
      app: placeholder.app,
      app_id: placeholder.app_id,
      app_version_id: placeholder.app_version_id,
      name,
      subtitle,
      description,
      icon: resolveAppIcon({
        app: placeholder.app,
        appId: placeholder.app_id,
        avatarSrc,
        publicOrigin,
        publicDirectory,
        published: publishedIcons,
      }),
      accent: null,
      affiliation: null,
      verified: false,
      verification: null,
      availability: "unavailable",
      roster_default: entry.roster_default,
      roster_order: entry.roster_order,
      roster_state: "coming_soon",
      supported_modes: [],
      matrix_room_context: null,
      bot: null,
      has_surface: false,
      has_history: false,
      link: { mode: "none", state: "never_linked" },
    });
  }
  return apps;
}
