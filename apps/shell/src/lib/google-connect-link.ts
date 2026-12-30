// Operator-side start of the owner's Google connection, for the days before any client calls POST /api/matrix/v1/google/connect.
//
// The owner routes need an owner bearer (a Matrix access token that lives on the owner's Mac) and refuse cookies, so a browser tab
// cannot start the flow. This runs the SAME Shell code (googleConnectionAuthority.owner "google-connect" / "google-status") with the
// service role standing in for the bearer, for one named owner principal. It prints Google's authorization URL; the owner opens it
// in a browser signed in to Google, ticks every box, and Google's redirect lands on the Shell's public callback, which exchanges the
// code, seals the refresh token and shows a short page (see googleCallbackPage). Nothing here handles a token: the PKCE verifier and
// the refresh token never leave the Shell's sealing; the only secret the caller holds is the service role key it already has.
//
// Command: scripts/ops/google-connect-link.mjs (a thin wrapper). Runbook: docs/operations/2026-10-19-google-full-power.md.
import { randomUUID } from "node:crypto";
import { domainRpcError } from "./domain-rpc-error.ts";
import { GOOGLE_CONNECTION_PROFILE, googleConnectionAuthority } from "./google-connection-authority.ts";
import type { Rpc } from "./matrix-authority.ts";

const UUID = /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/u;
const ORIGIN = "https://api.operator.invalid";

export type OperatorEnv = Record<string, string | undefined>;

export interface ConnectDeps {
  readonly env: OperatorEnv;
  readonly fetchImpl?: typeof fetch;
  readonly randomUUID?: () => string;
}

/** Names of the variables this needs that are missing (names only, never values). */
export function missingConnectEnv(env: OperatorEnv): string[] {
  const required = ["ATUM_SUPABASE_URL", "ATUM_SUPABASE_SERVICE_ROLE_KEY", "ATUM_GOOGLE_WEB_CLIENT_ID", "ATUM_GOOGLE_WEB_CLIENT_SECRET",
    "ATUM_GOOGLE_REDIRECT_URI", "GOOGLE_GRANT_SEALING_KEY"];
  const missing = required.filter(name => !env[name]?.trim());
  if (env.ATUM_MATRIX_GOOGLE_ENABLED !== "true") missing.push("ATUM_MATRIX_GOOGLE_ENABLED=true");
  return missing;
}

/** The Shell's PostgREST adapter shape: the `atum` schema, the service role, and the shared SQL-error mapper. */
export function postgrestRpc(env: OperatorEnv, fetchImpl: typeof fetch = fetch): Rpc {
  const base = (env.ATUM_SUPABASE_URL ?? "").trim().replace(/\/+$/u, "");
  const key = (env.ATUM_SUPABASE_SERVICE_ROLE_KEY ?? "").trim();
  if (!/^https:\/\/[^/\s]+$/u.test(base) || !key) throw new Error("ATUM_SUPABASE_URL (https origin) and ATUM_SUPABASE_SERVICE_ROLE_KEY are required");
  return async (name, args) => {
    // An opaque Supabase secret key (`sb_secret_...`) belongs in `apikey` alone: the Shell's own client strips the bearer copy
    // (lib/supabase/secret-key-fetch.ts), so this runs with whichever key the Shell runs with. A legacy service-role JWT goes in both.
    const response = await fetchImpl(`${base}/rest/v1/rpc/${name}`, {
      method: "POST", redirect: "error", cache: "no-store", signal: AbortSignal.timeout(15_000),
      headers: { apikey: key, ...(key.startsWith("sb_secret_") ? {} : { authorization: `Bearer ${key}` }),
        "content-type": "application/json", "content-profile": "atum", "accept-profile": "atum" },
      body: JSON.stringify(args),
    });
    const text = await response.text();
    let payload: unknown = null;
    try { payload = text ? JSON.parse(text) : null; } catch { payload = null; }
    if (!response.ok) {
      const error = payload && typeof payload === "object" ? payload as Record<string, unknown> : {};
      throw domainRpcError(name, {
        code: typeof error.code === "string" ? error.code : null,
        message: typeof error.message === "string" ? error.message : null,
        details: typeof error.details === "string" ? error.details : null,
      });
    }
    return payload;
  };
}

function authority(deps: ConnectDeps) {
  return googleConnectionAuthority(postgrestRpc(deps.env, deps.fetchImpl), {
    env: () => deps.env, ...(deps.fetchImpl ? { fetchImpl: deps.fetchImpl } : {}),
    ...(deps.randomUUID ? { randomUUID: deps.randomUUID } : {}),
  });
}

function identity(owner: string) {
  if (!UUID.test(owner)) throw new Error("--owner must be the owner's principal UUID");
  return { issuer: "operator", subject: "operator", principal: owner };
}

async function answer(response: Response): Promise<Record<string, unknown>> {
  const body = await response.json().catch(() => ({})) as Record<string, unknown>;
  if (!response.ok) {
    const details = body.details && typeof body.details === "object" ? body.details as Record<string, unknown> : {};
    throw new Error(`Google ${typeof details.reason === "string" ? details.reason : "request"} refused (HTTP ${response.status})`);
  }
  return body;
}

/** Starts one pending OAuth operation (valid ten minutes) and returns Google's authorization URL for the owner to open. */
export async function startGoogleConnect(owner: string, returnTo: "desktop" | "mobile", deps: ConnectDeps) {
  if (!["desktop", "mobile"].includes(returnTo)) throw new Error("--return must be desktop or mobile");
  const response = await authority(deps).owner(identity(owner), new Request(`${ORIGIN}/api/matrix/v1/google/connect`, {
    method: "POST", headers: { "content-type": "application/json" },
    body: JSON.stringify({ profile: GOOGLE_CONNECTION_PROFILE, requestId: (deps.randomUUID ?? randomUUID)().toLowerCase(), returnTo }),
  }), "google-connect");
  const body = await answer(response);
  if (typeof body.authorizeUrl !== "string" || typeof body.operationId !== "string" || !Number.isSafeInteger(body.expiresAt)) {
    throw new Error("Google connect answered an unexpected shape");
  }
  return { authorizeUrl: body.authorizeUrl, operationId: body.operationId, expiresAt: body.expiresAt as number };
}

/** The connection's public state (never custody): state, revision, scope count, latch label. */
export async function readGoogleConnection(owner: string, deps: ConnectDeps) {
  const body = await answer(await authority(deps).owner(identity(owner),
    new Request(`${ORIGIN}/api/matrix/v1/google/status`, { method: "GET" }), "google-status"));
  return { state: String(body.state), revision: Number(body.revision),
    scopeCount: Array.isArray(body.scopes) ? body.scopes.length : 0, latchState: String(body.latchState),
    ...(typeof body.reason === "string" ? { reason: body.reason } : {}) };
}
