import { createPublicKey, verify as verifySignature, type JsonWebKey } from "node:crypto";

/**
 * The signature half of the deletion reauthentication (spec/account-deletion/v1 §3.2): does this
 * ID token carry a valid signature from MAS's current JWKS? Every claim (issuer, audience, subject,
 * nonce, auth_time, expiry) is checked by the database in `atum.account_deletion_request`, so the
 * facts and the nonce consumption sit in one transaction. `unavailable` means the keys could not be
 * read: the request then changes nothing (503).
 *
 * Only RS256 and ES256 are accepted; `none` and every symmetric algorithm are refused before any key
 * is touched. node:crypto only, no new dependency.
 */
export type IdTokenSignature = "valid" | "invalid" | "unavailable";
export interface IdTokenVerification { signature: IdTokenSignature; claims: Record<string, unknown> | null }
export interface MasJwks { keys(refresh?: boolean): Promise<readonly JsonWebKey[]> }

const ALGORITHMS = {
  RS256: { kty: "RSA", dsaEncoding: undefined },
  ES256: { kty: "EC", crv: "P-256", dsaEncoding: "ieee-p1363" as const },
} as const;
type Algorithm = keyof typeof ALGORITHMS;

const INVALID: IdTokenVerification = { signature: "invalid", claims: null };
const UNAVAILABLE: IdTokenVerification = { signature: "unavailable", claims: null };
const SEGMENT = /^[A-Za-z0-9_-]+$/u;

function decodeJson(segment: string): Record<string, unknown> | null {
  try {
    const value: unknown = JSON.parse(Buffer.from(segment, "base64url").toString("utf8"));
    return value !== null && typeof value === "object" && !Array.isArray(value) ? value as Record<string, unknown> : null;
  } catch { return null; }
}

function candidates(keys: readonly JsonWebKey[], alg: Algorithm, kid: string | undefined): JsonWebKey[] {
  const want = ALGORITHMS[alg];
  return keys.filter((key) => key.kty === want.kty && ("crv" in want ? key.crv === want.crv : true)
    && (key.use === undefined || key.use === "sig") && (key.key_ops === undefined || (Array.isArray(key.key_ops) && key.key_ops.includes("verify"))) && (key.alg === undefined || key.alg === alg)
    && (kid === undefined || key.kid === kid));
}

export async function verifyMasIdToken(jws: string, jwks: MasJwks): Promise<IdTokenVerification> {
  const parts = jws.split(".");
  if (parts.length !== 3 || !parts.every((part) => SEGMENT.test(part))) return INVALID;
  const header = decodeJson(parts[0]!);
  const claims = decodeJson(parts[1]!);
  if (!header || !claims || typeof header.alg !== "string" || !Object.hasOwn(ALGORITHMS, header.alg)
    || (header.kid !== undefined && typeof header.kid !== "string") || header.crit !== undefined) return INVALID;
  const alg = header.alg as Algorithm;
  const kid = header.kid as string | undefined;
  let keys: readonly JsonWebKey[];
  try { keys = await jwks.keys(); } catch { return UNAVAILABLE; }
  let found = candidates(keys, alg, kid);
  // A rotated key: refresh once (the JWKS source bounds how often).
  if (found.length === 0 && kid !== undefined) {
    try { keys = await jwks.keys(true); } catch { return UNAVAILABLE; }
    found = candidates(keys, alg, kid);
  }
  // Without a kid the key must be unambiguous.
  if (found.length === 0 || (kid === undefined && found.length !== 1)) return INVALID;
  const data = Buffer.from(`${parts[0]}.${parts[1]}`, "ascii");
  const signature = Buffer.from(parts[2]!, "base64url");
  for (const jwk of found) {
    try {
      const key = createPublicKey({ key: jwk, format: "jwk" });
      const dsaEncoding = ALGORITHMS[alg].dsaEncoding;
      if (verifySignature("sha256", data, dsaEncoding ? { key, dsaEncoding } : key, signature)) {
        return { signature: "valid", claims };
      }
    } catch { /* an unusable key never validates */ }
  }
  return INVALID;
}

/**
 * MAS's signing keys, from its own discovery document, pinned to the configured issuer: the document
 * must name that issuer and a jwks_uri on the issuer's origin, and no redirect is followed. Cached for
 * five minutes; a forced refresh (an unknown kid) at most once a minute.
 */
export function masJwks(issuer: string, options: { fetch?: typeof fetch; now?: () => number; timeoutMs?: number } = {}): MasJwks {
  const fetcher = options.fetch ?? fetch;
  const now = options.now ?? Date.now;
  const timeoutMs = options.timeoutMs ?? 5000;
  const base = new URL(issuer.endsWith("/") ? issuer : `${issuer}/`);
  let cached: { keys: readonly JsonWebKey[]; at: number } | undefined;
  let pending: Promise<readonly JsonWebKey[]> | undefined;
  const read = async (url: URL): Promise<Record<string, unknown>> => {
    const response = await fetcher(url, { redirect: "error", headers: { accept: "application/json" },
      signal: AbortSignal.timeout(timeoutMs) });
    if (!response.ok) throw new Error("mas_jwks_unavailable");
    const body: unknown = await response.json();
    if (body === null || typeof body !== "object" || Array.isArray(body)) throw new Error("mas_jwks_unavailable");
    return body as Record<string, unknown>;
  };
  const load = async (): Promise<readonly JsonWebKey[]> => {
    const discovery = await read(new URL(".well-known/openid-configuration", base));
    if (discovery.issuer !== issuer || typeof discovery.jwks_uri !== "string") throw new Error("mas_jwks_unavailable");
    const jwksUri = new URL(discovery.jwks_uri);
    if (jwksUri.protocol !== "https:" || jwksUri.origin !== base.origin || jwksUri.username || jwksUri.password || jwksUri.hash) throw new Error("mas_jwks_unavailable");
    const set = await read(jwksUri);
    if (!Array.isArray(set.keys)) throw new Error("mas_jwks_unavailable");
    return set.keys.filter((key): key is JsonWebKey => key !== null && typeof key === "object");
  };
  return {
    async keys(refresh = false) {
      const age = cached ? now() - cached.at : Infinity;
      if (cached && (refresh ? age < 60_000 : age < 300_000)) return cached.keys;
      pending ??= load().then((keys) => { cached = { keys, at: now() }; return keys; })
        .finally(() => { pending = undefined; });
      return pending;
    },
  };
}
