import {
  masAuthority,
  matrixAuthorityConfig,
  type MasAuthority,
  type MatrixAuthorityConfig,
} from "./matrix-authority.ts";

/**
 * Exact `process.env` keys read by `matrixAuthorityConfig` (including `optionalAudienceClients`
 * and `matrixBrowserConfig`). Comparing this fixed tuple by string identity avoids re-parsing
 * URLs, re-running regex validation, and serializing secrets via `JSON.stringify` on every
 * request while preserving instant invalidation whenever any env var rotates or is stubbed in tests.
 */
export const AUTHORITY_ENV_KEYS = [
  "ATUM_MATRIX_DOMAIN_ENABLED",
  "ATUM_MATRIX_ISSUER",
  "ATUM_MATRIX_NATIVE_CLIENT_ID",
  "ATUM_MATRIX_INTROSPECTION_CLIENT_ID",
  "ATUM_MATRIX_INTROSPECTION_CLIENT_SECRET",
  "ATUM_MATRIX_OPERATOR_CLIENT_ID",
  "ATUM_MATRIX_OPERATOR_CLIENT_SECRET",
  "ATUM_MATRIX_ADMIN_BASE_URL",
  "ATUM_MATRIX_PROFILE_BASE_URL",
  "ATUM_MATRIX_ADMIN_ACCESS_CLIENT_ID",
  "ATUM_MATRIX_ADMIN_ACCESS_CLIENT_SECRET",
  "ATUM_MATRIX_ROOM_VERIFIER_ACCESS_TOKEN",
  "ATUM_ACCOUNT_DELETION_SYNAPSE_ADMIN_TOKEN",
  "ATUM_MATRIX_IOS_BINDING_ENABLED",
  "ATUM_MATRIX_IOS_DOMAIN_CLIENT_ID",
  "ATUM_MATRIX_IOS_MATRIX_CLIENT_ID",
  "ATUM_MATRIX_IOS_COMBINED_CLIENT_ID",
  "ATUM_MATRIX_MAC_COMBINED_CLIENT_ID",
  "ATUM_MATRIX_BROWSER_COMBINED_CLIENT_ID",
  "ATUM_MATRIX_BROWSER_CLIENT_ID",
  "ATUM_MATRIX_BROWSER_MATRIX_CLIENT_ID",
  "ATUM_MATRIX_DRIVE_COMPANION_CLIENT_ID",
  "ATUM_MATRIX_BROWSER_ORIGINS",
] as const;

function sameStringArray(a: readonly string[] | undefined, b: readonly string[] | undefined): boolean {
  if (a === b) return true;
  if (!a || !b || a.length !== b.length) return false;
  for (let i = 0; i < a.length; i++) {
    if (a[i] !== b[i]) return false;
  }
  return true;
}

function sameOptionalRecord(
  a: Readonly<Record<string, string | undefined>> | undefined,
  b: Readonly<Record<string, string | undefined>> | undefined,
): boolean {
  if (a === b) return true;
  if (!a || !b) return false;
  const aKeys = Object.keys(a);
  const bKeys = Object.keys(b);
  if (aKeys.length !== bKeys.length) return false;
  for (const key of aKeys) {
    if (a[key] !== b[key]) return false;
  }
  return true;
}

/**
 * Compares two `MatrixAuthorityConfig` objects field-by-field without serializing
 * secrets into a heap string via `JSON.stringify`.
 */
function sameMatrixAuthorityConfig(a: MatrixAuthorityConfig, b: MatrixAuthorityConfig): boolean {
  if (a === b) return true;
  const aRec = a as unknown as Record<string, unknown>;
  const bRec = b as unknown as Record<string, unknown>;
  const aKeys = Object.keys(aRec);
  const bKeys = Object.keys(bRec);
  if (aKeys.length !== bKeys.length) return false;
  for (const key of aKeys) {
    const left = aRec[key];
    const right = bRec[key];
    if (left === right) continue;
    if (Array.isArray(left) && Array.isArray(right)) {
      if (!sameStringArray(left as string[], right as string[])) return false;
      continue;
    }
    if (left && right && typeof left === "object" && typeof right === "object") {
      if (!sameOptionalRecord(
        left as Record<string, string | undefined>,
        right as Record<string, string | undefined>,
      )) return false;
      continue;
    }
    return false;
  }
  return true;
}

let authorityCache:
  | { env: readonly (string | undefined)[]; config: MatrixAuthorityConfig | null }
  | undefined;

let sharedMas: { config: MatrixAuthorityConfig; mas: MasAuthority } | undefined;

export function cachedMatrixAuthorityConfig(
  env: Record<string, string | undefined> = process.env,
): MatrixAuthorityConfig | null {
  if (env !== process.env) {
    try { return matrixAuthorityConfig(env); } catch { return null; }
  }
  if (authorityCache) {
    let matches = true;
    for (let i = 0; i < AUTHORITY_ENV_KEYS.length; i++) {
      if (process.env[AUTHORITY_ENV_KEYS[i]!] !== authorityCache.env[i]) {
        matches = false;
        break;
      }
    }
    if (matches) return authorityCache.config;
  }
  const snapshot = AUTHORITY_ENV_KEYS.map((key) => process.env[key]);
  let config: MatrixAuthorityConfig | null = null;
  try { config = matrixAuthorityConfig(process.env); } catch { config = null; }
  authorityCache = { env: snapshot, config };
  if (!config) {
    sharedMas = undefined;
  }
  return config;
}

/**
 * Process-wide config-keyed `MasAuthority` singleton (S1 / Reliability R6).
 * Shared across `matrix-domain-server`, `admin-mas-auth`, `company-base-mac`,
 * `agent-home-publication-runtime`, `company-s2-session-withdrawal-runtime`,
 * `app-bots/room-verifier-canary`, `owner-bearer-startup`, and `instrumentation-node`.
 *
 * Rotates automatically whenever any field of `MatrixAuthorityConfig` changes
 * without ever serializing secrets into cache keys.
 */
export function sharedMasAuthority(config: MatrixAuthorityConfig): MasAuthority {
  if (!sharedMas || !sameMatrixAuthorityConfig(sharedMas.config, config)) {
    sharedMas = { config, mas: masAuthority(config) };
  }
  return sharedMas.mas;
}

/** Drops the cached process-wide MAS client (e.g. when configuration turns off or rotates). */
export function resetSharedMasAuthority(): void {
  sharedMas = undefined;
}

/** Drops both cached config and MAS client (for test isolation when authority helpers are mocked). */
export function clearSharedMasAuthorityCache(): void {
  authorityCache = undefined;
  sharedMas = undefined;
}
