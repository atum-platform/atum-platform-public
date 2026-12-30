import { createHash, randomBytes, timingSafeEqual } from "node:crypto";
import { MatrixAuthorityError, introspectedIdentity, nativeDomainAdmission,
  type MasAuthority, type MatrixAuthorityConfig, type Rpc } from "./matrix-authority.ts";
import type { IdTokenVerification } from "./mas-id-token.ts";
import { HttpBodyMissingError, HttpBodyTooLargeError, readBoundedText } from "./http-body.ts";
import { UUID_LOWER_RE, bearerToken, isPlainObject } from "./http-guards.ts";

/**
 * Account deletion, atum.account-deletion/1 (spec/account-deletion/v1), migration 0561.
 *
 *   GET  /api/matrix/v1/account/deletion            status, disclosure, blockers, a fresh reauth nonce
 *   POST /api/matrix/v1/account/deletion            the request: replay, conflict, reauth, blockers, fence
 *   GET  /api/public/v1/account-deletion/{id}       progress, by status token only (no session)
 *
 * The two native routes introspect the domain bearer. After MAS locks the account, only an exact POST
 * replay with the original bearer and body can recover a lost receipt. The server owns every
 * decision: this module validates shapes, verifies the ID token's signature, generates the nonce and
 * the status token (only their SHA-256 reaches the database) and maps the RPC's outcome.
 *
 * ATUM_ACCOUNT_DELETION_ENABLED gates both native routes and the public read (503
 * deletion_unavailable while off). It stays off until the Terms (section 12) and the Privacy Policy
 * (section 8) describe the in-app path (contract section 8).
 */

/** Contract section 5 and the frozen status fixtures, in their order. */
export const DELETION_DISCLOSURE = {
  deleted: ["account_profile", "identities", "encrypted_chats_and_key_backup", "synced_assistant_content", "agents",
    "app_links", "drive_files", "knowledge", "storage_objects", "cloud_enrollments", "linked_usage_data",
    "pushers_and_devices"],
  retained: [
    { category: "proton_ledger_records", basis: "law", maxRetention: "P10Y" },
    { category: "ai_usage_records", basis: "privacy_policy", maxRetention: "P10Y" },
    { category: "app_message_records", basis: "privacy_policy", maxRetention: "P90D" },
    { category: "error_reports", basis: "privacy_policy", maxRetention: "P90D" },
    { category: "server_logs", basis: "privacy_policy", maxRetention: "P30D" },
    { category: "backups", basis: "privacy_policy", maxRetention: "P30D" },
    { category: "app_member_copies", basis: "privacy_policy", maxRetention: null },
    { category: "updates_channel_comments", basis: "privacy_policy", maxRetention: null },
    { category: "website_waitlist_and_contact", basis: "privacy_policy", maxRetention: null },
    { category: "deletion_receipts", basis: "proof_of_deletion", maxRetention: "P10Y" },
    { category: "abuse_reports", basis: "safety", maxRetention: null },
  ],
  timelineDays: 30,
  cannotRecall: "copies_others_received",
  localOnMac: ["assistant_memory", "google_credentials"],
} as const;

export const DELETION_BLOCKERS: readonly string[] = ["company_owner_with_members", "seller_payout_pending", "purchase_reconciliation_pending"];
export const DELETION_SYSTEMS: readonly string[] = ["turns_and_cloud", "apps_and_agents", "drive", "knowledge", "storage",
  "commerce", "apple_and_google", "matrix", "telemetry", "principal"];
const STEP_STATES = new Set(["pending", "running", "done", "failed", "blocked"]);
const UUID = UUID_LOWER_RE;
const TOKEN_256 = /^[A-Za-z0-9_-]{43}$/u;
const JWS = /^[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+$/u;
const KEY = /^[A-Za-z0-9_-]{1,100}$/u;
const APPLE_CODE = /^[!-~]{1,2048}$/u;
const REQUEST_FIELDS = new Set(["confirmation", "reauthIdToken", "idempotencyKey", "appleAuthorizationCode"]);
const MAX_BODY = 20 * 1024;

type Reason = "invalid" | "reauth_required" | "reauth_subject_mismatch" | "deletion_blocked" | "already_requested"
  | "request_conflict" | "deletion_unavailable";

const HEADERS = { "cache-control": "no-store", "content-type": "application/json", "x-content-type-options": "nosniff",
  "referrer-policy": "no-referrer" } as const;

function json(status: number, body: unknown, extra: Record<string, string> = {}) {
  return new Response(JSON.stringify(body), { status, headers: { ...HEADERS, ...extra } });
}
function refuse(status: 400 | 401 | 403 | 404 | 409 | 429 | 503, reason?: Reason, extra: Record<string, unknown> = {},
  headers: Record<string, string> = {}) {
  return json(status, { error: `matrix_${status}`, ...(reason ? { details: { reason, ...extra } } : {}) }, headers);
}
export function deletionUnavailable() { return refuse(503, "deletion_unavailable"); }
const isWireInteger = (value: unknown) => typeof value === "number" && Number.isSafeInteger(value) && value >= 0;
const sha256 = (value: string) => createHash("sha256").update(value, "utf8").digest("hex");
const token256 = (random: (size: number) => Buffer) => random(32).toString("base64url");

async function boundedText(request: Request, limit: number): Promise<string> {
  try {
    return await readBoundedText(request, limit, { requireBody: true });
  } catch (error) {
    if (error instanceof HttpBodyMissingError || error instanceof HttpBodyTooLargeError) {
      throw new MatrixAuthorityError(400);
    }
    throw error;
  }
}

export interface DeletionRequestBody {
  confirmation: "delete_account"; reauthIdToken: string; idempotencyKey: string; appleAuthorizationCode?: string;
}
/** deletion.request, exactly: no other field (the forbidden ones included), `confirmation` only after the app's step. */
function parseDeletionEnvelope(value: unknown): Record<string, unknown> | null {
  if (!isPlainObject(value)) return null;
  if (!Object.keys(value).every((key) => REQUEST_FIELDS.has(key))) return null;
  if (value.confirmation !== "delete_account") return null;
  if (typeof value.idempotencyKey !== "string" || !KEY.test(value.idempotencyKey)) return null;
  if (value.appleAuthorizationCode !== undefined && (typeof value.appleAuthorizationCode !== "string"
    || !APPLE_CODE.test(value.appleAuthorizationCode))) return null;
  return value;
}

export function parseDeletionRequest(value: unknown): DeletionRequestBody | null {
  const body = parseDeletionEnvelope(value);
  if (!body || typeof body.reauthIdToken !== "string" || body.reauthIdToken.length > 16384
    || !JWS.test(body.reauthIdToken)) return null;
  return body as unknown as DeletionRequestBody;
}
/** The replay identity of a body: the same key with this digest replays, another digest conflicts. */
export function deletionBodyDigest(body: DeletionRequestBody): string {
  return sha256(JSON.stringify([body.confirmation, body.reauthIdToken, body.idempotencyKey,
    body.appleAuthorizationCode ?? null]));
}

export interface AccountDeletionDeps {
  config: Pick<MatrixAuthorityConfig, "issuer" | "nativeClientId" | "iosDomainClientId" | "iosCombinedClientId" | "macCombinedClientId">;
  mas: Pick<MasAuthority, "introspect">;
  rpc: Rpc;
  enabled(): boolean;
  verifyIdToken(jws: string): Promise<IdTokenVerification>;
  fenceMatrix(issuer: string, subject: string): Promise<void>;
  drainDrive(): Promise<void>;
  random?(size: number): Buffer;
}

// Send only the claims the transaction checks, with the nonce replaced by its digest.
function databaseReauth(result: IdTokenVerification) {
  const claims = result.signature === "valid" ? result.claims : null;
  if (!claims) return { signature: result.signature, claims: null };
  const { iss, aud, sub, azp, auth_time, exp, nonce } = claims;
  return { signature: result.signature, claims: {
    iss, aud, sub, azp, auth_time, exp,
    nonce_hash: typeof nonce === "string" && TOKEN_256.test(nonce) ? sha256(nonce) : null,
  } };
}

function knownBlockers(value: unknown): value is string[] {
  return Array.isArray(value) && value.length <= DELETION_BLOCKERS.length && new Set(value).size === value.length
    && value.every((code) => DELETION_BLOCKERS.includes(code));
}

function statusView(result: unknown, nonce: string) {
  const r = result as Record<string, unknown> | null;
  const protons = r?.protons as Record<string, unknown> | undefined;
  if (!r || !["none", "blocked", "in_progress", "completed"].includes(r.state as string)
    || !knownBlockers(r.blockers) || (r.state === "blocked") !== (r.blockers.length > 0)
    || !protons || !isWireInteger(protons.availableMicroProtons)
    || typeof protons.refundEligible !== "boolean" || !isWireInteger(r.reauthNonceExpiresAt)) {
    throw new MatrixAuthorityError(503);
  }
  return {
    state: r.state,
    disclosure: { ...DELETION_DISCLOSURE, protons: { availableMicroProtons: protons.availableMicroProtons,
      refundEligible: protons.refundEligible } },
    blockers: (r.blockers as string[]).map((code) => ({ code })),
    reauthNonce: nonce,
    reauthNonceExpiresAt: r.reauthNonceExpiresAt,
  };
}

/** Closed native admission, shared with the route's disabled/unconfigured response. */
export function accountDeletionBearer(request: Request): string | Response {
  if (request.headers.has("origin")) return refuse(403);
  const bearer = bearerToken(request);
  if (!bearer) return refuse(401);
  if (request.headers.has("cookie") || request.headers.has("x-atum-principal")) return refuse(403);
  return bearer;
}

export function accountDeletionHandler(deps: AccountDeletionDeps) {
  const random = deps.random ?? randomBytes;
  const admission = nativeDomainAdmission(deps.config);
  return async (request: Request): Promise<Response> => {
    try {
      const bearer = accountDeletionBearer(request);
      if (typeof bearer !== "string") return bearer;
      if (!deps.enabled()) return deletionUnavailable();
      if (new URL(request.url).search) return refuse(400, "invalid");
      const introspection = await deps.mas.introspect(bearer);

      if (request.method === "GET") {
        const identity = introspectedIdentity(introspection, admission);
        const nonce = token256(random);
        const result = await deps.rpc("account_deletion_status", { p_issuer: identity.issuer,
          p_subject: identity.subject, p_client: identity.clientId, p_nonce_hash: sha256(nonce) });
        return json(200, statusView(result, nonce));
      }

      if (request.method !== "POST") return refuse(400, "invalid");
      if (request.headers.get("content-type")?.split(";")[0]?.trim().toLowerCase() !== "application/json")
        return refuse(400, "invalid");
      let parsed: unknown;
      try { parsed = JSON.parse(await boundedText(request, MAX_BODY)); } catch { return refuse(400, "invalid"); }
      const body = parseDeletionRequest(parsed);
      if (!body) return parseDeletionEnvelope(parsed) ? refuse(401, "reauth_required") : refuse(400, "invalid");
      const statusToken = token256(random);
      const receipt = {
        p_key: body.idempotencyKey, p_digest: deletionBodyDigest(body), p_status_token_hash: sha256(statusToken),
        p_bearer_hash: sha256(bearer),
      };
      let identity: ReturnType<typeof introspectedIdentity> | undefined;
      try { identity = introspectedIdentity(introspection, admission); }
      catch (error) {
        if (!(error instanceof MatrixAuthorityError) || error.status !== 401) throw error;
        if ((introspection as { active?: unknown } | null)?.active !== false) return refuse(401);
      }
      const result = (identity
        ? await deps.rpc("account_deletion_request", {
          ...receipt, p_issuer: identity.issuer, p_subject: identity.subject, p_client: identity.clientId,
          p_apple_code: body.appleAuthorizationCode !== undefined,
          p_reauth: databaseReauth(await deps.verifyIdToken(body.reauthIdToken)),
        })
        : await deps.rpc("account_deletion_recover", receipt)) as Record<string, unknown> | null;
      if (!identity && !result) return refuse(401);
      switch (result?.outcome) {
        case "accepted": case "replayed":
          if (typeof result.requestId !== "string" || !UUID.test(result.requestId) || !isWireInteger(result.completesBy))
            throw new MatrixAuthorityError(503);
          if (result.lockConfirmed !== true) {
            if (typeof result.masSubject !== "string") throw new MatrixAuthorityError(503);
            await Promise.all([deps.fenceMatrix(deps.config.issuer, result.masSubject), deps.drainDrive()]);
            if (await deps.rpc("account_deletion_confirm_lock", {
              p_request: result.requestId, p_status_token_hash: receipt.p_status_token_hash,
            }) !== true)
              throw new MatrixAuthorityError(503);
          }
          return json(202, { requestId: result.requestId, state: "in_progress", completesBy: result.completesBy, statusToken });
        case "already_requested":
          if (typeof result.requestId !== "string" || !UUID.test(result.requestId)) throw new MatrixAuthorityError(503);
          return refuse(409, "already_requested", { requestId: result.requestId });
        case "request_conflict": return refuse(409, "request_conflict");
        case "deletion_blocked": {
          const blockers = result.blockers;
          if (!knownBlockers(blockers) || blockers.length === 0) throw new MatrixAuthorityError(503);
          return refuse(409, "deletion_blocked", { blockers });
        }
        case "reauth_required": return refuse(401, "reauth_required");
        case "reauth_subject_mismatch": return refuse(403, "reauth_subject_mismatch");
        default: return refuse(503, "deletion_unavailable");
      }
    } catch (error) {
      if (error instanceof MatrixAuthorityError) {
        if (error.status === 400) return refuse(400, "invalid");
        if (error.status === 401 || error.status === 403) return refuse(error.status);
      }
      // An ambiguous failure is recoverable by retrying the original key and body.
      return deletionUnavailable();
    }
  };
}

export interface AccountDeletionProgressDeps {
  rpc: Rpc;
  enabled(): boolean;
  /** Rate limit per request ID and per (hashed) source address. */
  consume(requestId: string, source: string): Promise<{ allowed: boolean; retryAfterSeconds: number }>;
  source(request: Request): string;
}

const ZERO_HASH = Buffer.alloc(32);
/**
 * The credential-free progress read. A wrong token and an unknown ID are the same 404; the token is
 * compared in constant time against the stored hash; nothing names the person. The status-token header
 * is never logged here. No CORS: a request carrying an Origin is refused.
 */
export function accountDeletionProgressHandler(deps: AccountDeletionProgressDeps) {
  return async (request: Request, requestId: string): Promise<Response> => {
    try {
      if (request.headers.has("origin") || request.headers.has("authorization") || request.headers.has("cookie")) return refuse(403);
      if (!deps.enabled()) return refuse(503, "deletion_unavailable");
      const token = request.headers.get("atum-deletion-status") ?? "";
      if (!UUID.test(requestId) || !TOKEN_256.test(token) || new URL(request.url).search) return json(404, { error: "matrix_404" });
      const limit = await deps.consume(requestId, deps.source(request));
      if (!limit.allowed) return json(429, { error: "matrix_429" }, { "retry-after": String(Math.max(1, limit.retryAfterSeconds)) });
      const row = await deps.rpc("account_deletion_progress", { p_request: requestId }) as Record<string, unknown> | null;
      const stored = typeof row?.tokenHash === "string" && /^[a-f0-9]{64}$/u.test(row.tokenHash)
        ? Buffer.from(row.tokenHash, "hex") : ZERO_HASH;
      const presented = createHash("sha256").update(token, "utf8").digest();
      const matches = timingSafeEqual(stored, presented) && row !== null && stored !== ZERO_HASH;
      if (!matches || !row) return json(404, { error: "matrix_404" });
      const steps = row.steps;
      if ((row.state !== "in_progress" && row.state !== "completed") || !isWireInteger(row.completesBy)
        || !Array.isArray(steps) || steps.length !== DELETION_SYSTEMS.length
        || !steps.every((step, index) => step?.system === DELETION_SYSTEMS[index] && STEP_STATES.has(step?.state)
          && (row.state !== "completed" || step.state === "done"))) throw new MatrixAuthorityError(503);
      return json(200, { state: row.state, completesBy: row.completesBy,
        steps: steps.map((step: { system: string; state: string }) => ({ system: step.system, state: step.state })) });
    } catch {
      return refuse(503, "deletion_unavailable");
    }
  };
}
