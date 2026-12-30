import "server-only";

import type { SupabaseClient } from "@supabase/supabase-js";

import {
  configuredAppRegistration,
  resolveAppRegistration,
  type AppRegistrationResolution,
} from "./app-registration";
import { appIdentityBySlug, appRegistrationResolution, listRegisteredApps, type ListedApp } from "./app-registry";
import {
  readAppLinkStateWithAppAvailability,
  type AppLinkPublicState,
  type AppLinkStateError,
} from "./app-link-state";

const APP_SLUG_PATTERN = /^[a-z][a-z0-9_-]{0,63}$/u;
const UUID_PATTERN = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/iu;

export interface ConnectableAppInfo {
  slug: string;
  appId: string;
  displayName: string;
}

/**
 * A listed app's resolution: the listing's own verified resolution in `enforce`, otherwise
 * the slug resolved exactly as before (`resolveAppRegistration`, which existing tests stub).
 */
async function listedResolution(
  listed: ListedApp, service: SupabaseClient, environment: Record<string, string | undefined>,
): Promise<AppRegistrationResolution> {
  return listed.resolution ? appRegistrationResolution(listed.resolution) : resolveAppRegistration(listed.slug, service, environment);
}

/**
 * Resolve connectable apps from the listing (plan 2.6): the bundled entries with the mode
 * `off`, the verified snapshot in `enforce`, each through the DB-pin-selected registration
 * (Guardrail G7). Fails closed on any lookup outage.
 */
export async function resolveConnectableApps(
  service: SupabaseClient,
  environment: Record<string, string | undefined> = process.env,
): Promise<{ status: "ready"; apps: ConnectableAppInfo[] } | { status: "temporarily_unavailable" }> {
  const listing = await listRegisteredApps(service, environment);
  if (listing.status !== "ready" || listing.unavailable > 0) return { status: "temporarily_unavailable" };
  const resolved = await Promise.all(listing.apps.map(listed => listedResolution(listed, service, environment)));
  const apps: ConnectableAppInfo[] = [];
  for (const item of resolved) {
    if (item.status === "temporarily_unavailable") return { status: "temporarily_unavailable" };
    if (item.status === "ready" && item.registration.connection !== null) {
      apps.push({
        slug: item.registration.specialist.id,
        appId: item.appId,
        displayName: item.registration.specialist.name,
      });
    }
  }
  return { status: "ready", apps };
}

/**
 * Resolve one connectable app from the DB-pin-selected registration via `resolveAppRegistration`
 * (Guardrail G7). Withdrawal uses `resolveDisconnectableApp`, never this capability check.
 */
export async function resolveConnectableApp(
  value: string,
  service: SupabaseClient,
  environment: Record<string, string | undefined> = process.env,
): Promise<
  | { status: "ready"; app: ConnectableAppInfo }
  | { status: "not_found" | "temporarily_unavailable" }
> {
  const slug = appSlug(value);
  if (slug === null) return { status: "not_found" };
  const resolved = await resolveAppRegistration(slug, service, environment);
  if (resolved.status === "temporarily_unavailable") return { status: "temporarily_unavailable" };
  if (resolved.status === "ready") {
    if (resolved.registration.connection === null) return { status: "not_found" };
    return {
      status: "ready",
      app: {
        slug: resolved.registration.specialist.id,
        appId: resolved.appId,
        displayName: resolved.registration.specialist.name,
      },
    };
  }
  return { status: "not_found" };
}

export interface MemberIdentityAppEntry extends ConnectableAppInfo {
  state: AppLinkPublicState;
}

/**
 * Resolve the authenticated member's identity app inventory (Guardrail G7).
 * Includes every app whose DB-pin-selected registration declares `connection !== null`,
 * PLUS any known app where the member still holds an existing `linked` state
 * even if a successor registration set `connection: null` or is temporarily unavailable.
 * The listing determines connectability only. Read current identities independently:
 * off/shadow, a cache hit, or the catalog budget may all exclude a linked app.
 * The owner RPC projects settled authority independently of app activity.
 */
export async function resolveMemberIdentityApps(
  userId: string,
  service: SupabaseClient,
  environment: Record<string, string | undefined> = process.env,
): Promise<
  | { status: "ready"; apps: MemberIdentityAppEntry[] }
  | { status: "error"; error: AppLinkStateError }
  | { status: "temporarily_unavailable" }
> {
  const connectable = await resolveConnectableApps(service, environment);
  if (connectable.status !== "ready") return connectable;
  if (!UUID_PATTERN.test(userId)) return { status: "error", error: "link_state_unavailable" };
  try {
    const { data, error } = await service.schema("atum").rpc("app_owner_link_states", { target_user_id: userId });
    if (!error && record(data) && data.reason === "membership_inactive") return { status: "error", error: "membership_inactive" };
    if (error || !Array.isArray(data)) return { status: "temporarily_unavailable" };
    const states = new Map<string, AppLinkPublicState>();
    for (const row of data) {
      if (!record(row) || typeof row.app_id !== "string" || !UUID_PATTERN.test(row.app_id) || states.has(row.app_id)
        || (row.state !== "linked" && row.state !== "unlinked" && row.state !== "never_linked")) {
        return { status: "temporarily_unavailable" };
      }
      states.set(row.app_id, row.state);
    }
    const apps: MemberIdentityAppEntry[] = connectable.apps.map(app => {
      const state = states.get(app.appId) ?? "never_linked";
      states.delete(app.appId);
      return { ...app, state };
    });
    // Fetch public labels only for this owner's links outside the catalog.
    const missing = [...states].filter(([, state]) => state === "linked").map(([id]) => id);
    for (let i = 0; i < missing.length; i += 50) {
      const ids = missing.slice(i, i + 50);
      const labels = await service.schema("atum").from("apps").select("id,slug,display_name").in("id", ids);
      if (labels.error || !Array.isArray(labels.data)) return { status: "temporarily_unavailable" };
      const pending = new Set(ids);
      for (const row of labels.data) {
        if (!row || !pending.delete(row.id) || typeof row.slug !== "string" || typeof row.display_name !== "string") {
          return { status: "temporarily_unavailable" };
        }
        apps.push({ appId: row.id, slug: row.slug, displayName: row.display_name, state: "linked" });
      }
      if (pending.size) return { status: "temporarily_unavailable" };
    }
    return { status: "ready", apps };
  } catch {
    return { status: "temporarily_unavailable" };
  }
}

/**
 * Resolve one app for member withdrawal (`POST /api/identity/apps/[app]/disconnect`).
 * Derives withdrawal eligibility from the authenticated member's lifecycle state and
 * invariant `appId` so removing `connection` in a successor registration never blocks
 * withdrawing an existing link (Guardrail G7).
 */
export async function resolveDisconnectableApp(
  value: string,
  userId: string,
  service: SupabaseClient,
  environment: Record<string, string | undefined> = process.env,
): Promise<
  | { status: "ready"; app: ConnectableAppInfo }
  | { status: "error"; error: AppLinkStateError }
  | { status: "not_found" | "temporarily_unavailable" }
> {
  const slug = appSlug(value);
  if (slug === null) return { status: "not_found" };
  // Withdrawal follows identity, never the active catalog or the listing cache (plan 2.6):
  // a link to a disabled, feature-removed or withdrawn app can still be withdrawn.
  const identity = await appIdentityBySlug(slug, service, environment);
  if (identity.status === "unavailable") return { status: "temporarily_unavailable" };
  if (identity.status === "missing") return { status: "not_found" };
  const { appId, source, status, hasPin } = identity.value;
  const ready = { status: "ready" as const, app: { slug, appId, displayName: slug } };
  // 0135 hides disabled links from status, but the idempotent disconnect RPC still
  // checks the owner and cancels pending browser/launch work under the identity lock.
  if (source === "database" && (status === "disabled" || !hasPin)) return ready;
  const link = await readAppLinkStateWithAppAvailability(userId, service, appId);
  if ("error" in link) return { status: "error", error: link.error };
  if (link.state !== "never_linked") return ready;

  // Only a first, never-linked request needs the legacy connectability policy.
  const resolved = await resolveAppRegistration(slug, service, environment);
  if (resolved.status === "temporarily_unavailable") return { status: "temporarily_unavailable" };
  if (resolved.status === "ready") {
    if (resolved.appId !== appId) return { status: "temporarily_unavailable" };
    return resolved.registration.connection === null ? { status: "not_found" } : ready;
  }
  const legacy = legacyEntry(slug, appId, environment);
  if (legacy === undefined) return { status: "temporarily_unavailable" };
  return legacy?.connection === null ? { status: "not_found" } : ready;
}

export async function resolveAppConnectRolloutEnabled(
  app: string,
  _userId: string,
  service: SupabaseClient,
  environment: Record<string, string | undefined> = process.env,
): Promise<{ status: "ready"; enabled: boolean } | { status: "temporarily_unavailable" }> {
  const slug = appSlug(app);
  if (slug === null) return { status: "ready", enabled: false };
  const resolved = await resolveAppRegistration(slug, service, environment);
  if (resolved.status === "temporarily_unavailable") return { status: "temporarily_unavailable" };
  return { status: "ready", enabled: resolved.status === "ready" && resolved.registration.connection != null };
}

export type AppConnectionError = "membership_inactive" | "link_state_unavailable";

function record(value: unknown): value is Record<string, unknown> {
  return value !== null && typeof value === "object" && !Array.isArray(value);
}

/** Resolve only app slugs with a deliberately provisioned public connect lane. */
export function appSlug(value: string): string | null {
  const slug = value.trim().toLowerCase();
  return APP_SLUG_PATTERN.test(slug) ? slug : null;
}

/**
 * The bundled legacy entry for an identity, as a hint only: `null` when the app has none (a
 * database-only app), `undefined` when the bundled data cannot be read. An entry under the
 * same slug with a different app id is no hint at all.
 */
function legacyEntry(slug: string, appId: string, environment: Record<string, string | undefined>) {
  try {
    const entry = configuredAppRegistration(slug, environment);
    return entry && entry.appId === appId ? entry : null;
  } catch {
    return undefined;
  }
}

/**
 * Invoke the service-only member withdrawal wrapper and project only its public
 * state. Internal authority reasons and identity material never reach a route.
 */
export async function disconnectAppAccount(
  userId: string,
  service: SupabaseClient,
  appId: string,
): Promise<{ state: "never_linked" | "unlinked" } | { error: AppConnectionError }> {
  if (!UUID_PATTERN.test(userId) || !UUID_PATTERN.test(appId)) {
    return { error: "link_state_unavailable" };
  }

  try {
    const { data, error } = await service.schema("atum").rpc("member_disconnect_app_account", {
      target_user_id: userId,
      target_app_id: appId,
    });
    if (error || !record(data) || typeof data.state !== "string") {
      return { error: "link_state_unavailable" };
    }
    if (data.state === "never_linked" || data.state === "unlinked") {
      return { state: data.state };
    }
    if (data.state === "unavailable" && data.reason === "membership_inactive") {
      return { error: "membership_inactive" };
    }
    return { error: "link_state_unavailable" };
  } catch {
    return { error: "link_state_unavailable" };
  }
}
