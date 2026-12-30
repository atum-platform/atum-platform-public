// Atum's production Supabase plane. Re-pointed 2026-08-17 by the cutover ruling in
// docs/operations/atum-prod-closed-beta-cutover.md: `atum-prod` (fixtureprojectref000) is
// Atum's live plane. The previous value (fixtureprojectref001) is Moon's production database,
// which Atum must not send production traffic to.
export const ATUM_PRODUCTION_SUPABASE_PROJECT_REF = "fixtureprojectref000";
export const ATUM_STAGING_VERCEL_PROJECT_ID = "prj_AAAAAAAAAAAAAAAAAAAAAAAAAAAA";

function projectRefFromUrl(rawUrl: string): string | null {
  try {
    const url = new URL(rawUrl);
    const match = url.hostname.match(/^([a-z0-9]+)\.supabase\.co$/i);
    return match?.[1]?.toLowerCase() ?? null;
  } catch {
    return null;
  }
}

function projectRefFromJwt(key: string): string | null {
  const payload = key.split(".")[1];
  if (!payload) return null;
  try {
    const normalized = payload.replace(/-/g, "+").replace(/_/g, "/");
    const padded = normalized.padEnd(Math.ceil(normalized.length / 4) * 4, "=");
    const parsed = JSON.parse(atob(padded)) as { ref?: unknown };
    return typeof parsed.ref === "string" ? parsed.ref.toLowerCase() : null;
  } catch {
    return null;
  }
}

function isHostedProduction(): boolean {
  const explicitEnvironment = process.env.NEXT_PUBLIC_ATUM_DEPLOYMENT_ENV
    || process.env.ATUM_ENVIRONMENT;
  if (process.env.VERCEL_ENV === "production") {
    const projectId = process.env.NEXT_PUBLIC_ATUM_VERCEL_PROJECT_ID
      || process.env.VERCEL_PROJECT_ID;
    return !(
      explicitEnvironment === "staging"
      && projectId === ATUM_STAGING_VERCEL_PROJECT_ID
    );
  }
  if (explicitEnvironment) return explicitEnvironment === "production";
  return false;
}

export function assertSupabaseProjectAlignment(url: string, key: string): string {
  const urlRef = projectRefFromUrl(url);
  if (!urlRef) {
    try {
      const hostname = new URL(url).hostname;
      const loopback = hostname === "localhost" || hostname === "127.0.0.1" || hostname === "::1";
      if (loopback && !isHostedProduction()) return "local";
    } catch {
      // Fall through to the same non-disclosing configuration error.
    }
    throw new Error("Invalid Supabase project URL");
  }

  const keyRef = projectRefFromJwt(key);
  if (keyRef && keyRef !== urlRef) {
    throw new Error("Supabase URL and key belong to different projects");
  }
  if (isHostedProduction() && urlRef !== ATUM_PRODUCTION_SUPABASE_PROJECT_REF) {
    throw new Error("Atum production must use the canonical shared Supabase project");
  }
  return urlRef;
}

export function getSupabaseConfig() {
  const url = process.env.NEXT_PUBLIC_SUPABASE_URL;
  const anonKey = process.env.NEXT_PUBLIC_SUPABASE_ANON_KEY;

  if (!url || !anonKey) {
    return null;
  }

  assertSupabaseProjectAlignment(url, anonKey);
  return { url, anonKey };
}
