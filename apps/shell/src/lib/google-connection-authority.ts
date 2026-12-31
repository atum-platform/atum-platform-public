import {
  GOOGLE_PERSONAL_PROFILE, GOOGLE_PERSONAL_SCOPES, GOOGLE_PERSONAL_SERVICES,
  GOOGLE_PERSONAL_READ, GOOGLE_PROFILE_HEADER, GooglePersonalConnectRequestSchema,
  GoogleLimitedStatusRecordSchema, GooglePersonalDisconnectRequestSchema, GooglePersonalScopesSchema,
} from "@atum/protocol";
import type { MatrixGoogleToolAction } from "./google/matrix-google-tools.ts";
import { allowsPersonalRead } from "./google/personal-access.ts";
import {
  createCipheriv,
  createDecipheriv,
  createHash,
  randomBytes as systemRandomBytes,
  randomUUID as systemRandomUUID,
} from "node:crypto";
import { CloudAuthorityError } from "./cloud-execution-authority.ts";
import { cloudBody, cloudFailure, cloudReply } from "./matrix-cloud-domain.ts";
import type { DomainIdentity, Rpc } from "./matrix-authority.ts";
import { readBoundedJson } from "./http-body.ts";

/** The database and this server keep separate clocks; a pending operation's expiry may read up to this much later. */
const CLOCK_SKEW_MS = 30_000;
/** Stop reusing a cached Google access token 5 minutes before Google's stated expiry. */
const ACCESS_TOKEN_CACHE_SAFETY_MS = 5 * 60_000;
const ACCESS_TOKEN_CACHE_MAX_ENTRIES = 2048;

export type GoogleCallbackReturnTo = "desktop" | "mobile";
const CALLBACK_RETURN_TARGETS: Readonly<Record<GoogleCallbackReturnTo, string>> = Object.freeze({
  desktop: "atum://connections/google",
  mobile: "atum://connections/google",
});
const callbackReturnToMap = new WeakMap<Response, GoogleCallbackReturnTo>();

export interface CachedGoogleAccessToken {
  readonly accessToken: string;
  readonly expiresAt: number;
  readonly reusableUntil: number;
  readonly scopes: readonly string[];
  readonly keyVersion: number;
  readonly clientId: string;
}

const sharedAccessTokenCache = new Map<string, CachedGoogleAccessToken>();
const confirming = new WeakMap<CachedGoogleAccessToken, number>();
interface RefreshFlight {
  readonly promise: Promise<CachedGoogleAccessToken>;
  token?: CachedGoogleAccessToken;
  callers: number;
}
const sharedInFlightRefreshes = new Map<string, RefreshFlight>();

class InvalidGrantParkedError extends Error {
  constructor() { super("invalid_grant_parked"); }
}

export const GOOGLE_CONNECTION_PROFILE = "atum.google-connection/1" as const;
// Hermes' own google-workspace scopes (gmail.readonly, gmail.send, gmail.modify, calendar, drive, contacts.readonly, spreadsheets,
// documents) plus the identity pair, and the three narrower scopes the seven-scope design started from. The order is the one
// atum_private.google_scopes_valid (supabase/migrations/0290) compares against: the seven of 0241 first, then the six Hermes adds.
export const GOOGLE_SCOPES = Object.freeze([
  "openid",
  "https://www.googleapis.com/auth/userinfo.email",
  "https://www.googleapis.com/auth/gmail.readonly",
  "https://www.googleapis.com/auth/gmail.send",
  "https://www.googleapis.com/auth/calendar.calendarlist.readonly",
  "https://www.googleapis.com/auth/calendar.events",
  "https://www.googleapis.com/auth/drive.readonly",
  "https://www.googleapis.com/auth/gmail.modify",
  "https://www.googleapis.com/auth/calendar",
  "https://www.googleapis.com/auth/drive",
  "https://www.googleapis.com/auth/contacts.readonly",
  "https://www.googleapis.com/auth/spreadsheets",
  "https://www.googleapis.com/auth/documents",
]);

// Google may report a broad scope without also listing the narrower ones it contains. A requested scope counts as granted when it is
// listed or a broader one is.
const BROADER_SCOPES: Readonly<Record<string, readonly string[]>> = Object.freeze({
  "https://www.googleapis.com/auth/gmail.readonly": ["https://www.googleapis.com/auth/gmail.modify"],
  "https://www.googleapis.com/auth/gmail.send": ["https://www.googleapis.com/auth/gmail.modify"],
  "https://www.googleapis.com/auth/calendar.calendarlist.readonly": ["https://www.googleapis.com/auth/calendar"],
  "https://www.googleapis.com/auth/calendar.events": ["https://www.googleapis.com/auth/calendar"],
  "https://www.googleapis.com/auth/drive.readonly": ["https://www.googleapis.com/auth/drive"],
});

const AUTHORIZE = "https://accounts.google.com/o/oauth2/v2/auth";
const TOKEN = "https://oauth2.googleapis.com/token";
const REVOKE = "https://oauth2.googleapis.com/revoke";
const UUID = /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/u;
const ACCESS_TOKEN = /^[A-Za-z0-9._-]{20,4096}$/u;
const SEALED = /^v1[.][A-Za-z0-9_-]{16}[.][A-Za-z0-9_-]{22}[.][A-Za-z0-9_-]{16,10924}$/u;

export type MatrixGoogleResource =
  | "google-connect"
  | "google-status"
  | "google-disconnect"
  | { kind: "agent"; id: string; action: "google-token" | "google-latch" };

interface GoogleConfiguration {
  readonly clientId: string;
  readonly clientSecret: string;
  readonly redirectUri: string;
  readonly sealingKey: Buffer;
  readonly keyVersion: number;
}

interface GoogleDeps {
  readonly env?: () => Record<string, string | undefined>;
  readonly fetchImpl?: typeof fetch;
  readonly now?: () => number;
  readonly randomBytes?: (size: number) => Buffer;
  readonly randomUUID?: () => string;
  readonly tokenCache?: Map<string, CachedGoogleAccessToken>;
  readonly inFlightRefreshes?: Map<string, RefreshFlight>;
}

interface ConnectionGrant {
  readonly ownerPrincipal: string;
  readonly revision: number;
  readonly refreshCiphertext: string;
  readonly googleSub?: string;
  readonly keyVersion: number;
  readonly scopes: string[];
}

interface PreparedToken extends ConnectionGrant {
  readonly agentPrincipal: string;
  readonly latchedAt: number;
}

function object(value: unknown): value is Record<string, unknown> {
  return !!value && typeof value === "object" && !Array.isArray(value);
}

function exact(value: Record<string, unknown>, keys: readonly string[]) {
  return Object.keys(value).sort().join(",") === [...keys].sort().join(",");
}

function uuid(value: unknown): value is string {
  return typeof value === "string" && UUID.test(value);
}

function clean(value: string | undefined, max = 4096): value is string {
  return !!value && value.length <= max && value.trim() === value && !/[\r\n\0]/u.test(value);
}

function configuration(env: Record<string, string | undefined>): GoogleConfiguration | null {
  if (env.ATUM_MATRIX_GOOGLE_ENABLED !== "true") return null;
  const clientId = env.ATUM_GOOGLE_WEB_CLIENT_ID;
  const clientSecret = env.ATUM_GOOGLE_WEB_CLIENT_SECRET;
  const redirectUri = env.ATUM_GOOGLE_REDIRECT_URI;
  const rawKey = env.GOOGLE_GRANT_SEALING_KEY;
  const rawVersion = env.ATUM_GOOGLE_GRANT_SEALING_KEY_VERSION ?? "1";
  if (!clean(clientId) || !clean(clientSecret) || !clean(redirectUri) || !clean(rawKey, 128)
    || !/^[1-9][0-9]{0,8}$/u.test(rawVersion)) throw new CloudAuthorityError(503, "unavailable");
  let redirect: URL;
  let key: Buffer;
  try {
    redirect = new URL(redirectUri);
    key = Buffer.from(rawKey, "base64url");
  } catch { throw new CloudAuthorityError(503, "unavailable"); }
  if (redirect.protocol !== "https:" || redirect.username || redirect.password || redirect.search || redirect.hash
    || redirect.pathname !== "/api/matrix/v1/google/callback" || redirect.origin + redirect.pathname !== redirect.href
    || key.byteLength !== 32 || Buffer.from(key).toString("base64url") !== rawKey) {
    throw new CloudAuthorityError(503, "unavailable");
  }
  return { clientId, clientSecret, redirectUri, sealingKey: key, keyVersion: Number(rawVersion) };
}

function aad(purpose: "pkce" | "refresh", owner: string, operation?: string) {
  return Buffer.from(`atum.google-${purpose}/1\0${owner}${operation ? `\0${operation}` : ""}`, "utf8");
}

export function sealGoogleCredential(value: string, key: Buffer, purpose: "pkce" | "refresh",
  owner: string, operation: string | undefined, randomBytes: (size: number) => Buffer = systemRandomBytes): string {
  if (!value || value.length > 8192 || /[\r\n\0]/u.test(value) || key.byteLength !== 32 || !uuid(owner)
    || (purpose === "pkce" && !uuid(operation))) throw new CloudAuthorityError(503, "unavailable");
  const nonce = randomBytes(12);
  if (nonce.byteLength !== 12) throw new CloudAuthorityError(503, "unavailable");
  const cipher = createCipheriv("aes-256-gcm", key, nonce);
  cipher.setAAD(aad(purpose, owner, operation));
  const encrypted = Buffer.concat([cipher.update(value, "utf8"), cipher.final()]);
  return `v1.${nonce.toString("base64url")}.${cipher.getAuthTag().toString("base64url")}.${encrypted.toString("base64url")}`;
}

export function openGoogleCredential(value: string, key: Buffer, purpose: "pkce" | "refresh",
  owner: string, operation?: string): string {
  if (!SEALED.test(value) || key.byteLength !== 32 || !uuid(owner)
    || (purpose === "pkce" && !uuid(operation))) throw new CloudAuthorityError(503, "unavailable");
  try {
    const [, nonce, tag, encrypted] = value.split(".");
    const decipher = createDecipheriv("aes-256-gcm", key, Buffer.from(nonce!, "base64url"));
    decipher.setAAD(aad(purpose, owner, operation));
    decipher.setAuthTag(Buffer.from(tag!, "base64url"));
    const clear = Buffer.concat([decipher.update(Buffer.from(encrypted!, "base64url")), decipher.final()]).toString("utf8");
    if (!clear || clear.length > 8192 || /[\r\n\0]/u.test(clear)) throw new Error("invalid plaintext");
    return clear;
  } catch { throw new CloudAuthorityError(503, "provider_unavailable"); }
}

async function json(response: Response, limit = 65_536): Promise<Record<string, unknown>> {
  try {
    const parsed = await readBoundedJson(response, limit, { checkContentLength: "numeric" });
    if (!object(parsed)) throw new Error("not object");
    return parsed;
  } catch (error) {
    if (error instanceof CloudAuthorityError) throw error;
    throw new CloudAuthorityError(503, "provider_unavailable");
  }
}

async function tryJson(response: Response, limit = 65_536): Promise<Record<string, unknown> | null> {
  try { return await json(response, limit); }
  catch { return null; }
}

function parseRetryAfterSeconds(headerValue: string | null, nowMs: number): number | undefined {
  if (!headerValue) return undefined;
  const trimmed = headerValue.trim();
  if (!trimmed) return undefined;
  if (/^\d+$/u.test(trimmed)) {
    const parsed = Number(trimmed);
    if (!Number.isSafeInteger(parsed)) return undefined;
    return Math.min(86_400, Math.max(1, parsed));
  }
  const timestamp = Date.parse(trimmed);
  if (!Number.isFinite(timestamp)) return undefined;
  const deltaSeconds = Math.ceil((timestamp - nowMs) / 1000);
  if (deltaSeconds <= 0) return undefined;
  return Math.min(86_400, deltaSeconds);
}

function cacheKeyFor(ownerPrincipal: string, revision: number): string {
  return `${ownerPrincipal}\0${revision}`;
}

function flightKeyFor(ownerPrincipal: string, revision: number, keyVersion: number, clientId: string): string {
  return `${ownerPrincipal}\0${revision}\0${keyVersion}\0${clientId}`;
}

function evictInFlightRefreshes(
  inFlight: Map<string, RefreshFlight>,
  ownerPrincipal: string,
  revision?: number,
): void {
  const prefix = revision !== undefined ? `${ownerPrincipal}\0${revision}\0` : `${ownerPrincipal}\0`;
  for (const key of inFlight.keys()) {
    if (key.startsWith(prefix)) inFlight.delete(key);
  }
}

function evictOwnerCache(
  cache: Map<string, CachedGoogleAccessToken>,
  ownerPrincipal: string,
  revision?: number,
  inFlight?: Map<string, RefreshFlight>,
): void {
  if (inFlight) evictInFlightRefreshes(inFlight, ownerPrincipal, revision);
  if (revision !== undefined) {
    cache.delete(cacheKeyFor(ownerPrincipal, revision));
    return;
  }
  const prefix = `${ownerPrincipal}\0`;
  for (const key of cache.keys()) {
    if (key.startsWith(prefix)) cache.delete(key);
  }
}

/** Explicitly evict a cached Google access token (e.g. after HTTP 401 invalid_token/revoked). */
export function invalidateCachedGoogleAccessToken(
  ownerPrincipal: string,
  revision?: number,
  tokenCache: Map<string, CachedGoogleAccessToken> = sharedAccessTokenCache,
  inFlightRefreshes: Map<string, RefreshFlight> = sharedInFlightRefreshes,
): void {
  evictOwnerCache(tokenCache, ownerPrincipal, revision, inFlightRefreshes);
}

/** Evict any cached Google access token matching the rejected bearer value (used on HTTP 401). */
export function invalidateCachedGoogleAccessTokenByValue(
  accessToken: string,
  tokenCache: Map<string, CachedGoogleAccessToken> = sharedAccessTokenCache,
  inFlightRefreshes: Map<string, RefreshFlight> = sharedInFlightRefreshes,
): boolean {
  if (!accessToken) return false;
  let evicted = false;
  for (const [key, entry] of tokenCache.entries()) {
    if (entry.accessToken !== accessToken) continue;
    tokenCache.delete(key);
    evicted = true;
  }
  // The token may still be awaiting its first caller's eligibility check.
  // A delayed 401 for a different bearer must leave a new refresh alone.
  for (const [key, flight] of inFlightRefreshes) {
    if (flight.token?.accessToken !== accessToken) continue;
    inFlightRefreshes.delete(key);
    evicted = true;
  }
  return evicted;
}

function storeCachedAccessToken(
  cache: Map<string, CachedGoogleAccessToken>,
  ownerPrincipal: string,
  revision: number,
  entry: CachedGoogleAccessToken,
): void {
  evictOwnerCache(cache, ownerPrincipal);
  if (cache.size >= ACCESS_TOKEN_CACHE_MAX_ENTRIES) {
    const oldest = cache.keys().next().value;
    if (oldest !== undefined) cache.delete(oldest);
  }
  cache.set(cacheKeyFor(ownerPrincipal, revision), entry);
}

function scopes(value: unknown): string[] | null {
  const items = typeof value === "string" ? value.split(/\s+/u).filter(Boolean)
    : Array.isArray(value) && value.every(item => typeof item === "string") ? value as string[] : [];
  return items.length === GOOGLE_SCOPES.length && new Set(items).size === items.length
    && GOOGLE_SCOPES.every(scope => items.includes(scope)) ? [...GOOGLE_SCOPES] : null;
}

const DRIVE_READ_SCOPES: readonly string[] = Object.freeze([
  "https://www.googleapis.com/auth/drive.readonly",
  "https://www.googleapis.com/auth/drive",
]);

function hasDriveReadScope(value: unknown): boolean {
  const items = typeof value === "string" ? value.split(/\s+/u).filter(Boolean)
    : Array.isArray(value) && value.every(item => typeof item === "string") ? value as string[] : [];
  return DRIVE_READ_SCOPES.some(scope => items.includes(scope));
}

// What Google says it granted: every requested scope must be covered (listed, or contained in a broader listed one). Extra scopes
// Google adds are ignored; what is stored and reported is always the canonical set above. A box the owner unticked on the consent
// screen leaves a requested scope uncovered, and the connection is refused.
function granted(value: unknown): string[] | null {
  const items = typeof value === "string" ? value.split(/\s+/u).filter(Boolean)
    : Array.isArray(value) && value.every(item => typeof item === "string") ? value as string[] : [];
  const listed = new Set(items);
  return GOOGLE_SCOPES.every(scope => listed.has(scope) || (BROADER_SCOPES[scope] ?? []).some(broader => listed.has(broader)))
    ? [...GOOGLE_SCOPES] : null;
}

// A limited bearer may contain only selected read scopes. Never relabel
// a wider bearer, even if its intersection with the request looks usable.
function personalGrant(value: unknown, requested: readonly string[]): string[] | null {
  if (typeof value !== "string") return null;
  const parsed = GooglePersonalScopesSchema.safeParse(value.split(/\s+/u).filter(Boolean));
  if (!parsed.success || !parsed.data.every(scope => requested.includes(scope))) return null;
  return GOOGLE_PERSONAL_SCOPES.filter(scope => parsed.data.includes(scope));
}

// The identity Google verified for the consenting person, read from the id_token that came back on the authorization-code exchange.
// That exchange is a direct TLS call to Google's own token endpoint, so OpenID Connect Core 3.1.3.7 lets the client accept the
// token without checking its signature; its audience, issuer, expiry and verified email are still checked. Nothing here is
// caller-supplied: the owner's browser never carries this value.
export function googleIdentity(idToken: unknown, clientId: string, nowMs: number): { sub: string; email: string } | null {
  if (typeof idToken !== "string" || idToken.length > 8192) return null;
  const parts = idToken.split(".");
  if (parts.length !== 3 || !parts.every(part => /^[A-Za-z0-9_-]+$/u.test(part))) return null;
  let claims: unknown;
  try { claims = JSON.parse(Buffer.from(parts[1]!, "base64url").toString("utf8")); } catch { return null; }
  if (!object(claims)) return null;
  const audience = typeof claims.aud === "string" ? [claims.aud] : claims.aud;
  if (!Array.isArray(audience) || audience.length === 0
    || !audience.every(item => typeof item === "string" && item === clientId)
    || "azp" in claims && claims.azp !== clientId) return null;
  if (!["https://accounts.google.com", "accounts.google.com"].includes(String(claims.iss))
    || !Number.isFinite(claims.exp) || Number(claims.exp) * 1000 <= nowMs
    || claims.email_verified !== true && claims.email_verified !== "true") return null;
  const sub = claims.sub;
  const email = typeof claims.email === "string" ? claims.email.trim().toLowerCase() : "";
  if (typeof sub !== "string" || !/^[^\s\u0000-\u001f\u007f]{1,255}$/u.test(sub)
    || email.length < 3 || email.length > 320 || !/^[^\s@\u0000-\u001f\u007f]+@[^\s@\u0000-\u001f\u007f]+$/u.test(email)) return null;
  return { sub, email };
}

const grantKeys = ["ownerPrincipal", "revision", "refreshCiphertext", "keyVersion", "scopes"];
// Only the two MCP prepare RPCs return a pinned subject for a limited grant.
// Their caller must supply an allowed command. Legacy raw mints never do.
function validGrant(value: Record<string, unknown>): value is Record<string, unknown> & ConnectionGrant {
  return uuid(value.ownerPrincipal)
    && Number.isSafeInteger(value.revision) && Number(value.revision) >= 1 && SEALED.test(String(value.refreshCiphertext))
    && Number.isSafeInteger(value.keyVersion) && Number(value.keyVersion) >= 1 && Array.isArray(value.scopes)
    && ("googleSub" in value
      ? typeof value.googleSub === "string" && clean(value.googleSub, 255)
      : scopes(value.scopes) !== null);
}

function grantFields(value: Record<string, unknown>, action?: MatrixGoogleToolAction) {
  if (!("googleSub" in value)) return grantKeys;
  if (!Array.isArray(value.scopes) || !allowsPersonalRead(value.scopes, action))
    throw new CloudAuthorityError(403, "not_eligible");
  return [...grantKeys, "googleSub"];
}

function prepared(value: unknown, action?: MatrixGoogleToolAction): PreparedToken {
  if (!object(value) || !exact(value, [...grantFields(value, action), "agentPrincipal", "latchedAt"])
    || !validGrant(value) || !uuid(value.agentPrincipal)
    || !Number.isSafeInteger(value.latchedAt) || Number(value.latchedAt) < 0) {
    throw new CloudAuthorityError(503, "unavailable");
  }
  return value as unknown as PreparedToken;
}

function publicInput(value: unknown, kind: "connect" | "disconnect" | "token" | "latch"): Record<string, unknown> {
  if (object(value) && value.profile === GOOGLE_PERSONAL_PROFILE) {
    if (kind === "connect") {
      const parsed = GooglePersonalConnectRequestSchema.safeParse(value);
      if (!parsed.success) throw new CloudAuthorityError(400, "invalid");
      const { services, ...input } = parsed.data;
      return { ...input, requestedScopes: [...GOOGLE_PERSONAL_SCOPES.slice(0, 2),
        ...GOOGLE_PERSONAL_SERVICES.filter(service => services.includes(service)).map(service => GOOGLE_PERSONAL_READ[service])] };
    }
    if (kind === "disconnect" && GooglePersonalDisconnectRequestSchema.safeParse(value).success) return value;
    throw new CloudAuthorityError(400, "invalid");
  }
  if (!object(value) || value.profile !== GOOGLE_CONNECTION_PROFILE || !uuid(value.requestId)) {
    throw new CloudAuthorityError(400, "invalid");
  }
  if (kind === "connect") {
    if (!exact(value, ["profile", "requestId", "returnTo"]) || !["desktop", "mobile"].includes(String(value.returnTo)))
      throw new CloudAuthorityError(400, "invalid");
  } else if (kind === "disconnect") {
    if (!exact(value, ["profile", "requestId", "expectedRevision"])
      || !Number.isSafeInteger(value.expectedRevision) || Number(value.expectedRevision) < 0)
      throw new CloudAuthorityError(400, "invalid");
  } else if (!exact(value, ["profile", "requestId"])) throw new CloudAuthorityError(400, "invalid");
  return value;
}

export function googleControllerTokenInput(value: unknown): Record<string, unknown> {
  if (!object(value) || !exact(value, ["profile", "operation", "requestId", "executorId", "leaseToken", "invocationId"])
    || value.profile !== GOOGLE_CONNECTION_PROFILE || value.operation !== "mint"
    || ![value.requestId, value.executorId, value.leaseToken, value.invocationId].every(uuid)) {
    throw new CloudAuthorityError(400, "invalid");
  }
  return value;
}

function status(value: unknown): Record<string, unknown> {
  if (!object(value) || value.profile !== GOOGLE_CONNECTION_PROFILE || !Number.isSafeInteger(value.revision)
    || Number(value.revision) < 0 || !Array.isArray(value.scopes) || !Array.isArray(value.approvedAgents)
    || value.approvedAgents.length !== 1 || value.approvedAgents[0] !== "main"
    || !["none", "latched"].includes(String(value.latchState))) throw new CloudAuthorityError(503, "unavailable");
  const base = ["profile", "revision", "state", "scopes", "approvedAgents", "latchState", "modelPolicy"];
  // The pinned Google account (and, for 15 minutes after another account was refused, that refusal) ride along only while connected.
  const pinned = ["googleEmail", "refusal"].filter(key => key in value);
  if (value.state !== "disconnected" && pinned.length
    && (typeof value.googleEmail !== "string" && "googleEmail" in value
      || "refusal" in value && value.refusal !== "google_account_mismatch")) throw new CloudAuthorityError(503, "unavailable");
  if (value.state === "disconnected") {
    if (!exact(value, base) || value.scopes.length || !["none", "google_protected_only"].includes(String(value.modelPolicy))
      || (value.latchState === "none") !== (value.modelPolicy === "none")) throw new CloudAuthorityError(503, "unavailable");
  } else if (value.state === "ready") {
    if (!exact(value, [...base, "connectedAt", ...pinned]) || !scopes(value.scopes) || value.modelPolicy !== "google_protected_only"
      || !Number.isSafeInteger(value.connectedAt) || Number(value.connectedAt) < 0) throw new CloudAuthorityError(503, "unavailable");
  } else if (value.state === "attention") {
    if (!exact(value, [...base, "reason", ...pinned]) || !scopes(value.scopes) || value.modelPolicy !== "google_protected_only"
      || !["revocation_unknown", "provider_unavailable"].includes(String(value.reason))) throw new CloudAuthorityError(503, "unavailable");
  } else throw new CloudAuthorityError(503, "unavailable");
  return value;
}

function callbackResult(value: unknown): Record<string, unknown> {
  if (!object(value) || (value.profile !== GOOGLE_CONNECTION_PROFILE && value.profile !== GOOGLE_PERSONAL_PROFILE) || !uuid(value.operationId)
    || (value.state === "connected" && !exact(value, ["profile", "state", "operationId"]))
    || (value.state === "refused" && (!exact(value, ["profile", "state", "operationId", "reason"])
      || !["invalid", "expired", "provider_refused", "provider_unavailable", "google_account_mismatch"].includes(String(value.reason))))
    || !["connected", "refused"].includes(String(value.state))) throw new CloudAuthorityError(503, "unavailable");
  return value;
}

// A person who opens Google's redirect in a browser sees a short page instead of raw JSON. Programs (and every test without an
// Accept header) keep the JSON result of atum.google-connection/1. Nothing from the request is rendered: the words below are chosen by
// the closed `state` / `reason` vocabulary of the result, so the page cannot carry caller-supplied text.
const CALLBACK_COPY = Object.freeze({
  connected: { vi: ["Đã kết nối Google", "Atum đã có quyền dùng Gmail, Lịch và Drive của bạn. Bạn có thể đóng trang này."],
    en: ["Google is connected", "Atum can now use your Gmail, Calendar and Drive. You can close this tab."] },
  provider_refused: { vi: ["Google chưa cấp quyền", "Hãy thử lại và giữ nguyên tất cả các ô quyền được chọn."],
    en: ["Google did not grant access", "Try again and leave every permission box ticked."] },
  expired: { vi: ["Liên kết đã hết hạn", "Hãy xin một liên kết kết nối mới rồi thử lại."],
    en: ["The link expired", "Ask for a new connect link and try again."] },
  invalid: { vi: ["Liên kết không hợp lệ", "Hãy xin một liên kết kết nối mới rồi thử lại."],
    en: ["The link is not valid", "Ask for a new connect link and try again."] },
  provider_unavailable: { vi: ["Google tạm thời không phản hồi", "Hãy xin một liên kết kết nối mới rồi thử lại sau ít phút."],
    en: ["Google did not answer", "Ask for a new connect link and try again in a few minutes."] },
  google_account_mismatch: { vi: ["Sai tài khoản Google", "Đây không phải tài khoản Google đã kết nối với Atum. Hãy đăng nhập đúng tài khoản rồi thử lại."],
    en: ["Wrong Google account", "This Google account isn't the one connected to Atum. Sign in with the connected account and try again."] },
  failed: { vi: ["Chưa kết nối được", "Hãy xin một liên kết kết nối mới rồi thử lại."],
    en: ["Could not connect", "Ask for a new connect link and try again."] },
});

const PERSONAL_CALLBACK_COPY = {
  connected: { vi: ["Đã kết nối Google", "Atum đã có quyền dùng các dịch vụ Google bạn cho phép. Bạn có thể đóng trang này."],
    en: ["Google is connected", "Atum can now use the Google services you allowed. You can close this tab."] },
  provider_refused: { vi: ["Google chưa cấp quyền", "Chưa có dịch vụ Google nào được kết nối. Bạn có thể đóng trang này và thử lại trong Atum."],
    en: ["Google did not grant access", "No Google services were connected. You can close this tab and try again in Atum."] },
} as const;

export function wantsHtml(request: Request): boolean {
  return (request.headers.get("accept") ?? "").toLowerCase().includes("text/html");
}

export async function googleCallbackPage(result: Response, returnTo?: GoogleCallbackReturnTo): Promise<Response> {
  let body: unknown = null;
  try { body = await result.clone().json(); } catch { body = null; }
  const record = object(body) ? body : {};
  const reason = typeof record.reason === "string" ? record.reason
    : object(record.details) && typeof record.details.reason === "string" ? record.details.reason : undefined;
  const key: keyof typeof CALLBACK_COPY = result.ok && record.state === "connected" ? "connected"
    : result.ok && record.state === "refused" && ["provider_refused", "expired", "invalid", "provider_unavailable", "google_account_mismatch"].includes(String(reason))
      ? reason as keyof typeof CALLBACK_COPY
    : "failed";
  const candidateReturnTo = returnTo ?? callbackReturnToMap.get(result) ?? record.returnTo;
  const safeReturnTo: GoogleCallbackReturnTo | undefined =
    candidateReturnTo === "desktop" || candidateReturnTo === "mobile" ? candidateReturnTo : undefined;
  const deepLink = safeReturnTo ? CALLBACK_RETURN_TARGETS[safeReturnTo] : undefined;
  const { vi, en } = record.profile === GOOGLE_PERSONAL_PROFILE && (key === "connected" || key === "provider_refused")
    ? PERSONAL_CALLBACK_COPY[key] : CALLBACK_COPY[key];
  const ok = key === "connected";
  const cta = deepLink
    ? `<p class="cta"><a href="${deepLink}">Mở Atum · Open Atum</a></p>`
    : "";
  const html = `<!doctype html><html lang="vi"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">`
    + `<meta name="robots" content="noindex"><title>Atum · Google</title><style>`
    + `:root{color-scheme:light dark;--bg:#fbfaf7;--fg:#1b1a17;--mut:#6b6860;--ok:#1d7a4d;--bad:#b3402a;--cta-bg:#1b1a17;--cta-fg:#fbfaf7}`
    + `@media(prefers-color-scheme:dark){:root{--bg:#161512;--fg:#f1efe9;--mut:#a8a59c;--ok:#5cc08d;--bad:#e8806a;--cta-bg:#f1efe9;--cta-fg:#161512}}`
    + `body{margin:0;min-height:100vh;display:grid;place-items:center;background:var(--bg);color:var(--fg);font:16px/1.5 system-ui,sans-serif}`
    + `main{max-width:30rem;padding:2rem 1rem;text-align:center}h1{margin:0 0 .5rem;font-size:1.5rem;color:var(${ok ? "--ok" : "--bad"})}`
    + `p{margin:.25rem 0}.cta{margin:1.25rem 0}.cta a{display:inline-block;padding:.625rem 1.25rem;border-radius:999px;background:var(--cta-bg);color:var(--cta-fg);text-decoration:none;font-weight:600}`
    + `.en{margin-top:1.5rem;color:var(--mut)}</style></head><body><main><h1>${vi[0]}</h1><p>${vi[1]}</p>${cta}`
    + `<div class="en"><p><strong>${en[0]}</strong></p><p>${en[1]}</p></div></main></body></html>`;
  return new Response(html, { status: result.status, headers: {
    "content-type": "text/html; charset=utf-8", "cache-control": "no-store", "x-content-type-options": "nosniff",
    "referrer-policy": "no-referrer", "x-frame-options": "DENY",
    "content-security-policy": "default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'",
  } });
}

export async function revokeGoogleRefreshCredential(
  owner: string, prepared: Record<string, unknown>,
  { sealingKey, keyVersion }: Pick<GoogleConfiguration, "sealingKey" | "keyVersion">, fetchImpl = fetch,
): Promise<"confirmed" | "unknown"> {
  if (sealingKey.length !== 32 || !SEALED.test(String(prepared.refreshCiphertext)) ||
    prepared.keyVersion !== keyVersion) throw new CloudAuthorityError(503, "unavailable");
  try {
    const refresh = openGoogleCredential(String(prepared.refreshCiphertext), sealingKey, "refresh", owner);
    const revoked = await fetchImpl(REVOKE, { method: "POST", redirect: "error", cache: "no-store",
      headers: { "content-type": "application/x-www-form-urlencoded", accept: "application/json" },
      body: new URLSearchParams({ token: refresh }), signal: AbortSignal.timeout(15_000) });
    if (revoked.ok) return "confirmed";
    // Google answers 400 invalid_token for a credential it already expired or
    // revoked. Nothing is left to revoke, and since 0684 an unconfirmed
    // revocation blocks every reconnect, so this must not stay unknown.
    return revoked.status === 400 && (await tryJson(revoked))?.error === "invalid_token" ? "confirmed" : "unknown";
  } catch { return "unknown"; }
}

export function googleConnectionAuthority(rpc: Rpc, deps: GoogleDeps = {}) {
  const env = deps.env ?? (() => process.env);
  const fetchImpl = deps.fetchImpl ?? fetch;
  const now = deps.now ?? Date.now;
  const random = deps.randomBytes ?? systemRandomBytes;
  const randomUUID = deps.randomUUID ?? systemRandomUUID;
  const hasInjectedDeps = Boolean(deps.env || deps.fetchImpl || deps.now || deps.randomBytes || deps.randomUUID);
  const tokenCache = deps.tokenCache ?? (hasInjectedDeps ? new Map<string, CachedGoogleAccessToken>() : sharedAccessTokenCache);
  const inFlightRefreshes = deps.inFlightRefreshes
    ?? (hasInjectedDeps || deps.tokenCache ? new Map<string, RefreshFlight>() : sharedInFlightRefreshes);

  const config = (current = env()) => {
    const result = configuration(current);
    if (!result) throw new CloudAuthorityError(503, "unavailable");
    return result;
  };

  type GoogleProfileMode = "legacy_compat" | "personal_enabled" | "personal_disabled";

  const profileMode = (current: Record<string, string | undefined>): GoogleProfileMode => {
    const compat = current.ATUM_MATRIX_GOOGLE_LEGACY_COMPAT;
    const personal = current.ATUM_MATRIX_GOOGLE_PERSONAL_ENABLED;
    if (compat !== undefined && compat !== "false" && compat !== "true") return "personal_disabled";
    // A configuration error closes new offers and legacy compatibility without hiding existing custody.
    let coreValid: boolean;
    try { coreValid = configuration(current) !== null; }
    catch (error) {
      if (error instanceof CloudAuthorityError) coreValid = false;
      else throw error;
    }
    if (!coreValid) return "personal_disabled";
    if (compat === "true") {
      return personal === undefined || personal === "false" ? "legacy_compat" : "personal_disabled";
    }
    return personal === "true" ? "personal_enabled" : "personal_disabled";
  };

  const statusRecord = (current: unknown): { limited: boolean; record: Record<string, unknown> } => {
    if (object(current) && current.profile === GOOGLE_PERSONAL_PROFILE) {
      const parsed = GoogleLimitedStatusRecordSchema.safeParse(current);
      if (!parsed.success) throw new CloudAuthorityError(503, "unavailable");
      return { limited: true, record: parsed.data };
    }
    return { limited: false, record: status(current) };
  };

  const finishCallback = async (operationId: string, body: Record<string, unknown>) => {
    const result = callbackResult(await rpc("google_connection_callback_finish", { p_operation: operationId, p_input: body }));
    if (result.profile !== body.profile || result.operationId !== operationId) throw new CloudAuthorityError(503, "unavailable");
    return result;
  };

  const executeTokenRefresh = async (grant: ConnectionGrant, cfg: GoogleConfiguration): Promise<CachedGoogleAccessToken> => {
    let refresh: string;
    try { refresh = openGoogleCredential(grant.refreshCiphertext, cfg.sealingKey, "refresh", grant.ownerPrincipal); }
    catch (error) {
      const parked = await rpc("google_connection_token_failed_if_current", {
        p_owner: grant.ownerPrincipal,
        p_revision: grant.revision,
        p_expected_refresh_ciphertext: grant.refreshCiphertext,
      }).catch(() => undefined);
      if (parked === true) {
        evictOwnerCache(tokenCache, grant.ownerPrincipal, grant.revision, inFlightRefreshes);
      }
      throw error;
    }
    let response: Response;
    try {
      response = await fetchImpl(TOKEN, { method: "POST", redirect: "error", cache: "no-store",
        headers: { "content-type": "application/x-www-form-urlencoded", accept: "application/json" },
        body: new URLSearchParams({ client_id: cfg.clientId, client_secret: cfg.clientSecret,
          grant_type: "refresh_token", refresh_token: refresh }), signal: AbortSignal.timeout(15_000) });
    } catch { throw new CloudAuthorityError(503, "provider_unavailable"); }

    if (!response.ok) {
      // Transient HTTP statuses are checked FIRST and NEVER inspect invalid_grant or park the connection.
      if (response.status === 408 || response.status === 429 || response.status >= 500) {
        await response.body?.cancel().catch(() => undefined);
        const retryAfterSeconds = response.status === 429 || response.status === 503
          ? parseRetryAfterSeconds(response.headers.get("retry-after"), now())
          : undefined;
        throw new CloudAuthorityError(503, "provider_unavailable",
          undefined, undefined, undefined, retryAfterSeconds);
      }
      const errorBody = await tryJson(response);
      const oauthError = typeof errorBody?.error === "string" ? errorBody.error : undefined;
      if (response.status === 400 && oauthError === "invalid_grant") {
        const parked = await rpc("google_connection_token_failed_if_current", {
          p_owner: grant.ownerPrincipal,
          p_revision: grant.revision,
          p_expected_refresh_ciphertext: grant.refreshCiphertext,
        }).catch(() => undefined);
        if (parked === true) {
          evictOwnerCache(tokenCache, grant.ownerPrincipal, grant.revision, inFlightRefreshes);
          throw new InvalidGrantParkedError();
        }
        throw new CloudAuthorityError(503, "provider_unavailable");
      }
      if (oauthError === "invalid_client") {
        // Application/operator OAuth credential incident: never park the user's connection as needing reconnect.
        console.error("atum_google_oauth_invalid_client", { status: response.status });
        throw new CloudAuthorityError(503, "provider_unavailable");
      }
      throw new CloudAuthorityError(503, "provider_unavailable");
    }

    let body: Record<string, unknown>;
    try { body = await json(response); }
    catch { throw new CloudAuthorityError(503, "provider_unavailable"); }

    const ttl = Number(body.expires_in);
    const returnedScopes = grant.googleSub ? personalGrant(body.scope, grant.scopes)
      : body.scope === undefined ? [...GOOGLE_SCOPES] : granted(body.scope);
    if (grant.googleSub && (returnedScopes?.length !== grant.scopes.length
      || (body.id_token !== undefined && googleIdentity(body.id_token, cfg.clientId, now())?.sub !== grant.googleSub))) {
      // Scope drift, missing scope evidence or an identity change invalidates
      // the whole revision. A rotated bearer cannot revive a parked grant.
      const parked = await rpc("google_connection_token_failed_if_current", {
        p_owner: grant.ownerPrincipal, p_revision: grant.revision, p_expected_refresh_ciphertext: grant.refreshCiphertext,
      });
      if (parked !== true) throw new CloudAuthorityError(503, "provider_unavailable");
      evictOwnerCache(tokenCache, grant.ownerPrincipal, grant.revision, inFlightRefreshes);
      throw new InvalidGrantParkedError();
    }
    const rotatedRefreshToken = body.refresh_token;
    if (typeof body.access_token !== "string" || !ACCESS_TOKEN.test(body.access_token)
      || body.access_token === refresh || body.access_token === rotatedRefreshToken
      || body.token_type !== "Bearer" || !Number.isInteger(ttl) || ttl < 1 || ttl > 3600
      || !returnedScopes
      || (rotatedRefreshToken !== undefined && (typeof rotatedRefreshToken !== "string" || !clean(rotatedRefreshToken, 8192)))) {
      throw new CloudAuthorityError(503, "provider_unavailable");
    }

    // RFC 6749 §6: if Google rotated the refresh_token to a new value, re-seal and persist it atomically
    // against the exact minting revision and ciphertext; skip the write when Google echoes the identical refresh token.
    if (rotatedRefreshToken !== undefined && rotatedRefreshToken !== refresh) {
      const rotatedCiphertext = sealGoogleCredential(
        rotatedRefreshToken,
        cfg.sealingKey,
        "refresh",
        grant.ownerPrincipal,
        undefined,
        random,
      );
      let persisted: unknown;
      try {
        persisted = await rpc("google_connection_token_rotate", {
          p_owner: grant.ownerPrincipal,
          p_revision: grant.revision,
          p_expected_refresh_ciphertext: grant.refreshCiphertext,
          p_refresh_ciphertext: rotatedCiphertext,
          p_key_version: cfg.keyVersion,
        });
      } catch {
        throw new CloudAuthorityError(503, "provider_unavailable");
      }
      // Another instance may have rotated first. This is not a parked grant.
      if (persisted !== true) throw new CloudAuthorityError(503, "provider_unavailable");
    }

    const issuedNow = now();
    const expiresAt = issuedNow + ttl * 1000;
    const reusableUntil = expiresAt - ACCESS_TOKEN_CACHE_SAFETY_MS;
    return {
      accessToken: body.access_token,
      expiresAt,
      reusableUntil,
      scopes: returnedScopes,
      keyVersion: grant.keyVersion,
      clientId: cfg.clientId,
    };
  };

  const refreshAccess = async (grant: ConnectionGrant, confirm: () => Promise<unknown>,
    confirmReason: "not_connected" | "not_eligible",
    invalidGrantReason: "not_connected" | "reconnect" = "not_connected") => {
    const cfg = config();
    if (grant.keyVersion !== cfg.keyVersion) throw new CloudAuthorityError(503, "provider_unavailable");

    // Instance-memory access-token cache keyed by (owner, revision) until 5 minutes before expiry.
    // Every cache hit still runs fresh caller eligibility + revision confirmation (`confirm()`).
    const key = cacheKeyFor(grant.ownerPrincipal, grant.revision);
    const cached = tokenCache.get(key);
    if (cached !== undefined) {
      if (cached.scopes.length === grant.scopes.length && grant.scopes.every(scope => cached.scopes.includes(scope))
        && cached.clientId === cfg.clientId && cached.keyVersion === grant.keyVersion && now() < cached.reusableUntil) {
        confirming.set(cached, (confirming.get(cached) ?? 0) + 1);
        try {
          if (await confirm() !== true) {
            // One caller's eligibility is independent of another's. Keep a
            // shared entry visible to explicit 401 eviction until both settle.
            if (confirming.get(cached) === 1 && tokenCache.get(key) === cached) tokenCache.delete(key);
            throw new CloudAuthorityError(403, confirmReason);
          }
          if (tokenCache.get(key) !== cached || now() >= cached.expiresAt) {
            throw new CloudAuthorityError(503, "provider_unavailable");
          }
          return { accessToken: cached.accessToken, expiresAt: cached.expiresAt, scopes: [...cached.scopes] };
        } finally {
          confirming.set(cached, confirming.get(cached)! - 1);
        }
      }
      tokenCache.delete(key);
    }

    // Single-flight coalescing per (owner, revision, keyVersion, clientId) so concurrent requests on an
    // expiring/evicted token share ONE OAuth refresh call and never race refresh-token rotation CAS.
    // Every coalesced caller still runs its own `confirm()` before receiving the minted access token.
    const flightKey = flightKeyFor(grant.ownerPrincipal, grant.revision, grant.keyVersion, cfg.clientId)
      + (grant.googleSub ? "\0" + grant.scopes.join(" ") : "");
    let flight = inFlightRefreshes.get(flightKey);
    if (!flight || (flight.token && flight.token.expiresAt <= now())) {
      flight = { promise: executeTokenRefresh(grant, cfg), callers: 0 };
      inFlightRefreshes.set(flightKey, flight);
    }
    // Keep the flight joinable while confirmations are pending. Deleting this
    // exact entry fences every outstanding waiter without affecting other keys.
    flight.callers++;
    try {
      const refreshed = await flight.promise;
      flight.token = refreshed;
      if (await confirm() !== true) throw new CloudAuthorityError(403, confirmReason);
      if (inFlightRefreshes.get(flightKey) !== flight || refreshed.expiresAt <= now()) {
        throw new CloudAuthorityError(503, "provider_unavailable");
      }
      if (refreshed.reusableUntil > now() && tokenCache.get(key) !== refreshed) {
        storeCachedAccessToken(tokenCache, grant.ownerPrincipal, grant.revision, refreshed);
      }
      return { accessToken: refreshed.accessToken, expiresAt: refreshed.expiresAt, scopes: [...refreshed.scopes] };
    } catch (error) {
      if (error instanceof InvalidGrantParkedError) throw new CloudAuthorityError(403, invalidGrantReason);
      throw error;
    } finally {
      if (--flight.callers === 0 && inFlightRefreshes.get(flightKey) === flight) {
        inFlightRefreshes.delete(flightKey);
      }
    }
  };

  const mint = async (grant: PreparedToken, confirm: (grant: PreparedToken) => Promise<unknown>,
    confirmReason: "not_connected" | "not_eligible",
    invalidGrantReason: "not_connected" | "reconnect" = "not_connected") => {
    const access = await refreshAccess(grant, () => confirm(grant), confirmReason, invalidGrantReason);
    return { profile: grant.googleSub ? GOOGLE_PERSONAL_PROFILE : GOOGLE_CONNECTION_PROFILE, state: "active",
      ...access, latchState: "latched",
      modelPolicy: "google_protected_only" };
  };

  const confirmHumanMcp = (owner: string, revision: number) =>
    rpc("google_mcp_human_confirm", { p_owner: owner, p_revision: revision });

  return {
    owner: async (owner: DomainIdentity, request: Request, resource: MatrixGoogleResource): Promise<Response> => {
      try {
        const url = new URL(request.url);
        if (url.search || request.headers.has("cookie") || request.headers.has("x-atum-principal"))
          throw new CloudAuthorityError(400, "invalid");
        if (resource === "google-status") {
          if (request.method !== "GET" || request.body !== null) throw new CloudAuthorityError(400, "invalid");
          const profile = request.headers.get(GOOGLE_PROFILE_HEADER) ?? GOOGLE_CONNECTION_PROFILE;
          if (profile !== GOOGLE_CONNECTION_PROFILE && profile !== GOOGLE_PERSONAL_PROFILE)
            throw new CloudAuthorityError(400, "invalid");
          const { limited, record } = statusRecord(await rpc("google_connection_status", { p_owner: owner.principal }));
          if (profile === GOOGLE_CONNECTION_PROFILE) {
            if (limited) throw new CloudAuthorityError(403, "not_eligible");
            return cloudReply(record);
          }
          const mode = profileMode(env());
          if (!limited && mode === "legacy_compat") return cloudReply(record);
          return cloudReply({ ...record, profile, readOnlyConnectEnabled: mode === "personal_enabled" });
        }
        const currentEnv = env();
        const cfg = config(currentEnv);
        if (request.method !== "POST") throw new CloudAuthorityError(400, "invalid");
        const action = resource === "google-connect" ? "connect" : resource === "google-disconnect" ? "disconnect"
          : typeof resource === "object" && resource.action === "google-token" ? "token"
          : typeof resource === "object" && resource.action === "google-latch" ? "latch" : null;
        if (!action) throw new CloudAuthorityError(400, "invalid");
        const input = publicInput(await cloudBody(request, 4096), action);
        const requestedProfile = request.headers.get(GOOGLE_PROFILE_HEADER);
        if (requestedProfile !== null && requestedProfile !== input.profile) throw new CloudAuthorityError(400, "invalid");
        if (action === "connect") {
          const selected = input.requestedScopes as string[] | undefined;
          if (selected && profileMode(currentEnv) !== "personal_enabled")
            throw new CloudAuthorityError(403, "not_eligible");
          const operationId = randomUUID().toLowerCase();
          const state = random(32).toString("base64url");
          const verifier = random(32).toString("base64url");
          if (!uuid(operationId) || state.length !== 43 || verifier.length !== 43) throw new CloudAuthorityError(503, "unavailable");
          const stateHash = createHash("sha256").update(state, "utf8").digest("hex");
          const verifierCiphertext = sealGoogleCredential(JSON.stringify({ state, verifier }), cfg.sealingKey,
            "pkce", owner.principal, operationId, random);
          const stored = await rpc("google_connection_begin", { p_owner: owner.principal, p_input: {
            ...input, operationId, stateHash, verifierCiphertext, keyVersion: cfg.keyVersion,
          } });
          if (!object(stored) || !exact(stored, ["operationId", "state", "expiresAt", "returnTo", "stateHash",
            "verifierCiphertext", "keyVersion"]) || !uuid(stored.operationId) || stored.state !== "pending"
            || !Number.isSafeInteger(stored.expiresAt) || Number(stored.expiresAt) <= now()
            || Number(stored.expiresAt) > now() + 600_000 + CLOCK_SKEW_MS || !/^[a-f0-9]{64}$/u.test(String(stored.stateHash))
            || !SEALED.test(String(stored.verifierCiphertext)) || stored.returnTo !== input.returnTo
            || stored.keyVersion !== cfg.keyVersion) throw new CloudAuthorityError(503, "unavailable");
          const pkce = JSON.parse(openGoogleCredential(String(stored.verifierCiphertext), cfg.sealingKey,
            "pkce", owner.principal, String(stored.operationId)));
          if (!object(pkce) || typeof pkce.state !== "string" || pkce.state.length !== 43
            || createHash("sha256").update(pkce.state, "utf8").digest("hex") !== stored.stateHash
            || typeof pkce.verifier !== "string" || pkce.verifier.length !== 43) throw new CloudAuthorityError(503, "unavailable");
          const challenge = createHash("sha256").update(pkce.verifier, "utf8").digest("base64url");
          const authorize = new URL(AUTHORIZE);
          for (const [key, value] of Object.entries({ client_id: cfg.clientId, redirect_uri: cfg.redirectUri,
            response_type: "code", scope: (selected ?? GOOGLE_SCOPES).join(" "), access_type: "offline", prompt: "consent",
            include_granted_scopes: selected ? "false" : "true", state: pkce.state, code_challenge: challenge, code_challenge_method: "S256" }))
            authorize.searchParams.set(key, value);
          return cloudReply({ profile: input.profile, state: "authorization_required",
            operationId: stored.operationId, authorizeUrl: authorize.toString(), expiresAt: stored.expiresAt });
        }
        if (action === "disconnect") {
          let disconnectInput = input;
          if (input.profile === GOOGLE_PERSONAL_PROFILE) {
            const { limited, record } = statusRecord(await rpc("google_connection_status", { p_owner: owner.principal }));
            if (record.state === "disconnected") throw new CloudAuthorityError(403, "not_connected");
            if (!limited) disconnectInput = { ...input, profile: GOOGLE_CONNECTION_PROFILE };
          }
          const preparedDisconnect = await rpc("google_connection_disconnect_begin", {
            p_owner: owner.principal, p_input: disconnectInput,
          });
          evictOwnerCache(tokenCache, owner.principal, undefined, inFlightRefreshes);
          if (!object(preparedDisconnect) || !uuid(preparedDisconnect.operationId)
            || !Number.isSafeInteger(preparedDisconnect.revision) || Number(preparedDisconnect.revision) < 1
            || !SEALED.test(String(preparedDisconnect.refreshCiphertext))
            || preparedDisconnect.keyVersion !== cfg.keyVersion) throw new CloudAuthorityError(503, "unavailable");
          const outcome = await revokeGoogleRefreshCredential(owner.principal, preparedDisconnect, cfg, fetchImpl);
          await rpc("google_connection_disconnect_finish", { p_owner: owner.principal,
            p_operation: preparedDisconnect.operationId, p_outcome: outcome });
          return cloudReply({ profile: input.profile, state: "revoking",
            operationId: preparedDisconnect.operationId, revision: preparedDisconnect.revision });
        }
        if (typeof resource !== "object" || !uuid(resource.id)) throw new CloudAuthorityError(400, "invalid");
        if (action === "latch") return cloudReply(await rpc("google_agent_latch", {
          p_owner: owner.principal, p_agent: resource.id, p_input: input,
        }));
        const ownerGrant = prepared(await rpc("google_owner_token_prepare", {
          p_owner: owner.principal, p_agent: resource.id, p_input: input,
        }));
        if (ownerGrant.ownerPrincipal !== owner.principal || ownerGrant.agentPrincipal !== resource.id)
          throw new CloudAuthorityError(403, "not_eligible");
        return cloudReply(await mint(ownerGrant, grant => rpc("google_owner_token_confirm", {
          p_owner: owner.principal,p_agent: resource.id,p_revision: grant.revision,
        }), "not_connected"));
      } catch (error) { return cloudFailure(error); }
    },

    callback: async (request: Request): Promise<Response> => {
      let operationId: string | undefined;
      let profile: typeof GOOGLE_CONNECTION_PROFILE | typeof GOOGLE_PERSONAL_PROFILE = GOOGLE_CONNECTION_PROFILE;
      try {
        if (request.method !== "GET" || request.headers.has("authorization") || request.headers.has("cookie")
          || request.headers.has("x-atum-principal")) throw new CloudAuthorityError(400, "invalid");
        const url = new URL(request.url);
        // Google adds `iss` to authorization responses (RFC 9207); accept it only as Google's own issuer.
        const allowed = new Set(["state", "code", "error", "error_description", "error_subtype", "error_uri", "scope", "authuser", "prompt", "hd", "iss"]);
        if ([...url.searchParams.keys()].some(key => !allowed.has(key) || url.searchParams.getAll(key).length !== 1))
          throw new CloudAuthorityError(400, "invalid");
        if (url.searchParams.has("iss") && url.searchParams.get("iss") !== "https://accounts.google.com")
          throw new CloudAuthorityError(400, "invalid");
        const state = url.searchParams.get("state");
        const code = url.searchParams.get("code");
        const providerError = url.searchParams.get("error");
        if (!state || !/^[A-Za-z0-9_-]{43}$/u.test(state) || (!code === !providerError)
          || code && (code.length > 8192 || /[\r\n\0]/u.test(code)))
          throw new CloudAuthorityError(400, "invalid");
        const cfg = config();
        const taken = await rpc("google_connection_callback_take", {
          p_state_hash: createHash("sha256").update(state, "utf8").digest("hex"),
        });
        if (object(taken) && ["connected", "refused"].includes(String(taken.state))) return cloudReply(callbackResult(taken));
        if (!object(taken) || taken.state !== "exchange" || !uuid(taken.operationId) || !uuid(taken.ownerPrincipal)
          || !SEALED.test(String(taken.verifierCiphertext)) || taken.keyVersion !== cfg.keyVersion) {
          throw new CloudAuthorityError(503, "unavailable");
        }
        const returnTo: GoogleCallbackReturnTo | undefined =
          taken.returnTo === "desktop" || taken.returnTo === "mobile" ? taken.returnTo : undefined;
        const replyCallback = (value: Record<string, unknown>) => {
          const res = cloudReply(value);
          if (returnTo) callbackReturnToMap.set(res, returnTo);
          return res;
        };
        const selected = taken.profile === GOOGLE_PERSONAL_PROFILE
          ? GooglePersonalScopesSchema.safeParse(taken.requestedScopes) : null;
        if (selected) {
          if (!selected.success) throw new CloudAuthorityError(503, "unavailable");
          profile = GOOGLE_PERSONAL_PROFILE;
        } else if ("requestedScopes" in taken || "profile" in taken) throw new CloudAuthorityError(503, "unavailable");
        operationId = taken.operationId;
        if (providerError) return replyCallback(await finishCallback(operationId, {
          profile, state: "refused", reason: "provider_refused",
        }));
        let pkce: Record<string, unknown>;
        try {
          const parsed = JSON.parse(openGoogleCredential(String(taken.verifierCiphertext), cfg.sealingKey,
            "pkce", String(taken.ownerPrincipal), operationId));
          if (!object(parsed)) throw new Error("invalid pkce");
          pkce = parsed;
        } catch {
          return replyCallback(await finishCallback(operationId, {
            profile, state: "refused", reason: "provider_unavailable",
          }));
        }
        if (pkce.state !== state || typeof pkce.verifier !== "string" || pkce.verifier.length !== 43)
          return replyCallback(await finishCallback(operationId, {
            profile, state: "refused", reason: "invalid",
          }));
        let response: Response;
        try {
          response = await fetchImpl(TOKEN, { method: "POST", redirect: "error", cache: "no-store",
            headers: { "content-type": "application/x-www-form-urlencoded", accept: "application/json" },
            body: new URLSearchParams({ client_id: cfg.clientId, client_secret: cfg.clientSecret,
              grant_type: "authorization_code", code: code!, code_verifier: pkce.verifier,
              redirect_uri: cfg.redirectUri }), signal: AbortSignal.timeout(15_000) });
        } catch {
          return replyCallback(await finishCallback(operationId, {
            profile, state: "refused", reason: "provider_unavailable",
          }));
        }
        const body = await json(response);
        const grantedScopes = selected ? personalGrant(body.scope, selected.data) : granted(body.scope);
        if (!response.ok || typeof body.refresh_token !== "string" || !clean(body.refresh_token, 8192) || !grantedScopes) {
          return replyCallback(await finishCallback(operationId, {
            profile, state: "refused",
            reason: response.status >= 500 ? "provider_unavailable" : "provider_refused",
          }));
        }
        // Which Google account consented: without a verified identity the grant could not be pinned, so it is not stored.
        const identity = googleIdentity(body.id_token, cfg.clientId, now());
        if (!identity) return replyCallback(await finishCallback(operationId, {
          profile, state: "refused", reason: "provider_refused",
        }));
        const refreshCiphertext = sealGoogleCredential(body.refresh_token, cfg.sealingKey, "refresh",
          String(taken.ownerPrincipal), undefined, random);
        const finished = await finishCallback(operationId, { profile,
          state: "connected", refreshCiphertext, keyVersion: cfg.keyVersion, scopes: grantedScopes,
          googleSub: identity.sub, googleEmail: identity.email });
        if (finished.state === "connected") {
          evictOwnerCache(tokenCache, String(taken.ownerPrincipal), undefined, inFlightRefreshes);
        }
        // Preserve /1 cleanup. A rejected personal exchange stores nothing.
        // Revoking an unrelated account could invalidate another owner's grant.
        if (!selected && finished.state === "refused" && finished.reason === "google_account_mismatch") {
          await fetchImpl(REVOKE, { method: "POST", redirect: "error", cache: "no-store",
            headers: { "content-type": "application/x-www-form-urlencoded", accept: "application/json" },
            body: new URLSearchParams({ token: body.refresh_token }), signal: AbortSignal.timeout(15_000) })
            .then(revoked => revoked.body?.cancel(), () => undefined);
        }
        return replyCallback(finished);
      } catch (error) {
        if (operationId) await finishCallback(operationId, { profile,
          state: "refused", reason: "provider_unavailable" }).catch(() => undefined);
        return cloudFailure(error);
      }
    },

    /** G14's Google broker: the runtime bearer, not a controller lease, names the owner and agent. SQL
     * (0538) re-checks the bearer, agent ownership, account Google policy and source gate at both ends. */
    hostToken: async (credential: string) => {
      config(); // The provider flag closes the mint before SQL is asked for anything.
      return mint(prepared(await rpc("agent_runtime_google_prepare", { p_credential: credential })),
        grant => rpc("agent_runtime_google_confirm", { p_credential: credential, p_revision: grant.revision }), "not_eligible");
    },

    /** G2-B Google Drive index broker: reuses 0538/0473 prepare+confirm, requires drive.readonly (or broader drive)
     * scope, returns connectionRevision alongside the short-lived access token, and never leaks refresh credentials. */
    hostDriveIndexToken: async (credential: string) => {
      config();
      const raw = await rpc("agent_runtime_google_prepare", { p_credential: credential });
      if (object(raw) && Array.isArray(raw.scopes) && raw.scopes.every(item => typeof item === "string")
        && !hasDriveReadScope(raw.scopes)) {
        throw new CloudAuthorityError(403, "not_eligible");
      }
      const grant = prepared(raw);
      if (!hasDriveReadScope(grant.scopes)) throw new CloudAuthorityError(403, "not_eligible");
      const token = await mint(grant,
        current => rpc("agent_runtime_google_confirm", { p_credential: credential, p_revision: current.revision }), "not_eligible");
      if (!hasDriveReadScope(token.scopes)) throw new CloudAuthorityError(403, "not_eligible");
      return { ...token, connectionRevision: grant.revision };
    },

    /** G2-B post-index revision gate (Astra Amendment #4): re-confirms bearer, eligibility, google_protected_only,
     * source gate, ready state, and exact connection revision before committing an index checkpoint. */
    hostDriveIndexCheck: async (credential: string, revision: number) => {
      config();
      if (!Number.isSafeInteger(revision) || revision < 1) throw new CloudAuthorityError(403, "not_eligible");
      if (await rpc("agent_runtime_google_confirm", { p_credential: credential, p_revision: revision }) !== true) {
        throw new CloudAuthorityError(403, "not_eligible");
      }
      return {
        profile: GOOGLE_CONNECTION_PROFILE,
        state: "active",
        connectionRevision: revision,
        modelPolicy: "google_protected_only",
      };
    },

    invalidateAccessToken: (ownerPrincipal: string, revision?: number) => {
      evictOwnerCache(tokenCache, ownerPrincipal, revision, inFlightRefreshes);
    },

    mcpToken: async (owner: string, agent: string, action?: MatrixGoogleToolAction) => {
      config();
      const grant = prepared(await rpc("google_mcp_prepare", { p_owner: owner, p_agent: agent, p_request: systemRandomUUID() }), action);
      if (grant.ownerPrincipal !== owner || grant.agentPrincipal !== agent) throw new CloudAuthorityError(403, "not_eligible");
      const token = await mint(grant,
        current => rpc("google_mcp_confirm", { p_owner: owner, p_agent: agent, p_revision: current.revision }),
        "not_eligible", "reconnect");
      return { ...token, connectionRevision: grant.revision };
    },
    mcpCheck: async (owner: string, agent: string, revision: number) => {
      config();
      if (!Number.isSafeInteger(revision) || await rpc("google_mcp_confirm", {
        p_owner: owner, p_agent: agent, p_revision: revision }) !== true) throw new CloudAuthorityError(403, "not_eligible");
    },

    mcpOwnerToken: async (owner: string, action?: MatrixGoogleToolAction) => {
      config();
      const grant: unknown = await rpc("google_mcp_human_prepare", { p_owner: owner });
      if (!object(grant) || !exact(grant, grantFields(grant, action)) || !validGrant(grant) || grant.ownerPrincipal !== owner)
        throw new CloudAuthorityError(503, "unavailable");
      const access = await refreshAccess(grant, () => confirmHumanMcp(owner, grant.revision), "not_connected", "reconnect");
      return { ...access, connectionRevision: grant.revision };
    },
    mcpOwnerCheck: async (owner: string, revision: number) => {
      config();
      if (!Number.isSafeInteger(revision) || await confirmHumanMcp(owner, revision) !== true)
        throw new CloudAuthorityError(403, "not_connected");
    },

    controllerToken: async (controller: string, digest: string, input: unknown) => {
      config(); // The provider flag closes the mint before SQL is asked for anything.
      const body = googleControllerTokenInput(input);
      return mint(prepared(await rpc("google_controller_token_prepare", {
        p_controller: controller, p_credential_digest: digest, p_input: body,
      })), grant => rpc("google_controller_token_confirm", {
        p_controller: controller,p_credential_digest: digest,p_input: body,p_revision: grant.revision,
      }), "not_eligible");
    },
  };
}
