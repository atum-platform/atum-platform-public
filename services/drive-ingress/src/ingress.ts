import { createHash } from "node:crypto";
import type { DriveWriteHandler } from "./drive-write-types.ts";
import { machineUserToken, type OpenCloudPrivateConfig } from "./opencloud-private.ts";
import { Agent as HttpAgent, createServer, request as httpRequest, type IncomingMessage, type Server, type ServerResponse } from "node:http";
import { Agent as HttpsAgent, request as httpsRequest } from "node:https";
import { Transform } from "node:stream";
import { pipeline } from "node:stream/promises";
import { setTimeout as sleep } from "node:timers/promises";

const UPSTREAM_HTTP_AGENT = new HttpAgent({ keepAlive: true, maxSockets: 128, maxFreeSockets: 32 });
const UPSTREAM_HTTPS_AGENT = new HttpsAgent({ keepAlive: true, maxSockets: 128, maxFreeSockets: 32 });

export interface DriveIngressConfig {
  issuer: string;
  companionClientId: string;
  /** Optional independent phone-Drive audience. Unset is the phone kill switch. */
  iosDriveClientId?: string;
  /**
   * Optional: the Atum Mac app's own account client (`mac_domain`, public, scope exactly `openid`).
   * The app hands the Drive engine its short-lived access token over their private local channel
   * (`atum.drive-app-credential/1`), so a person's first Drive connect needs no browser sign-in.
   * An explicit, single client: not "any first-party client". Unset is the kill switch: only the
   * engine's own client (and the phone's) pass, and the engine falls back to its browser sign-in.
   */
  appClientId?: string;
  /** iPhone account client; explicit opt-in, scope exactly openid. */
  phoneAccountClientId?: string;
  /** Optional iPhone combined grant, shared with Shell and Matrix. */
  iosCombinedClientId?: string;
  /** Optional Mac desktop combined grant, shared with Shell and Matrix. */
  macCombinedClientId?: string;
  /** Optional Web browser combined grant, shared with Shell and Matrix. */
  browserCombinedClientId?: string;
  introspectionClientId: string;
  introspectionClientSecret: string;
  openCloudOrigin: string;
  publicOrigin: string;
  openCloudTransferOrigin: string;
  supabaseUrl: string;
  supabaseApiKey: string;
  authorityToken: string;
  /**
   * When present, only these MAS subjects pass a protected request (how Drive ran while it was
   * the owner's alone); everyone else is refused right after introspection, before any SQL or
   * OpenCloud call. Absent means every active human (production since the soft launch), which
   * configuration only produces from an explicit ATUM_DRIVE_ALLOWED_SUBJECTS=everyone: an unset
   * variable stops startup.
   */
  allowedSubjects?: ReadonlySet<string>;
  /**
   * How long one request of a person whose Drive account is still being created waits for it
   * (first connect), in milliseconds, before answering 503 `provisioning` with Retry-After.
   * 45 s by default: production's provisioner polls its queue every 10 s and creates an account
   * in a few seconds, and Cloudflare gives an origin 100 s.
   */
  provisionWaitMs?: number;
  /**
   * Each person's uploads in flight, in bytes (see UploadLedger): one quota's worth, the same
   * value as OpenCloud's per-space quota (render.py hands opencloud.env's OC_SPACES_MAX_QUOTA
   * to the ingress as ATUM_DRIVE_USER_QUOTA_BYTES). 1 GiB when unset.
   */
  uploadBudgetBytes?: number;
  /** Test-only: production configuration always uses HTTPS endpoints. */
  allowInsecureTransport?: boolean;
}

export interface IngressFacts {
  known: boolean;
  kind?: string;
  state?: string;
  boundAsAgent: boolean;
  mappingState?: string;
  personalSpaceId?: string;
}

export type SubjectCheck = (issuer: string, subject: string) => Promise<IngressFacts>;
/**
 * First connect: records the canonical pending mapping for an active human who has none and
 * answers its state (`provisioning`, `active`, ... or `refused`). Graph and CS3 stay with the
 * private provisioner, which picks the mapping up from its queue.
 */
export type ProvisionRequest = (issuer: string, subject: string) => Promise<string>;

const SUBJECT = /^[0-9A-HJKMNP-TV-Z]{26}$/;
/**
 * Canonical first-party public MAS client IDs pinned to their role in
 * `deploy/chat/first-party-clients.json`. Prevents cross-role misassignment
 * during partial rollouts when sibling env vars are unset.
 */
export const FIRST_PARTY_CLIENT_IDS = Object.freeze({
  mac_matrix: "01J00000000000000000000001",
  mac_domain: "01J00000000000000000000003",
  drive_engine: "01JDRVCMPNXQ7R8S9T0V2W3X4Y",
  ios_matrix: "01M4AFFPZ5299GNAEJFKC5HAF8",
  ios_domain: "01M4AFFPZJKYKMRFVGWZ1GP3FJ",
  ios_drive: "01M4SYXQ8KGGTZFVC9F484ZAA6",
  browser_matrix: "01M5DW3X007217PJC2AQKGXGT5",
  browser_domain: "01M5DW3X00PVXVF5HGET92EJ5H",
  admin_account: "01M68CYB0E8M74M999A0Q220YC",
  ios_combined: "01MDQW96M08CJ0D1ZS9C69PAMX",
  mac_combined: "01M9ASSG4DC6M2K0MTMGDT8JPC",
  browser_combined: "01M9ASSG4EGJ1WAB2RJX6KEJS1",
} as const);
type FirstPartyClientKind = keyof typeof FIRST_PARTY_CLIENT_IDS;
const FIRST_PARTY_KIND_BY_ID: ReadonlyMap<string, FirstPartyClientKind> = new Map(
  (Object.entries(FIRST_PARTY_CLIENT_IDS) as [FirstPartyClientKind, string][]).map(([kind, id]) => [id, kind]),
);
function isFirstPartyClientRoleMatch(
  clientId: string | undefined,
  expectedKind: FirstPartyClientKind | null,
): boolean {
  if (clientId === undefined) return true;
  const registeredKind = FIRST_PARTY_KIND_BY_ID.get(clientId.toUpperCase());
  return registeredKind === undefined || registeredKind === expectedKind;
}
const ALLOWLIST = new Set(["GET /.well-known/webfinger", "GET /status.php"]);
/**
 * OpenCloud's public (anonymous) links stay off: OpenCloud 7.2.5 has no setting that turns
 * them off, so the ingress refuses every route that resolves a link token or mints a link,
 * for every caller, before any credential is read. Matched on the decoded path with repeated
 * slashes collapsed and case folded, the way OpenCloud's router would see it.
 */
const PUBLIC_LINK_PREFIXES = ["/s/", "/dav/public-files", "/remote.php/dav/public-files", "/public.php", "/index.php/s/"];
const SHARE_API = /^\/ocs\/v[12]\.php\/apps\/files_sharing\/api\/v1\/shares(?:\/|$)/;
const HOP_BY_HOP = new Set(["connection", "keep-alive", "proxy-authenticate", "proxy-authorization", "te", "trailer", "transfer-encoding", "upgrade"]);
const FORWARDED = new Set([
  "accept", "accept-encoding", "content-type", "content-length", "depth", "destination", "if-match", "if-modified-since",
  "if-none-match", "if-unmodified-since", "overwrite", "range", "timeout", "user-agent", "x-oc-mtime", "x-request-id",
  "tus-resumable", "upload-length", "upload-metadata", "upload-offset", "oc-total-length", "oc-checksum",
]);
const RESPONSE_HEADERS = new Set([
  "content-type", "content-length", "content-disposition", "content-range", "accept-ranges",
  "etag", "last-modified", "location", "dav", "allow", "retry-after",
  "tus-resumable", "tus-version", "tus-extension", "tus-max-size", "upload-offset", "upload-length", "upload-expires",
  "oc-etag", "oc-fileid", "oc-checksum", "oc-mtime", "oc-permissions", "x-oc-mtime", "x-oc-etag",
]);

export class DriveIngressError extends Error {
  readonly status: 400 | 401 | 403 | 404 | 429 | 503;
  readonly reason: string;
  /** Seconds, sent as Retry-After. */
  readonly retryAfter?: number;
  constructor(status: 400 | 401 | 403 | 404 | 429 | 503, reason: string, retryAfter?: number) {
    super(reason); this.status = status; this.reason = reason;
    if (retryAfter !== undefined) this.retryAfter = retryAfter;
  }
}

function strictUrl(value: string, allowInsecure: boolean, label: string): URL {
  const url = new URL(value);
  if ((url.protocol !== "https:" && !(allowInsecure && url.protocol === "http:")) || url.username || url.password || url.search || url.hash)
    throw new Error(`invalid_${label}`);
  return url;
}

function exactIssuer(value: string, allowInsecure: boolean): string {
  const issuer = strictUrl(value, allowInsecure, "issuer");
  if (issuer.pathname !== "/") throw new Error("invalid_issuer");
  return issuer.toString();
}

function required(env: Record<string, string | undefined>, name: string): string {
  const value = env[name];
  if (!value || value.trim() !== value || /[\r\n\0]/.test(value)) throw new Error(`missing_${name}`);
  return value;
}

/** Fails closed while it reads all runtime configuration once, before listening. */
export function driveIngressConfig(env: Record<string, string | undefined> = process.env): DriveIngressConfig {
  const issuer = exactIssuer(required(env, "ATUM_DRIVE_MAS_ISSUER"), false);
  const openCloudOrigin = strictUrl(required(env, "ATUM_DRIVE_OPENCLOUD_ORIGIN"), true, "opencloud_origin").toString();
  const publicUrl = strictUrl(required(env, "ATUM_DRIVE_PUBLIC_ORIGIN"), false, "public_origin");
  const transferUrl = strictUrl(required(env, "ATUM_DRIVE_OPENCLOUD_TRANSFER_ORIGIN"), true, "transfer_origin");
  if (publicUrl.pathname !== "/" || transferUrl.pathname !== "/") throw new Error("invalid_drive_origin");
  const publicOrigin = publicUrl.toString();
  const openCloudTransferOrigin = transferUrl.toString();
  const supabaseUrl = strictUrl(required(env, "ATUM_DRIVE_SUPABASE_URL"), false, "supabase_url").toString();
  const companionClientId = required(env, "ATUM_DRIVE_COMPANION_CLIENT_ID");
  const iosDriveClientId = env.ATUM_DRIVE_IOS_CLIENT_ID === undefined
    ? undefined : required(env, "ATUM_DRIVE_IOS_CLIENT_ID");
  const appClientId = env.ATUM_DRIVE_APP_CLIENT_ID === undefined
    ? undefined : required(env, "ATUM_DRIVE_APP_CLIENT_ID");
  const phoneAccountClientId = env.ATUM_DRIVE_PHONE_ACCOUNT_CLIENT_ID === undefined
    ? undefined : required(env, "ATUM_DRIVE_PHONE_ACCOUNT_CLIENT_ID");
  if (phoneAccountClientId && phoneAccountClientId !== required(env, "ATUM_MATRIX_IOS_DOMAIN_CLIENT_ID"))
    throw new Error("invalid_drive_client");
  const iosCombinedClientId = env.ATUM_MATRIX_IOS_COMBINED_CLIENT_ID
    ? required(env, "ATUM_MATRIX_IOS_COMBINED_CLIENT_ID") : undefined;
  const macCombinedClientId = env.ATUM_MATRIX_MAC_COMBINED_CLIENT_ID
    ? required(env, "ATUM_MATRIX_MAC_COMBINED_CLIENT_ID") : undefined;
  const browserCombinedClientId = env.ATUM_MATRIX_BROWSER_COMBINED_CLIENT_ID
    ? required(env, "ATUM_MATRIX_BROWSER_COMBINED_CLIENT_ID") : undefined;
  const introspectionClientId = required(env, "ATUM_DRIVE_INTROSPECTION_CLIENT_ID");
  const introspectionClientSecret = required(env, "ATUM_DRIVE_INTROSPECTION_CLIENT_SECRET");
  const supabaseApiKey = required(env, "ATUM_DRIVE_SUPABASE_API_KEY");
  const authorityToken = required(env, "ATUM_DRIVE_AUTHORITY_TOKEN");
  try {
    const claims = JSON.parse(Buffer.from(authorityToken.split(".")[1]!, "base64url").toString());
    if (authorityToken.split(".").length !== 3 || claims.role !== "atum_drive_ingress"
      || !Number.isFinite(claims.exp) || claims.exp <= Date.now() / 1000) throw new Error();
  } catch { throw new Error("invalid_ingress_authority_token"); }
  // A startup guard, not a request-path check: checkClaims accepts exactly the Drive audiences
  // (companion, legacy phone Drive, Mac account, phone account and combined iPhone), so one of those IDs
  // mistakenly set to another client of the same MAS would let that client's tokens through as
  // Drive's. The native and operator clients always exist; the two browser clients are compared
  // only once a realm registers them (production has none). The Mac app client is named
  // explicitly: it is the Mac's account client, and the Mac's chat client stays refused.
  const iosPeerNames = ["ATUM_MATRIX_IOS_MATRIX_CLIENT_ID",
    ...(phoneAccountClientId ? [] : ["ATUM_MATRIX_IOS_DOMAIN_CLIENT_ID"])];
  const iosPeers = iosPeerNames
    .filter(name => iosDriveClientId || phoneAccountClientId
      || ((iosCombinedClientId || macCombinedClientId || browserCombinedClientId) && env[name] !== undefined))
    .map(name => required(env, name));
  const audienceRoles: ReadonlyArray<readonly [string | undefined, FirstPartyClientKind]> = [
    [companionClientId, "drive_engine"],
    [iosDriveClientId, "ios_drive"],
    [appClientId, "mac_domain"],
    [phoneAccountClientId, "ios_domain"],
    [iosCombinedClientId, "ios_combined"],
    [macCombinedClientId, "mac_combined"],
    [browserCombinedClientId, "browser_combined"],
  ];
  const nativeClientId = required(env, "ATUM_MATRIX_NATIVE_CLIENT_ID");
  const operatorClientId = required(env, "ATUM_MATRIX_OPERATOR_CLIENT_ID");
  if (audienceRoles.some(([id, kind]) => !isFirstPartyClientRoleMatch(id, kind))
    || !isFirstPartyClientRoleMatch(introspectionClientId, null)
    || !isFirstPartyClientRoleMatch(operatorClientId, null))
    throw new Error("invalid_drive_client");
  const audiences = audienceRoles.map(([value]) => value).filter((value): value is string => value !== undefined);
  const clientIds = [...audiences, introspectionClientId, nativeClientId, operatorClientId,
    ...iosPeers,
    ...["ATUM_MATRIX_BROWSER_CLIENT_ID", "ATUM_MATRIX_BROWSER_MATRIX_CLIENT_ID"]
      .filter(name => env[name] !== undefined).map(name => required(env, name))];
  if (!audiences.every(value => /^[0-9A-HJKMNP-TV-Z]{26}$/.test(value)) || new Set(clientIds).size !== clientIds.length)
    throw new Error("invalid_drive_client");
  const allowedSubjects = allowlist(env.ATUM_DRIVE_ALLOWED_SUBJECTS);
  const uploadBudgetBytes = env.ATUM_DRIVE_USER_QUOTA_BYTES === undefined ? undefined : quotaBytes(env.ATUM_DRIVE_USER_QUOTA_BYTES);
  return { issuer, companionClientId, ...(iosDriveClientId ? { iosDriveClientId } : {}), ...(appClientId ? { appClientId } : {}), ...(phoneAccountClientId ? { phoneAccountClientId } : {}),
    ...(iosCombinedClientId ? { iosCombinedClientId } : {}),
    ...(macCombinedClientId ? { macCombinedClientId } : {}),
    ...(browserCombinedClientId ? { browserCombinedClientId } : {}),
    introspectionClientId, introspectionClientSecret, openCloudOrigin, publicOrigin,
    openCloudTransferOrigin, supabaseUrl, supabaseApiKey, authorityToken, ...(allowedSubjects ? { allowedSubjects } : {}),
    ...(uploadBudgetBytes ? { uploadBudgetBytes } : {}) };
}

/** Whole bytes, 256 MiB to 1 TiB: render.py's rule for OC_SPACES_MAX_QUOTA. */
function quotaBytes(value: string): number {
  if (!/^[1-9][0-9]{0,12}$/.test(value) || Number(value) < 256 * 2 ** 20 || Number(value) > 2 ** 40)
    throw new Error("invalid_ATUM_DRIVE_USER_QUOTA_BYTES");
  return Number(value);
}

/**
 * Required, failing closed: unset stops startup, so a render that forgot it can never serve
 * more people than intended. `everyone` (exactly) is the public-launch state, no allowlist;
 * anything else must be 1 to 32 distinct MAS subjects, comma-separated, nothing else. The
 * same rules as deploy/drive/production/render.py's.
 */
function allowlist(value: string | undefined): ReadonlySet<string> | undefined {
  if (value === undefined) throw new Error("missing_ATUM_DRIVE_ALLOWED_SUBJECTS");
  if (value === "everyone") return undefined;
  const subjects = value.split(",");
  if (subjects.length < 1 || subjects.length > 32 || subjects.some(subject => !SUBJECT.test(subject))
    || new Set(subjects).size !== subjects.length)
    throw new Error("invalid_ATUM_DRIVE_ALLOWED_SUBJECTS");
  return new Set(subjects);
}

/** A route that resolves or mints an anonymous public link (see PUBLIC_LINK_PREFIXES). */
function publicLinkRoute(method: string, path: string): boolean {
  let canonical: string;
  try { canonical = decodeURIComponent(path); } catch { return true; }
  canonical = canonical.replace(/\/{2,}/g, "/").toLowerCase();
  if (PUBLIC_LINK_PREFIXES.some(prefix => canonical === prefix.replace(/\/$/, "") || canonical.startsWith(prefix.endsWith("/") ? prefix : `${prefix}/`)))
    return true;
  if (canonical.split("/").includes("createlink")) return true;
  return SHARE_API.test(canonical) && method !== "GET" && method !== "HEAD";
}

async function boundedJson(response: Response, limit = 16384): Promise<any> {
  const bytes = new Uint8Array(await response.arrayBuffer());
  if (bytes.byteLength > limit) throw new DriveIngressError(503, "provider_unavailable");
  try { return JSON.parse(new TextDecoder().decode(bytes)); }
  catch { throw new DriveIngressError(503, "provider_unavailable"); }
}

function tokenFrom(request: IncomingMessage): string {
  if (request.headers.cookie) throw new DriveIngressError(401, "unsupported_credential");
  const value = request.headers.authorization;
  if (!value) throw new DriveIngressError(401, "missing_token");
  const match = /^Bearer ([^\s]{1,16384})$/.exec(value);
  if (!match) throw new DriveIngressError(401, "unsupported_credential");
  return match[1]!;
}

function rejectForbiddenCredential(request: IncomingMessage) {
  if (request.headers.cookie) throw new DriveIngressError(401, "unsupported_credential");
  if (request.headers.authorization && !/^Bearer [^\s]{1,16384}$/.test(request.headers.authorization))
    throw new DriveIngressError(401, "unsupported_credential");
}

/** MAS adds stable and MSC2967 aliases on introspection. Both must name the same device. */
function isCombinedScope(scope: unknown): boolean {
  if (typeof scope !== "string" || scope.length > 2048) return false;
  const tokens = scope.split(" ");
  const scopes = new Set(tokens);
  const stable = "urn:matrix:client:";
  const unstable = "urn:matrix:org.matrix.msc2967.client:";
  const devices = new Set<string>();
  if (scopes.size !== tokens.length || !scopes.has("openid") || !scopes.has("urn:atum:account")) return false;
  for (const token of scopes) {
    if (token === "openid" || token === "urn:atum:account"
      || token === stable + "api:*" || token === unstable + "api:*") continue;
    const match = /^urn:matrix:(?:org\.matrix\.msc2967\.)?client:device:([A-Za-z0-9._~!$&'()*+,;=:@/\-]{10,255})$/u.exec(token);
    if (match?.[0] !== token) return false;
    devices.add(match[1]!);
  }
  const device = devices.values().next().value;
  return devices.size === 1 && [stable, unstable].some(prefix =>
    scopes.has(prefix + "api:*") && scopes.has(prefix + "device:" + device));
}

function checkClaims(result: any, config: DriveIngressConfig, now = Date.now()): string {
  if (result?.active !== true) throw new DriveIngressError(401, "inactive");
  if (result.token_type !== "access_token") throw new DriveIngressError(401, "unsupported_credential");
  // The explicit audiences, nothing broader: an unset optional client never matches a token that
  // carries no client_id (undefined), and no other first-party client passes.
  const combined = typeof result.client_id === "string" && (
    (config.iosCombinedClientId !== undefined && result.client_id === config.iosCombinedClientId)
    || (config.macCombinedClientId !== undefined && result.client_id === config.macCombinedClientId)
    || (config.browserCombinedClientId !== undefined && result.client_id === config.browserCombinedClientId)
  );
  if (!combined && result.client_id !== config.companionClientId
      && (config.iosDriveClientId === undefined || result.client_id !== config.iosDriveClientId)
      && (config.appClientId === undefined || result.client_id !== config.appClientId)
      && (config.phoneAccountClientId === undefined || result.client_id !== config.phoneAccountClientId))
    throw new DriveIngressError(401, "wrong_client");
  if (combined ? !isCombinedScope(result.scope) : result.scope !== "openid")
    throw new DriveIngressError(401, "wrong_scope");
  if (result.iss !== undefined && result.iss !== config.issuer) throw new DriveIngressError(401, "wrong_issuer");
  if (typeof result.sub !== "string" || !SUBJECT.test(result.sub)) throw new DriveIngressError(401, "inactive");
  if (!Number.isFinite(result.exp) || result.exp <= now / 1000) throw new DriveIngressError(401, "expired");
  if (!Number.isFinite(result.nbf) || result.nbf > now / 1000 + 5
    || (combined && (!Number.isSafeInteger(result.exp) || !Number.isSafeInteger(result.nbf)
      || result.nbf < 0 || result.nbf >= result.exp))) throw new DriveIngressError(401, "inactive");
  return result.sub;
}

/**
 * Maintains only OIDC discovery, never a token/introspection cache.  A revoked
 * token therefore causes a new MAS introspection on the next protected request.
 */
export function masIntrospector(config: DriveIngressConfig, request = fetch): (token: string) => Promise<string> {
  let discovery: Promise<URL> | undefined;
  const endpoint = () => discovery ??= (async () => {
    const response = await request(new URL(".well-known/openid-configuration", config.issuer), { redirect: "error", signal: AbortSignal.timeout(5000) });
    if (!response.ok) throw new DriveIngressError(503, "provider_unavailable");
    const document = await boundedJson(response);
    if (document?.issuer !== config.issuer || typeof document?.introspection_endpoint !== "string")
      throw new DriveIngressError(503, "provider_unavailable");
    const url = strictUrl(document.introspection_endpoint, config.allowInsecureTransport === true, "introspection_endpoint");
    if (url.origin !== new URL(config.issuer).origin) throw new DriveIngressError(503, "provider_unavailable");
    return url;
  })().catch(error => { discovery = undefined; throw error; });
  return async token => {
    try {
      const response = await request(await endpoint(), {
        method: "POST", redirect: "error", signal: AbortSignal.timeout(5000),
        headers: {
          Authorization: `Basic ${Buffer.from(`${config.introspectionClientId}:${config.introspectionClientSecret}`).toString("base64")}`,
          "Content-Type": "application/x-www-form-urlencoded", Accept: "application/json",
        }, body: new URLSearchParams({ token, token_type_hint: "access_token" }),
      });
      if (!response.ok) throw new DriveIngressError(503, "provider_unavailable");
      return checkClaims(await boundedJson(response), config);
    } catch (error) {
      if (error instanceof DriveIngressError) throw error;
      throw new DriveIngressError(503, "provider_unavailable");
    }
  };
}

/** Calls the narrow service-only SQL fact projection. No direct table access exists. */
export function supabaseSubjectCheck(config: DriveIngressConfig, request = fetch): SubjectCheck {
  const endpoint = new URL("rest/v1/rpc/drive_ingress_subject_check", config.supabaseUrl);
  return async (issuer, subject) => {
    try {
      const response = await request(endpoint, {
        method: "POST", redirect: "error", signal: AbortSignal.timeout(5000),
        headers: { Authorization: `Bearer ${config.authorityToken}`, apikey: config.supabaseApiKey,
          "Content-Type": "application/json", Accept: "application/json", "Content-Profile": "atum", "Accept-Profile": "atum" },
        body: JSON.stringify({ p_issuer: issuer, p_subject: subject }),
      });
      if (!response.ok) throw new Error("rpc");
      const result = await boundedJson(response);
      const facts = Array.isArray(result) ? result[0] : result;
      if (!facts || typeof facts !== "object" || typeof facts.known !== "boolean" || typeof facts.boundAsAgent !== "boolean") throw new Error("facts");
      return facts as IngressFacts;
    } catch { throw new DriveIngressError(503, "provider_unavailable"); }
  };
}

/**
 * The narrow first-connect function (0184 atum.drive_ingress_provision_begin): the canonical
 * drive_mapping_provision_begin for the introspected subject, answering only the mapping's state.
 * The SQL decides who qualifies (an active human, not an agent's MAS account, no deletion
 * tombstone); a missing function (0184 not applied) is a 503 like any authority failure.
 */
export function supabaseProvisionRequest(config: DriveIngressConfig, request = fetch): ProvisionRequest {
  const endpoint = new URL("rest/v1/rpc/drive_ingress_provision_begin", config.supabaseUrl);
  return async (issuer, subject) => {
    let state: unknown;
    try {
      const response = await request(endpoint, {
        method: "POST", redirect: "error", signal: AbortSignal.timeout(5000),
        headers: { Authorization: `Bearer ${config.authorityToken}`, apikey: config.supabaseApiKey,
          "Content-Type": "application/json", Accept: "application/json", "Content-Profile": "atum", "Accept-Profile": "atum" },
        body: JSON.stringify({ p_issuer: issuer, p_subject: subject }),
      });
      if (!response.ok) throw new Error("rpc");
      const result = await boundedJson(response);
      state = (Array.isArray(result) ? result[0] : result)?.state;
    } catch { throw new DriveIngressError(503, "provider_unavailable"); }
    if (typeof state !== "string" || !/^[a-z_]{1,32}$/.test(state)) throw new DriveIngressError(503, "provider_unavailable");
    return state;
  };
}

// A refusal can leave part of the request body unread: authorization or the upstream failed
// before (or while) it was forwarded. That connection cannot carry another request until the
// rest arrives, so it must close (RFC 9112 §9.6). Closing at once races the unread bytes: the
// kernel resets the connection and a client still sending sees EPIPE before it reads the refusal.
// So the whole refusal goes out first (Content-Length: 0, Connection: close), then the rest of the
// body is read and discarded, for at most DISCARD_MS and DISCARD_BYTES, and only then does the
// response end and Node close the connection. A client that finishes sending within that budget
// sees a clean close; one that sends more, trickles or stalls is cut off at the budget.
const DISCARD_MS = 1000;
const DISCARD_BYTES = 8 * 1024 * 1024;
function denied(request: IncomingMessage, response: ServerResponse, error: DriveIngressError) {
  const headers: Record<string, string> = { "cache-control": "no-store", "x-atum-drive-denial": error.reason };
  if (error.status === 401) headers["www-authenticate"] = "Bearer";
  if (error.retryAfter !== undefined) headers["retry-after"] = String(error.retryAfter);
  const unread = !request.readableEnded
    && (request.headers["transfer-encoding"] !== undefined || (request.headers["content-length"] ?? "0") !== "0");
  if (!unread) { response.writeHead(error.status, headers); response.end(); return; }
  response.writeHead(error.status, { ...headers, connection: "close", "content-length": "0" }); response.flushHeaders();
  let discarded = 0;
  const finish = () => {
    clearTimeout(timer);
    request.off("data", discard); request.off("end", finish); request.off("close", finish);
    response.off("close", finish);
    request.pause(); response.end();
  };
  const discard = (chunk: Buffer) => { discarded += chunk.length; if (discarded >= DISCARD_BYTES) finish(); };
  const timer = setTimeout(finish, DISCARD_MS); timer.unref();
  // A forwarder the proxy left attached no longer reads; detach it. resume() is required: a
  // body paused by a pipe stays paused when a "data" listener is added.
  request.unpipe();
  request.on("data", discard); request.once("end", finish); request.once("close", finish);
  response.once("close", finish);
  request.resume();
}

function permittedHeaders(request: IncomingMessage): Headers {
  const headers = new Headers();
  for (const [name, value] of Object.entries(request.headers)) {
    if (value === undefined || HOP_BY_HOP.has(name) || name === "authorization" || name === "cookie") continue;
    if (FORWARDED.has(name)) headers.set(name, Array.isArray(value) ? value.join(", ") : value);
  }
  return headers;
}

// ── Which resource a request names, and whose it is ──────────────────────────────────────────
// Default deny. Every authenticated request must be one of the route families below, taken from
// OpenCloud 7.2.5's proxy table (services/proxy/pkg/config/defaults/defaultconfig.go) and narrowed
// to what Drive's engine uses; anything else (archiver, app open, WOPI, OCM, settings, app tokens,
// the user and group directory, sharee search, Graph writes, ...) answers 403 route_not_allowed.
// A route that names a space, a user, a file ID or a Graph drive must name the caller's own: the
// personal space the platform published for them, or their own MAS subject (the OpenCloud
// username). This holds whatever OpenCloud's own permissions say: they are the second layer.
const READ = ["GET", "HEAD"];
const DAV = ["GET", "HEAD", "OPTIONS", "PROPFIND", "PROPPATCH", "MKCOL", "PUT", "DELETE", "COPY", "MOVE", "LOCK", "UNLOCK", "POST", "PATCH", "REPORT"];
const TRANSFER = ["GET", "HEAD", "OPTIONS", "PUT", "PATCH", "POST", "DELETE"];

/** A resource named in the path. Routes resolved from the bearer alone name none. */
interface Owned { kind: "space" | "user" | "file"; id: string }
interface Route {
  owned: Owned[];
  /** A WebDAV resource: a COPY/MOVE source or a Destination. */
  dav: boolean;
  /** A DAV trash collection. Only a MOVE from this source is a restore. */
  trash: boolean;
}

function invalidPath(): DriveIngressError { return new DriveIngressError(400, "invalid_path"); }

/**
 * The path's segments decoded, as OpenCloud's router will see them. `pathname` is already the
 * WHATWG-normalized path the ingress forwards (dot segments, including %2e forms, resolved;
 * backslashes turned into slashes). OpenCloud then decodes once and cleans the whole remaining
 * path at every routing step (reva's router.ShiftPath: path.Clean), so an encoded slash, an empty
 * segment or a dot segment would move the request somewhere other than what was checked here:
 * refused.
 */
function segmentsOf(pathname: string): string[] {
  const raw = pathname.split("/").slice(1);
  if (raw.length > 0 && raw[raw.length - 1] === "") raw.pop();
  return raw.map(segment => {
    let decoded: string;
    try { decoded = decodeURIComponent(segment); } catch { throw invalidPath(); }
    if (decoded === "" || decoded === "." || decoded === ".." || decoded.includes("/") || decoded.includes("\0")) throw invalidPath();
    return decoded;
  });
}

function classify(method: string, segments: readonly string[]): Route {
  const refuse = (): never => { throw new DriveIngressError(403, "route_not_allowed"); };
  const route = (methods: readonly string[], owned: Owned[], dav = false, trash = false): Route => methods.includes(method) ? { owned, dav, trash } : refuse();
  const [first, second] = segments;
  switch (first) {
    case "status.php": case "status": return segments.length === 1 ? route(READ, []) : refuse();
    case ".well-known": return second === "webfinger" && segments.length === 2 ? route(READ, []) : refuse();
    // Upload and download transfers: an opaque, signed OpenCloud transfer token per path.
    case "data": return segments.length >= 2 ? route(TRANSFER, []) : refuse();
    case "app": return second === "list" && segments.length === 2 ? route(READ, []) : refuse();
    // The legacy endpoint is the caller's own home, resolved from the bearer.
    case "webdav": return route(DAV, [], true);
    case "dav": return davRoute(segments.slice(1), route, refuse);
    case "remote.php":
      if (second === "webdav") return route(DAV, [], true);
      return second === "dav" ? davRoute(segments.slice(2), route, refuse) : refuse();
    case "ocs": return ocsRoute(segments.slice(1), route, refuse);
    case "graph": return graphRoute(method, segments.slice(1), route, refuse);
    default: return refuse();
  }
}

type RouteOf = (methods: readonly string[], owned: Owned[], dav?: boolean, trash?: boolean) => Route;

/** reva's DAV handler: spaces/<id> and spaces/trash-bin/<id>; files, trash-bin and avatars of a user; meta of a file ID. */
function davRoute(rest: readonly string[], route: RouteOf, refuse: () => never): Route {
  const [family, id, inner] = rest;
  if (!id) return refuse();
  switch (family) {
    case "spaces":
      if (id === "trash-bin") return inner ? route(DAV, [{ kind: "space", id: inner }], true, true) : refuse();
      return route(DAV, [{ kind: "space", id }], true);
    case "files": return route(DAV, [{ kind: "user", id }], true);
    case "trash-bin": return route(DAV, [{ kind: "user", id }], true, true);
    case "avatars": return route(READ, [{ kind: "user", id }]);
    case "meta": return route(DAV, [{ kind: "file", id }], true);
    default: return refuse();
  }
}

/** OCS: capabilities, the caller, public config, reading their own shares, their notifications. */
function ocsRoute(rest: readonly string[], route: RouteOf, refuse: () => never): Route {
  const [version, ...path] = rest;
  if (version !== "v1.php" && version !== "v2.php") return refuse();
  const joined = path.join("/");
  if (["cloud/capabilities", "cloud/user", "config"].includes(joined)) return route(READ, []);
  // Writes to the shares API never get here (refused with the public links, before credentials).
  if (joined === "apps/files_sharing/api/v1/shares" || joined.startsWith("apps/files_sharing/api/v1/shares/")) return route(READ, []);
  if (version === "v2.php" && (joined === "apps/notifications/api/v1/notifications" || joined.startsWith("apps/notifications/api/v1/notifications/")))
    return route(["GET", "HEAD", "DELETE"], []);
  return refuse();
}

/** Graph, read only: the caller (/me), their drives, and their own drive and its items by ID. */
function graphRoute(method: string, rest: readonly string[], route: RouteOf, refuse: () => never): Route {
  const [version, ...path] = rest;
  if ((version !== "v1.0" && version !== "v1beta1") || !READ.includes(method)) return refuse();
  const [a, b, c, d, e] = path;
  if (a === "me") {
    if (path.length === 1 || (path.length === 2 && b === "drives")) return route(READ, []);
    if (version === "v1.0" && b === "drive" && (path.length === 2 || (path.length === 4 && c === "root" && d === "children"))) return route(READ, []);
    if (version === "v1beta1" && b === "drive" && path.length === 3 && (c === "sharedWithMe" || c === "sharedByMe")) return route(READ, []);
    if (version === "v1.0" && b === "photo" && c === "$value" && path.length === 3) return route(READ, []);
    return refuse();
  }
  if (a === "drives" && b) {
    if (path.length === 2) return route(READ, [{ kind: "space", id: b }]);
    if (c === "items" && d && (path.length === 4 || (version === "v1.0" && path.length === 5 && e === "children")))
      return route(READ, [{ kind: "space", id: b }, { kind: "file", id: d }]);
  }
  return refuse();
}

const NODE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;

/** Whether every resource the route names is the caller's: their subject, their published space. */
function owns(route: Route, subject: string, facts: IngressFacts): boolean {
  const space = facts.personalSpaceId;
  return route.owned.every(owned => owned.kind === "user" ? owned.id === subject
    // A file ID is <storage>$<space>!<node>, the node a UUID; the space's own root is
    // <storage>$<space>!<space>. Exactly that: their space, "!", one node, so A's space followed
    // by B's whole file ID is not A's.
    : Boolean(space) && (owned.id === space || (owned.kind === "file" && owned.id.startsWith(`${space}!`)
      && NODE.test(owned.id.slice(space!.length + 1)))));
}

/**
 * The Destination of a COPY or MOVE (or any request that carries one): on the public origin,
 * no credentials, query or fragment, no dot segment, and a WebDAV resource of the caller's own.
 * Decoded segments may not hold a percent sign either (no double-decoding games). Rewritten to
 * its normalized form, which is what OpenCloud receives.
 */
function checkDestination(request: IncomingMessage, config: DriveIngressConfig, source: Route, subject: string, facts: IngressFacts): void {
  const raw = request.headers.destination;
  const moving = ["MOVE", "COPY"].includes(request.method ?? "");
  if (raw === undefined && !moving) return;
  const refuse = (): never => { throw new DriveIngressError(403, "invalid_destination"); };
  if (typeof raw !== "string" || (moving && !source.dav) || /(?:^|\/)\.{1,2}(?:\/|$)/.test(raw)) return refuse();
  let destination: URL;
  try { destination = new URL(raw, config.publicOrigin); } catch { return refuse(); }
  if (destination.origin !== new URL(config.publicOrigin).origin || destination.username || destination.password
    || destination.hash || destination.search) return refuse();
  let target: Route;
  try {
    const segments = segmentsOf(destination.pathname);
    if (segments.some(segment => /[\\%]/.test(segment))) return refuse();
    target = classify("PUT", segments);
  } catch { return refuse(); }
  if (!target.dav || !owns(target, subject, facts)) return refuse();
  request.headers.destination = destination.toString();
}

/**
 * Upstream defaults an absent Overwrite header to replacement.  The engine restores only from a
 * trash collection, so require exactly one literal `Overwrite: F` on that MOVE after its source
 * and destination have both passed the ordinary own-space checks. `headers` coalesces duplicate
 * fields; rawHeaders is the only representation that can reject duplicate spellings reliably.
 */
function checkTrashRestoreOverwrite(request: IncomingMessage, source: Route): void {
  if (request.method !== "MOVE" || !source.trash) return;
  const values: string[] = [];
  for (let index = 0; index < request.rawHeaders.length; index += 2)
    if (request.rawHeaders[index]!.toLowerCase() === "overwrite") values.push(request.rawHeaders[index + 1]!);
  if (values.length !== 1 || values[0] !== "F") throw new DriveIngressError(403, "restore_overwrite_required");
}

/**
 * The caller's facts once their Drive account is active. A known, active human without a mapping
 * gets one now (first connect: the platform records it, the private provisioner creates the
 * OpenCloud account and personal space), and the request waits for it, polling the SQL facts,
 * up to config.provisionWaitMs; then 503 `provisioning` with Retry-After. Anyone else is refused
 * exactly as before: unknown, an agent's account, suspended, or a deleted account.
 */
async function activeFacts(config: DriveIngressConfig, subject: string, subjectCheck: SubjectCheck,
  provisionRequest: ProvisionRequest, abandoned: AbortSignal) {
  const check = async () => {
    const checkedAt = performance.now();
    const facts = await subjectCheck(config.issuer, subject);
    if (!facts.known) throw new DriveIngressError(403, "not_provisioned");
    if (facts.kind !== "human" || facts.boundAsAgent) throw new DriveIngressError(403, "not_human");
    if (facts.state !== "active" || !["active", "provisioning", "absent"].includes(facts.mappingState ?? ""))
      throw new DriveIngressError(403, "suspended");
    return { facts, checkedAt };
  };
  let observation = await check();
  if (observation.facts.mappingState === "active") return observation;
  if (observation.facts.mappingState === "absent") {
    const state = await provisionRequest(config.issuer, subject);
    if (state === "refused") throw new DriveIngressError(403, "not_provisioned");
    if (state !== "provisioning" && state !== "active") throw new DriveIngressError(403, "suspended");
  }
  const deadline = Date.now() + (config.provisionWaitMs ?? 45000);
  for (let delay = 250; ; delay = Math.min(delay * 2, 2000)) {
    if (Date.now() + delay > deadline) throw new DriveIngressError(503, "provisioning", 10);
    await sleep(delay, undefined, { signal: abandoned });
    observation = await check();
    if (observation.facts.mappingState === "active") return observation;
  }
}

function upstreamUrl(request: IncomingMessage, config: DriveIngressConfig): URL {
  const parsed = new URL(request.url ?? "/", "http://drive-ingress.invalid");
  const destination = new URL(parsed.pathname + parsed.search, config.openCloudOrigin);
  if (destination.origin !== new URL(config.openCloudOrigin).origin) throw new DriveIngressError(503, "provider_unavailable");
  return destination;
}

// Account deletion waits five seconds after the platform transaction commits.
// A transfer can only use a SQL check that started within the last four seconds.
// Slow or unavailable authority fails closed, including during an upload/download.
const TRANSFER_LEASE_MS = 4000;
interface TransferAuthority { checkedAt: number; recheck(): Promise<boolean> }
async function proxy(request: IncomingMessage, response: ServerResponse, config: DriveIngressConfig, token?: string,
  observe?: (status: number, headers: Headers) => void, privateToken?: string, authority?: TransferAuthority) {
  const controller = new AbortController();
  let leaseDeadline = Number.POSITIVE_INFINITY;
  let idle: ReturnType<typeof setTimeout>;
  const touch = () => {
    if (performance.now() >= leaseDeadline) { controller.abort(); return; }
    clearTimeout(idle);
    idle = setTimeout(() => controller.abort(), 30000);
    idle.unref();
  };
  const disconnected = () => { if (!response.writableFinished) controller.abort(); };
  request.on("aborted", disconnected); response.on("close", disconnected);
  // No request "data" listener here: it would switch the body to flowing mode while the
  // authority check below is awaited and silently discard every byte that arrives meanwhile
  // (a lost prefix, or an empty object when the whole body came early). The request stays
  // paused until it is authorized; the body's only reader is created after that.
  touch();
  let renew: ReturnType<typeof setTimeout> | undefined;
  let expires: ReturnType<typeof setTimeout> | undefined;
  const armLease = (checkedAt: number) => {
    clearTimeout(expires);
    leaseDeadline = checkedAt + TRANSFER_LEASE_MS;
    expires = setTimeout(() => controller.abort(), leaseDeadline - performance.now());
    renew = setTimeout(() => void authorizeTransfer().catch(() => controller.abort()),
      leaseDeadline - performance.now() - TRANSFER_LEASE_MS / 2);
  };
  const authorizeTransfer = async () => {
    const checkedAt = performance.now();
    expires ??= setTimeout(() => controller.abort(), TRANSFER_LEASE_MS);
    const allowed = await authority!.recheck();
    if (!allowed) {
      controller.abort();
      throw new DriveIngressError(403, "suspended");
    }
    // A grant that arrived after its own lease is a slow authority, not a suspension.
    if (performance.now() >= Math.min(leaseDeadline, checkedAt + TRANSFER_LEASE_MS)) {
      controller.abort();
      throw new DriveIngressError(503, "provider_unavailable");
    }
    controller.signal.throwIfAborted();
    armLease(checkedAt);
  };
  try {
  if (authority) {
    if (performance.now() < authority.checkedAt + TRANSFER_LEASE_MS) armLease(authority.checkedAt);
    else await authorizeTransfer();
  }
  const method = request.method ?? "GET";
  const headers = permittedHeaders(request);
  // Fetch decodes compressed responses. Ask the private origin for identity
  // encoding so DAV bytes, lengths and ETags keep their original relationship.
  headers.set("accept-encoding", "identity");
  if (token) headers.set("authorization", `Bearer ${token}`);
  if (privateToken) headers.set("x-access-token", privateToken);
  // Only start reading after authorization. Pipe directly over Node HTTP streams
  // without Node<->Web Readable double-bridging while keeping a detachable forwarder
  // so an early upstream refusal never destroys the client socket.
  const upload = method === "GET" || method === "HEAD" ? undefined
    : request.pipe(new Transform({
        transform(chunk, _encoding, done) {
          touch();
          if (controller.signal.aborted) done(controller.signal.reason);
          else done(null, chunk);
        },
      }));
  upload?.on("error", () => {});
  const target = upstreamUrl(request, privateToken ? { ...config, openCloudOrigin: config.openCloudTransferOrigin } : config);
  const outgoingHeaders: Record<string, string> = {};
  headers.forEach((value, name) => { outgoingHeaders[name] = value; });
  const upstream = await new Promise<IncomingMessage>((resolve, reject) => {
    const reqFn = target.protocol === "https:" ? httpsRequest : httpRequest;
    const agent = target.protocol === "https:" ? UPSTREAM_HTTPS_AGENT : UPSTREAM_HTTP_AGENT;
    const upstreamReq = reqFn(target, {
      method,
      headers: outgoingHeaders,
      agent,
      signal: controller.signal,
    }, resolve);
    upstreamReq.on("error", reject);
    if (upload) upload.pipe(upstreamReq);
    else upstreamReq.end();
  });
  const upstreamStatus = upstream.statusCode ?? 502;
  const upstreamHeaders = new Headers();
  for (const [name, value] of Object.entries(upstream.headers)) {
    if (value === undefined) continue;
    if (Array.isArray(value)) {
      for (const item of value) upstreamHeaders.append(name, item);
    } else {
      upstreamHeaders.set(name, value);
    }
  }
  touch();
  controller.signal.throwIfAborted();
  // Match fetch({ redirect: "error" }): never follow or relay unexpected upstream redirects.
  if ([301, 302, 303, 307, 308].includes(upstreamStatus) && upstreamHeaders.has("location")) {
    upstream.resume();
    throw new DriveIngressError(503, "provider_unavailable");
  }
  // A quota refusal can arrive before upstream consumes the upload. Drain the
  // remainder locally so the next request on this connection can be parsed.
  if (upload && (upstreamStatus < 200 || upstreamStatus >= 300) && !request.readableEnded) {
    request.unpipe(upload);
    request.resume();
  }
  observe?.(upstreamStatus, upstreamHeaders);
  // no-transform: Cloudflare fronts drive.atumplatform.com and may rewrite text/html bodies
  // (analytics/obfuscation injection) or recompress. DAV clients (rclone bisync) require GET bytes
  // to equal the PROPFIND size, so the edge must pass every body through untouched.
  const responseHeaders: Record<string, string> = { "cache-control": "private, no-store, no-transform" };
  upstreamHeaders.forEach((value, name) => {
    if (!RESPONSE_HEADERS.has(name)) return;
    if (name === "location") {
      // Internal transfers use the loopback data gateway, keeping its CS3
      // credentials off the public MAS boundary. TUS clients must resume via
      // the public ingress with their own freshly checked companion bearer.
      const location = new URL(value, config.openCloudOrigin);
      if (location.username || location.password || location.hash) throw new DriveIngressError(503, "provider_unavailable");
      if (location.origin === new URL(config.openCloudTransferOrigin).origin) {
        if (!location.pathname.startsWith("/data/")) throw new DriveIngressError(503, "provider_unavailable");
      } else if (location.origin !== new URL(config.openCloudOrigin).origin && location.origin !== new URL(config.publicOrigin).origin) {
        throw new DriveIngressError(503, "provider_unavailable");
      }
      responseHeaders[name] = new URL(location.pathname + location.search, config.publicOrigin).toString();
    } else responseHeaders[name] = value;
  });
  response.writeHead(upstreamStatus, responseHeaders);
  if (method === "HEAD" || upstreamStatus === 204 || upstreamStatus === 304) {
    upstream.resume();
    response.end();
    return;
  }
  upstream.on("data", touch);
  await pipeline(upstream, response, { signal: controller.signal });
  } finally {
    clearTimeout(renew); clearTimeout(expires);
    clearTimeout(idle!); controller.abort(); request.off("aborted", disconnected);
    response.off("close", disconnected);
  }
}

// ── Uploads in flight, per person ───────────────────────────────────────────────────────────
// OpenCloud 7.2.5 checks the quota once, when an upload starts (reva: InitiateUpload), against
// what is already committed: uploads still running, and a TUS upload's bytes until it finishes,
// are not counted, and a finished upload is never checked again. So N uploads started together
// into an empty 1 GiB space all pass and commit N GiB, and so do N TUS uploads created one after
// another and finished later. The ledger keeps each person's uploads in flight within one quota's
// worth of bytes: a PUT's Content-Length while it runs, a TUS upload's Upload-Length from its
// creation until it finishes, one server-side COPY at a time (its size is OpenCloud's to know).
// One upload is admitted whatever its size while little else runs (OpenCloud's own check judges
// it; the owner's space has no quota). What one person can commit past their quota is then about
// one quota, however they race it. A TUS upload this ingress did not see created (it restarted,
// or the upload sat idle for an hour and was let go) answers 404, and the engine starts that file
// again; an idle upload let go can never be finished past the ledger.

export type KeyedHoldState = "claiming" | "active" | "ambiguous";
interface KeyedHold { bytes: number; token: symbol; state: KeyedHoldState; createdAt: number }
interface UploadSession { length: number; seen: number; created: number }
interface UploadPerson { reserved: number; requests: number; copies: number; sessions: Map<string, UploadSession>; keyed: Map<string, KeyedHold>; held: Map<string, number> }
export interface UploadTicket {
  /** The upstream answer (before it is relayed): a TUS creation becomes a session, a finished one ends. */
  observe(status: number, headers: Headers): void;
  /** The request is over, however it ended. */
  done(): void;
}

const DECLARED = /^(?:0|[1-9][0-9]{0,15})$/;
function declared(value: string | string[] | undefined): number | undefined {
  return typeof value === "string" && DECLARED.test(value) ? Number(value) : undefined;
}

export class UploadLedger {
  private readonly people = new Map<string, UploadPerson>();
  readonly budget: number;
  readonly idleMs: number;
  readonly maxSessions: number;
  private readonly now: () => number;
  constructor(budget: number, now: () => number = Date.now, idleMs = 3_600_000, maxSessions = 64) {
    this.budget = budget; this.now = now; this.idleMs = idleMs; this.maxSessions = maxSessions;
  }

  /** Bytes this person has in flight (tests and logs). */
  reserved(subject: string): number { this.tidy(subject); return this.people.get(subject)?.reserved ?? 0; }

  private person(subject: string): UploadPerson {
    let person = this.people.get(subject);
    if (!person) { person = { reserved: 0, requests: 0, copies: 0, sessions: new Map(), keyed: new Map(), held: new Map() }; this.people.set(subject, person); }
    return person;
  }

  private forget(subject: string, person: UploadPerson): void {
    if (person.requests === 0 && person.copies === 0 && person.sessions.size === 0
      && person.keyed.size === 0 && person.held.size === 0 && this.people.get(subject) === person)
      this.people.delete(subject);
  }

  /** Lets go of TUS uploads idle past idleMs, or older than OpenCloud's 24 h upload expiry. */
  private tidy(subject: string): void {
    const person = this.people.get(subject);
    if (!person) return;
    const now = this.now();
    for (const [path, session] of person.sessions)
      if (now - session.seen > this.idleMs || now - session.created > 25 * 3_600_000) this.end(subject, path);
    this.forget(subject, person);
  }

  /** Every person's idle uploads (the server's periodic sweep). */
  sweep(): void { for (const subject of [...this.people.keys()]) this.tidy(subject); }

  private end(subject: string, path: string): void {
    const person = this.people.get(subject);
    const session = person?.sessions.get(path);
    if (!person || !session) return;
    person.sessions.delete(path);
    person.reserved -= session.length;
    this.forget(subject, person);
  }

  /**
   * An upload request of an authorized route, or undefined when it is none: a TUS upload of
   * theirs this ingress saw created (PATCH, HEAD, DELETE on its Location), a PUT, a TUS creation
   * (POST with Upload-Length) or a COPY. Throws 429 `too_many_uploads` past the budget, 404
   * `upload_not_found` for a transfer path it does not know.
   */
  admit(subject: string, method: string, path: string, headers: IncomingMessage["headers"]): UploadTicket | undefined {
    this.tidy(subject);
    const session = this.people.get(subject)?.sessions.get(path);
    if (session && ["PATCH", "HEAD", "DELETE"].includes(method)) {
      session.seen = this.now();
      return {
        observe: (status, answer) => {
          if (status === 404 || status === 410 || (method === "DELETE" && status >= 200 && status < 300)
            || (status >= 200 && status < 300 && answer.get("upload-offset") === String(session.length))) this.end(subject, path);
          else session.seen = this.now();
        },
        done: () => { if (this.people.get(subject)?.sessions.get(path) === session) session.seen = this.now(); },
      };
    }
    if (path.startsWith("/data/") && ["PATCH", "HEAD", "DELETE"].includes(method)) throw new DriveIngressError(404, "upload_not_found");
    const person = this.person(subject);
    if (method === "COPY") {
      if (person.copies >= 1) { this.forget(subject, person); throw new DriveIngressError(429, "too_many_uploads", 30); }
      person.copies += 1;
      return { observe: () => {}, done: () => { person.copies -= 1; this.forget(subject, person); } };
    }
    const creation = method === "POST" && headers["upload-length"] !== undefined;
    if (method !== "PUT" && !creation) { this.forget(subject, person); return undefined; }
    // Unknown or unreadable sizes count as a whole budget.
    const bytes = declared(creation ? headers["upload-length"] : headers["content-length"]) ?? this.budget;
    if ((person.reserved > this.budget / 64 && person.reserved + bytes > this.budget) || (creation && person.sessions.size >= this.maxSessions)) {
      this.forget(subject, person);
      throw new DriveIngressError(429, "too_many_uploads", 30);
    }
    person.reserved += bytes;
    person.requests += 1;
    let kept = false;
    return {
      observe: (status, answer) => {
        if (!creation || status !== 201 || answer.get("upload-offset") === String(bytes)) return;
        const location = answer.get("location");
        if (!location) return;
        let key: string;
        try { key = new URL(location, "http://upload.invalid").pathname; } catch { return; }
        if (person.sessions.has(key)) return;
        const now = this.now();
        person.sessions.set(key, { length: bytes, seen: now, created: now });
        kept = true;
      },
      done: () => {
        person.requests -= 1;
        if (!kept) person.reserved -= bytes;
        this.forget(subject, person);
      },
    };
  }

  /**
   * Synchronously acquires a keyed RD-9 claim hold before SQL `claim` is awaited
   * (Plan §4.9 & §15 Binding Amendment D). Shares the single per-subject `reserved`
   * budget with ordinary engine uploads and enforces single-holder release via `token`.
   */
  acquireClaimHold(
    subject: string,
    key: string,
    bytes: number,
  ): { status: "acquired"; token: symbol } | { status: "already_held" } | { status: "over_budget"; retryAfterSeconds: number } {
    this.tidy(subject);
    const person = this.person(subject);
    if (person.keyed.has(key)) return { status: "already_held" };
    if (person.keyed.size >= this.maxSessions || bytes > this.budget || person.reserved + bytes > this.budget) {
      this.forget(subject, person);
      return { status: "over_budget", retryAfterSeconds: 30 };
    }
    const token = Symbol(key);
    person.held.delete(key);
    person.keyed.set(key, { bytes, token, state: "claiming", createdAt: this.now() });
    person.reserved += bytes;
    return { status: "acquired", token };
  }

  promoteKeyedHold(subject: string, key: string, token?: symbol): boolean {
    const hold = this.people.get(subject)?.keyed.get(key);
    if (!hold || (token !== undefined && hold.token !== token)) return false;
    hold.state = "active";
    return true;
  }

  /** Marks a claim hold ambiguous after a timed-out/unclear SQL `claim` RPC; retains reserved bytes. */
  markKeyedAmbiguous(subject: string, key: string, token: symbol): boolean {
    const hold = this.people.get(subject)?.keyed.get(key);
    if (!hold || hold.token !== token) return false;
    hold.state = "ambiguous";
    return true;
  }

  /** Releases a keyed claim hold only when the caller presents the winning holder's exact token. */
  releaseKeyedHold(subject: string, key: string, token: symbol): boolean {
    const person = this.people.get(subject);
    const hold = person?.keyed.get(key);
    if (!person || !hold || hold.token !== token) return false;
    person.keyed.delete(key);
    person.reserved -= hold.bytes;
    this.forget(subject, person);
    return true;
  }

  /** Releases a keyed reservation once SQL durably reached a final/sealed state or reaped the row. */
  releaseKeyedByKey(subject: string, key: string): boolean {
    const person = this.people.get(subject);
    if (!person) return false;
    let changed = person.held.delete(key);
    const hold = person.keyed.get(key);
    if (hold) {
      person.keyed.delete(key);
      person.reserved -= hold.bytes;
      changed = true;
    }
    this.forget(subject, person);
    return changed;
  }

  /**
   * Binding Amendment D: required before EVERY dispatch or byte-forwarding step
   * (including replay of an already-`reserved` key). If a live keyed reservation
   * is missing, applies the exact startup fit-or-hold rule against combined capacity.
   */
  requireKeyedReservation(
    subject: string,
    key: string,
    bytes: number,
  ): { status: "admitted" } | { status: "held"; retryAfterSeconds: number } {
    this.tidy(subject);
    const person = this.person(subject);
    const existing = person.keyed.get(key);
    if (existing) {
      if (existing.state === "ambiguous") existing.state = "active";
      return { status: "admitted" };
    }
    if (person.keyed.size >= this.maxSessions || bytes > this.budget || person.reserved + bytes > this.budget) {
      person.held.set(key, bytes);
      return { status: "held", retryAfterSeconds: 30 };
    }
    person.held.delete(key);
    person.keyed.set(key, { bytes, token: Symbol(key), state: "active", createdAt: this.now() });
    person.reserved += bytes;
    return { status: "admitted" };
  }

  /**
   * Startup snapshot restore (Plan §4.9): idempotent by key, never evicts an engine
   * ticket, marks non-fitting reservations `held` until combined capacity drains.
   */
  restoreKeyedReservations(
    rows: ReadonlyArray<{ subject: string; operationKey: string; byteLength: number }>,
  ): { admitted: number; held: number } {
    let admitted = 0;
    let held = 0;
    for (const row of rows) {
      this.tidy(row.subject);
      const person = this.person(row.subject);
      if (person.keyed.has(row.operationKey)) continue;
      if (person.keyed.size < this.maxSessions && row.byteLength <= this.budget && person.reserved + row.byteLength <= this.budget) {
        person.held.delete(row.operationKey);
        person.keyed.set(row.operationKey, { bytes: row.byteLength, token: Symbol(row.operationKey), state: "active", createdAt: this.now() });
        person.reserved += row.byteLength;
        admitted += 1;
      } else {
        person.held.set(row.operationKey, row.byteLength);
        held += 1;
      }
    }
    return { admitted, held };
  }

  /** Observability helper for tests and diagnostics. */
  keyedState(subject: string, key: string): KeyedHoldState | "held" | "absent" {
    const person = this.people.get(subject);
    if (!person) return "absent";
    const active = person.keyed.get(key);
    if (active) return active.state;
    return person.held.has(key) ? "held" : "absent";
  }
}

/** The route family of a refused request, for its log line: never an ID or a name. */
const FAMILIES = new Set(["status.php", "status", ".well-known", "data", "app", "webdav", "dav", "remote.php", "ocs", "graph", "atum",
  "s", "public.php", "index.php"]);
function refusalLine(method: string, path: string, error: DriveIngressError): string {
  const first = path.split("/")[1] ?? "";
  return `drive_ingress_refused status=${error.status} reason=${error.reason} method=${/^[A-Z]{1,16}$/.test(method) ? method : "other"}`
    + ` route=${FAMILIES.has(first) ? first : "other"}`;
}

const DEFAULT_MAX_PRIVATE_SESSIONS = 4096;

export function createDriveIngress(config: DriveIngressConfig, dependencies: { companyMountCheck?: (digest: string) => Promise<MountIdentity | null>; mountCheck?: (digest: string) => Promise<MountIdentity | null>; mountUserToken?: (userId: string) => Promise<string>; mountPrivate?: OpenCloudPrivateConfig; introspect?: (token: string) => Promise<string>; subjectCheck?: SubjectCheck; provisionRequest?: ProvisionRequest; taskFiles?: (request: IncomingMessage, response: ServerResponse) => Promise<void>; companyFiles?: (request: IncomingMessage, response: ServerResponse) => Promise<void>; driveShares?: (request: IncomingMessage, response: ServerResponse) => Promise<void>; driveWrite?: DriveWriteHandler; uploads?: UploadLedger; log?: (line: string) => void; listingWindowMs?: number; maxPrivateSessions?: number } = {}): Server {
  const privateSessions = new Map<string, { token: string; until: number }>();
  const maxPrivateSessions = Math.max(0, dependencies.maxPrivateSessions ?? DEFAULT_MAX_PRIVATE_SESSIONS);
  const mintUserToken = dependencies.mountUserToken ?? (dependencies.mountPrivate
    ? (userId: string) => machineUserToken(dependencies.mountPrivate!, userId) : undefined);
  const getMountUserToken = mintUserToken && (async (userId: string) => {
    const now = Date.now();
    const cached = privateSessions.get(userId);
    if (cached) {
      if (cached.until > now) {
        privateSessions.delete(userId);
        privateSessions.set(userId, cached);
        return cached.token;
      }
      privateSessions.delete(userId);
    }
    const token = await mintUserToken(userId);
    // Authenticate supplied the session. Its JWT expiry only bounds cache retention.
    // Opaque/unknown lifetimes are used once.
    if (maxPrivateSessions > 0) {
      try {
        const { exp } = JSON.parse(Buffer.from(token.split(".")[1]!, "base64url").toString());
        if (typeof exp === "number" && Number.isFinite(exp) && exp * 1000 > Date.now()) {
          privateSessions.delete(userId);
          while (privateSessions.size >= maxPrivateSessions) {
            const oldest = privateSessions.keys().next().value;
            if (oldest === undefined) break;
            privateSessions.delete(oldest);
          }
          privateSessions.set(userId, { token, until: Math.min(exp * 1000, now + 3600_000) });
        }
      } catch { /* No known lifetime, no cache. */ }
    }
    return token;
  });
  const introspect = dependencies.introspect ?? masIntrospector(config);
  const subjectCheck = dependencies.subjectCheck ?? supabaseSubjectCheck(config);
  const provisionRequest = dependencies.provisionRequest ?? supabaseProvisionRequest(config);
  const uploads = dependencies.uploads ?? new UploadLedger(config.uploadBudgetBytes ?? 2 ** 30);
  const personalCheck = dependencies.mountCheck ?? mountTokenCheck(config);
  // rclone lists sibling directories concurrently. Coalesce arrivals already
  // queued before the SQL read without an unconditional 25 ms PROPFIND sleep.
  // Never join an in-flight read or reuse its result.
  const listings = new Map<string, { count: number; decision: Promise<MountIdentity | null> }>();
  const listingWindowMs = dependencies.listingWindowMs ?? 0;
  function checkListing(digest: string) {
    const waiting = listings.get(digest);
    if (waiting) {
      if (++waiting.count === 8) listings.delete(digest);
      return waiting.decision;
    }
    if (listings.size >= 128) return personalCheck(digest);
    const gate = listingWindowMs > 0 ? sleep(listingWindowMs) : Promise.resolve();
    const decision = gate.then(() => {
      // A full group may already have been replaced by the next group.
      if (listings.get(digest)?.decision === decision) listings.delete(digest);
      return personalCheck(digest);
    });
    listings.set(digest, { count: 1, decision });
    return decision;
  }
  const log = dependencies.log ?? ((line: string) => console.warn(line));
  const sweep = setInterval(() => {
    const now = Date.now();
    for (const [id, session] of privateSessions) if (session.until <= now) privateSessions.delete(id);
    uploads.sweep();
    if (dependencies.driveWrite) void dependencies.driveWrite.sweep().catch(() => {});
  }, 300_000); sweep.unref();
  const server = createServer(async (request, response) => {
    // A client that leaves while its first connect waits for provisioning stops the polling.
    const abandoned = new AbortController();
    response.once("close", () => abandoned.abort());
    try {
      const method = request.method ?? "GET";
      const path = new URL(request.url ?? "/", "http://drive-ingress.invalid").pathname;
      if (path.startsWith("/atum/drive-shares/")) {
        if (!dependencies.driveShares) {
          response.writeHead(503, { "cache-control": "no-store", "content-type": "application/json" });
          response.end(JSON.stringify({ schemaVersion: 1, error: "matrix_503", reason: "provider_unavailable" }));
          return;
        }
        return await dependencies.driveShares(request, response);
      }
      // Company files use one short exact platform grant and private service custody. They are
      // neither a human Drive request nor a cloud-controller task-file credential, and stay off
      // unless the protected company-files config is mounted for this deployment.
      if (path.startsWith("/atum/company-files/")) {
        if (!dependencies.companyFiles) throw new DriveIngressError(503,"provider_unavailable");
        return await dependencies.companyFiles(request,response);
      }
      // Cloud task files are a separate authority, not a human Drive request: the broker
      // (task-file-broker.ts) checks each executor/grant/invocation against the platform's DA
      // with its own machine key, so neither MAS introspection nor the human subject allowlist
      // applies. It is off unless ATUM_DRIVE_TASK_FILES_CONFIG_FILE names its protected config
      // (503 here otherwise); production's render.py refuses to set it until it is reviewed
      // for that deployment.
      if (path.startsWith("/atum/task-files/")) {
        if (!dependencies.taskFiles) throw new DriveIngressError(503,"provider_unavailable");
        return await dependencies.taskFiles(request,response);
      }
      // Anonymous and credential-blind: whether Drive is open to every account (no allowlist),
      // so the desktop sets Drive up on its own only then. Says nothing about any account.
      if (path === "/atum/open") {
        if (method !== "GET" && method !== "HEAD") throw new DriveIngressError(403, "route_not_allowed");
        const body = JSON.stringify({ open: config.allowedSubjects === undefined });
        response.writeHead(200, { "content-type": "application/json", "cache-control": "no-store", "content-length": String(Buffer.byteLength(body)) });
        response.end(method === "HEAD" ? undefined : body);
        return;
      }
      if (publicLinkRoute(method, path)) throw new DriveIngressError(403, "public_links_disabled");
      // The two public discovery/status paths are unauthenticated, not an
      // alternate Basic/cookie-authentication route around the ingress.
      rejectForbiddenCredential(request);
      // Desktop uses authenticated WebFinger after OAuth to discover its server
      // instance. A supplied bearer must take the protected path and reach
      // OpenCloud; discarding it would return only public issuer discovery.
      // Status is always public and strips the bearer: Desktop probes it with
      // its old token while preparing refresh. Protecting that probe would
      // prevent an expired credential from reaching the token endpoint.
      if (ALLOWLIST.has(`${method} ${path}`) && (!request.headers.authorization || path === "/status.php"))
        return await proxy(request, response, config);
      const token = tokenFrom(request);
      if (token.startsWith("atd1_") || token.startsWith("atd2_")) {
        const companyMount = token.startsWith("atd2_");
        if (!/^atd[12]_[a-f0-9]{64}$/.test(token)) throw new DriveIngressError(401, "inactive");
        const digest = createHash("sha256").update(token).digest("hex");
        const checkMount = companyMount
          ? (dependencies.companyMountCheck ?? mountTokenCheck(config, fetch, true))
          : personalCheck;
        const checkedAt = performance.now();
        const identity = await (!companyMount && method === "PROPFIND" ? checkListing(digest) : checkMount(digest));
        if (!identity || (companyMount && !identity.folder)) throw new DriveIngressError(401, "inactive");
        if (!companyMount && config.allowedSubjects && !config.allowedSubjects.has(identity.subject)) throw new DriveIngressError(403, "not_allowed");
        const checkPath = (value: string) => {
          const parts = segmentsOf(value);
          const folder = companyMount ? identity.folder!.split("/") : [];
          if (parts[0] !== "dav" || parts[1] !== "spaces" || parts[2] !== identity.spaceId
              || parts.some(part => /\\|%(?:2e|2f|5c|00|25)/i.test(part))
              || folder.some((segment, index) => parts[index + 3] !== segment)) throw new DriveIngressError(403, "not_owner");
        };
        checkPath(path);
        if (["DELETE", "MOVE"].includes(method) && segmentsOf(path).length === 3)
          throw new DriveIngressError(403, "route_not_allowed");
        if (!["GET", "HEAD", "OPTIONS", "PROPFIND", "PROPPATCH", "MKCOL", "PUT", "DELETE", "COPY", "MOVE"].includes(method))
          throw new DriveIngressError(403, "route_not_allowed");
        if (new URL(request.url!, config.publicOrigin).search) throw new DriveIngressError(403, "route_not_allowed");
        if (companyMount) {
          if (!["GET", "HEAD", "OPTIONS", "PROPFIND"].includes(method) || request.headers.destination)
            throw new DriveIngressError(403, "route_not_allowed");
          if (method === "PROPFIND") {
            const depth = request.headers.depth ?? "0";
            if (depth !== "0" && depth !== "1") throw new DriveIngressError(403, "depth_not_allowed");
            request.headers.depth = depth;
          }
        }
        const route = classify(method, segmentsOf(path));
        if (method === "PROPFIND" && /^\s*infinity\s*$/i.test(String(request.headers.depth ?? "")))
          throw new DriveIngressError(403, "depth_not_allowed");
        checkDestination(request, config, route, identity.subject, { known: true, kind: "human", state: "active", boundAsAgent: false, mappingState: "active", personalSpaceId: identity.spaceId });
        if (request.headers.destination) checkPath(new URL(String(request.headers.destination)).pathname);
        if (!getMountUserToken) throw new DriveIngressError(503, "provider_unavailable");
        const privateToken = await getMountUserToken(identity.userId);
        const upload = uploads.admit(identity.subject, method, path, request.headers);
        try { await proxy(request, response, config, undefined, (status, headers) => {
          if (status === 401) privateSessions.delete(identity.userId);
          upload?.observe(status, headers);
        }, privateToken, { checkedAt, recheck: async () => {
          const current = await checkMount(digest);
          return current?.subject === identity.subject && current.userId === identity.userId && current.spaceId === identity.spaceId && current.folder === identity.folder;
        } }); }
        finally { upload?.done(); }
        return;
      }
      const subject = await introspect(token);
      // Before SQL: someone outside the allowlist learns nothing about their mapping.
      if (config.allowedSubjects && !config.allowedSubjects.has(subject)) throw new DriveIngressError(403, "not_allowed");
      // Who first (and, on a first connect, their account created), then what: the route must
      // be one Drive serves and name only the caller's own space, user or files.
      const { facts, checkedAt } = await activeFacts(config, subject, subjectCheck, provisionRequest, abandoned.signal);
      if (dependencies.driveWrite && path.startsWith("/atum/drive-write/")) {
        return await dependencies.driveWrite.handle({
          request, response, method, path, token, subject, facts, checkedAt, abandoned: abandoned.signal,
          recheckAuthority: async () => {
            const current = await subjectCheck(config.issuer, subject);
            return current.known && current.kind === "human" && current.state === "active" && !current.boundAsAgent
              && current.mappingState === "active" && current.personalSpaceId === facts.personalSpaceId;
          },
        });
      }
      const route = classify(method, segmentsOf(path));
      if (!owns(route, subject, facts)) throw new DriveIngressError(403, "not_owner");
      // An unbounded listing, even of one's own space: OpenCloud refuses it by default
      // (OCDAV_ALLOW_PROPFIND_DEPTH_INFINITY), and Drive's engine lists one level at a time.
      if (method === "PROPFIND" && /^\s*infinity\s*$/i.test(String(request.headers.depth ?? "")))
        throw new DriveIngressError(403, "depth_not_allowed");
      checkDestination(request, config, route, subject, facts);
      checkTrashRestoreOverwrite(request, route);
      const upload = uploads.admit(subject, method, path, request.headers);
      try { await proxy(request, response, config, token, upload ? (status, headers) => upload.observe(status, headers) : undefined,
        undefined, { checkedAt, recheck: async () => {
          const current = await subjectCheck(config.issuer, subject);
          return current.known && current.kind === "human" && current.state === "active" && !current.boundAsAgent
            && current.mappingState === "active" && current.personalSpaceId === facts.personalSpaceId;
        } }); }
      finally { upload?.done(); }
    } catch (error) {
      if (response.headersSent || response.destroyed || abandoned.signal.aborted) { response.destroy(); return; }
      const refusal = error instanceof DriveIngressError ? error : new DriveIngressError(503, "provider_unavailable");
      // One line per refusal: status, reason, method and route family; never an ID or a token.
      log(refusalLine(request.method ?? "", new URL(request.url ?? "/", "http://drive-ingress.invalid").pathname, refusal));
      return denied(request, response, refusal);
    }
  });
  server.on("close", () => {
    clearInterval(sweep);
    privateSessions.clear();
  });
  return server;
}

export interface MountIdentity { subject: string; userId: string; spaceId: string; folder?: string }
/** No verification cache. SQL rechecks runtime, host, principal and mapping per request. */
export function mountTokenCheck(config: DriveIngressConfig, request = fetch, company = false) {
  const rpc = company ? "company_drive_mount_token_verify" : "drive_mount_token_verify";
  return async (digest: string): Promise<MountIdentity | null> => {
    try {
      const response = await request(new URL(`rest/v1/rpc/${rpc}`, config.supabaseUrl), {
        method: "POST", redirect: "error", signal: AbortSignal.timeout(5000),
        headers: { Authorization: `Bearer ${config.authorityToken}`, apikey: config.supabaseApiKey,
          "Content-Type": "application/json", "Content-Profile": "atum", "Accept-Profile": "atum" },
        body: JSON.stringify({ p_digest: digest }),
      });
      if (!response.ok) throw new Error();
      const data = await boundedJson(response);
      if (data === null) return null;
      const subject = company ? /^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/ : SUBJECT;
      if (!data || !subject.test(data.subject) || !/^[A-Za-z0-9-]{1,255}$/.test(data.userId)
          || !/^[A-Za-z0-9$._:-]{1,512}$/.test(data.spaceId)
          || (company && !/^(?:Shared|Leadership|OwnerAdmin|Channels\/[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12})$/.test(data.folder)))
        throw new Error();
      return data;
    } catch { throw new DriveIngressError(503, "provider_unavailable"); }
  };
}
