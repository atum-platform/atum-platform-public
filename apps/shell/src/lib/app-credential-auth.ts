import "server-only";

import type { SupabaseClient } from "@supabase/supabase-js";
import { identifyInboundAppCredential, sha256Hex, type CredentialSource } from "./app-credentials";

export type AuthenticatedApp = {
  appId: string;
  source: CredentialSource | "database";
};

export type AuthenticatedDatabaseApp = AuthenticatedApp & {
  appUuid: string;
  credentialId: string;
  scopes: string[];
};

const MAX_WARNED_LEGACY_CREDENTIALS = 256;
const LAST_USED_DEBOUNCE_MS = 60_000;
const MAX_LAST_USED_CACHE_ENTRIES = 1_024;

const warnedLegacyCredentials = new Set<string>();
const lastUsedWriteAt = new Map<string, number>();
let cachedNextAfter: typeof import("next/server").after | undefined;

export function noteLegacyCredentialUse(direction: "platform_to_app" | "app_to_platform", appId: string) {
  const key = `${direction}:${appId}`;
  if (warnedLegacyCredentials.has(key)) return;
  if (warnedLegacyCredentials.size >= MAX_WARNED_LEGACY_CREDENTIALS) {
    const oldest = warnedLegacyCredentials.keys().next().value;
    if (oldest !== undefined) warnedLegacyCredentials.delete(oldest);
  }
  warnedLegacyCredentials.add(key);
  console.warn("atum_legacy_app_credential_used", { direction, app_id: appId });
}

async function scheduleLastUsedUpdate(service: SupabaseClient, credentialId: string, nowIso: string, nowMs: number) {
  const previous = lastUsedWriteAt.get(credentialId);
  if (previous !== undefined && nowMs - previous < LAST_USED_DEBOUNCE_MS) return;
  if (lastUsedWriteAt.size >= MAX_LAST_USED_CACHE_ENTRIES) {
    const oldest = lastUsedWriteAt.keys().next().value;
    if (oldest !== undefined) lastUsedWriteAt.delete(oldest);
  }
  lastUsedWriteAt.set(credentialId, nowMs);
  const write = async () => {
    try {
      await service.schema("atum").from("app_service_credentials").update({ last_used_at: nowIso }).eq("id", credentialId);
    } catch {
      // Authentication has already succeeded; last-use telemetry is best effort.
    }
  };
  // Import `next/server` lazily only when Next.js has installed globalThis.AsyncLocalStorage,
  // avoiding Next.js's FakeAsyncLocalStorage invariant at module load time in non-Next tests.
  if (typeof (globalThis as { AsyncLocalStorage?: unknown }).AsyncLocalStorage === "function") {
    try {
      cachedNextAfter ??= (await import("next/server")).after;
      cachedNextAfter(write);
      return;
    } catch {
      // Outside a Next.js request lifecycle; fall back to detached write.
    }
  }
  void write();
}

/**
 * Database credentials are authoritative once provisioned. Directional env
 * credentials support the deploy overlap; the v0 map is accepted last and
 * emits a structured warning so operators know when it is safe to revoke.
 */
export async function authenticateInboundApp(
  service: SupabaseClient,
  bearer: string,
  requiredScope: string,
): Promise<AuthenticatedApp | null> {
  if (!bearer) return null;
  const databaseApp = await lookupDatabaseInboundApp(service, bearer);
  if (databaseApp === null) return null;
  if (databaseApp) {
    return databaseApp.scopes.includes(requiredScope) ? databaseApp : null;
  }

  const configured = identifyInboundAppCredential(bearer, process.env, requiredScope);
  if (!configured) return null;
  if (configured.source === "legacy") noteLegacyCredentialUse("app_to_platform", configured.appId);
  return configured;
}

export async function authenticateDatabaseInboundApp(
  service: SupabaseClient,
  bearer: string,
): Promise<AuthenticatedDatabaseApp | null> {
  return (await lookupDatabaseInboundApp(service, bearer)) ?? null;
}

// Only a successful lookup with no provisioned row permits deploy-time overlap.
// Reject an inactive credential, disabled app or failed join authoritatively.
async function lookupDatabaseInboundApp(
  service: SupabaseClient,
  bearer: string,
): Promise<AuthenticatedDatabaseApp | null | undefined> {
  if (!bearer) return null;
  const nowMs = Date.now();
  const now = new Date(nowMs).toISOString();
  const atum = service.schema("atum");
  const { data: credential, error } = await atum
    .from("app_service_credentials")
    .select("id, app_id, scopes, not_before, expires_at, revoked_at, apps!inner(slug, status)")
    .eq("direction", "app_to_platform")
    .eq("secret_hash", sha256Hex(bearer))
    .maybeSingle();

  if (error) return null;
  if (credential) {
    const scopes = Array.isArray(credential.scopes) ? credential.scopes.filter((scope): scope is string => typeof scope === "string") : [];
    const active = !credential.revoked_at
      && Date.parse(credential.not_before) <= nowMs
      && (!credential.expires_at || Date.parse(credential.expires_at) > nowMs);
    if (!active) return null;
    const embedded = (credential as { apps?: unknown }).apps;
    let app: { slug?: unknown; status?: unknown } | null = null;
    if (embedded !== undefined) {
      const candidate = Array.isArray(embedded) ? embedded[0] : embedded;
      app = candidate && typeof candidate === "object" ? candidate as { slug?: unknown; status?: unknown } : null;
    } else {
      const { data: fallbackApp, error: appError } = await atum.from("apps").select("slug, status").eq("id", credential.app_id).maybeSingle();
      if (appError) return null;
      app = fallbackApp;
    }
    if (!app || app.status !== "active" || typeof app.slug !== "string") return null;
    await scheduleLastUsedUpdate(service, credential.id, now, nowMs);
    return {
      appId: app.slug,
      appUuid: credential.app_id,
      credentialId: credential.id,
      scopes,
      source: "database",
    };
  }
  return undefined;
}
