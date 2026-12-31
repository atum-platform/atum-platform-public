import assert from "node:assert/strict";
import { existsSync, readFileSync } from "node:fs";
import { resolve } from "node:path";
import type { TestContext } from "node:test";
import {
  verifyJwtEs256,
  type DecodedJwt,
  type Es256Jwk,
  type JwtPayload,
} from "./crypto.ts";
import type { FakeMasServer } from "./fake-mas.ts";
import {
  parseSetCookieHeader,
  rawHttpRequest,
  SyntheticRpClient,
  TestCookieJar,
  type HttpResponse,
} from "./synthetic-rp.ts";

export type ClientLifecycleStatus = "disabled" | "dark" | "cohort" | "live";
export type AtumLinkState = "never_linked" | "linked" | "unlinked";

export const PAIRWISE_SUB_PATTERN = /^ps_[A-Za-z0-9_-]{43}$/;
export const UUID_PATTERN =
  /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
export const LINK_ATTEMPT_PATTERN = /^[A-Za-z0-9_-]{43}$/;

export const MAX_CODE_TTL_SECONDS = 60;
export const MAX_TOKEN_TTL_SECONDS = 300;
export const MAX_INTERACTION_TTL_SECONDS = 600;

/** Frozen discovery profile constraints per Master Plan §§2.2 & 3.3 (N-E1) */
export const FROZEN_DISCOVERY_EXPECTATIONS = {
  response_types_supported: ["code"],
  grant_types_supported: ["authorization_code"],
  subject_types_supported: ["pairwise"],
  id_token_signing_alg_values_supported: ["ES256"],
  token_endpoint_auth_methods_supported: ["private_key_jwt"],
  token_endpoint_auth_signing_alg_values_supported: ["ES256"],
  code_challenge_methods_supported: ["S256"],
  scopes_supported: ["openid"],
  authorization_response_iss_parameter_supported: true,
} as const;

/** Forbidden endpoints actively probed in N-E2 (must NEVER succeed even with valid credentials) */
export const FORBIDDEN_OP_ENDPOINTS = [
  { method: "POST", path: "/reg" },
  { method: "POST", path: "/register" },
  { method: "POST", path: "/oauth2/registration" },
  { method: "GET", path: "/me" },
  { method: "POST", path: "/me" },
  { method: "GET", path: "/userinfo" },
  { method: "POST", path: "/userinfo" },
  { method: "POST", path: "/token/introspection" },
  { method: "POST", path: "/introspect" },
  { method: "POST", path: "/oauth2/introspect" },
  { method: "POST", path: "/device/auth" },
  { method: "POST", path: "/oauth2/device" },
  { method: "GET", path: "/session/end" },
  { method: "POST", path: "/session/end" },
  { method: "GET", path: "/logout" },
  { method: "GET", path: "/interaction/dev-probe" },
  { method: "POST", path: "/interaction/dev-probe/confirm" },
] as const;

/**
 * Standard + Atum claims allowed in the frozen app ID token profile (Master Plan §2.2).
 * All other claims (especially `sid`, `email`, `phone_number`, `preferred_username`,
 * `name`, `picture`, upstream MAS sub, principal UUID, match hints) MUST be rejected!
 */
export const ALLOWED_BASE_ID_TOKEN_CLAIMS = new Set<string>([
  "iss",
  "sub",
  "aud",
  "iat",
  "exp",
  "nonce",
  "atum_installation_id",
  "atum_link_state",
  "atum_link_epoch",
]);

export const FORBIDDEN_ID_TOKEN_CLAIMS = [
  "sid",
  "email",
  "email_verified",
  "phone_number",
  "phone_number_verified",
  "preferred_username",
  "name",
  "given_name",
  "family_name",
  "picture",
  "upstream_sub",
  "mas_sub",
  "principal_id",
  "user_id",
  "match_hint",
  "fingerprint",
] as const;

export interface SyntheticClaimFixture {
  claimId: string;
  claimToken: string;
  appId: string;
  clientId: string;
  browserAttempt: string;
  accountRef?: string;
}

export interface OpAuditSnapshot {
  grantsCount: number;
  consentReceiptsCount: number;
  completionReceiptsCount: number;
  outboxEventsCount: number;
  principalsCount: number;
  rateLimitHits?: number;
}

export interface OpEndpoints {
  issuer: string;
  discovery: string;
  jwks: string;
  authorize: string;
  token: string;
  linkComplete: string;
  linkStatus?: string;
  upstreamCallback: string;
}

export interface OpTargetControl {
  /** Advance shared controlled clock by `seconds` (for expiry, overlap, and rate-limit recovery tests) */
  advanceClockSeconds(seconds: number): Promise<void>;
  /** Current clock epoch milliseconds */
  nowMs(): number;
  /** Restart OP process or return a secondary process URL sharing the exact same storage */
  getSecondaryOrigin?(): Promise<string | null>;
  restartPrimary?(): Promise<void>;
  /** Rotate OP ES256 signing key (keeping previous key in JWKS during overlap window) */
  rotateOpKeys?(): Promise<{ activeKid: string }>;
  /** Retire previous OP keys from JWKS (post-overlap expiry) */
  retireOldOpKeys?(): Promise<void>;
  /** Emergency compromise removal of an OP signing key by kid */
  removeOpKey?(kid: string): Promise<void>;
  /** Change a registered client's lifecycle status (disabled | dark | cohort | live) */
  setClientStatus?(clientId: string, status: ClientLifecycleStatus): Promise<void>;
  /** Update a registered client's public JWKS (for N-K1/N-K2 client key rotation tests) */
  setClientJwks?(clientId: string, jwks: { keys: Es256Jwk[] }): Promise<void>;
  /** Add or remove an upstream MAS sub from a cohort-gated client */
  setPrincipalCohortAccess?(masSub: string, clientId: string, allowed: boolean): Promise<void>;
  /** Set the principal's current link state & epoch for a given app */
  setPrincipalAppLinkState?(
    masSub: string,
    clientId: string,
    state: AtumLinkState,
    epoch: number,
  ): Promise<void>;
  /** Seed a valid bound pending claim for /link/complete tests */
  seedPendingClaim(params: {
    clientId: string;
    browserAttempt: string;
    accountRef?: string;
    expired?: boolean;
    unbound?: boolean;
    superseded?: boolean;
    wrongApp?: boolean;
  }): Promise<SyntheticClaimFixture>;
  /** Trigger simulated crash-after-commit before adapter cleanup (N-L4) */
  injectNextCompleteCrashAfterCommit?(): Promise<void>;
  /** Read authoritative storage snapshot to assert zero unauthorized mutations on negative tests */
  snapshotState?(): Promise<OpAuditSnapshot>;
  /** Inspect redacted storage/logs to assert zero raw upstream tokens or canary PII persisted */
  dumpRedactedStorageAndLogs?(): Promise<string>;
  /** Reset rate-limit buckets after N-R1 test */
  resetRateLimits?(): Promise<void>;
  /** Force OP JWKS cache refresh expiry for upstream MAS key rotation test */
  expireUpstreamJwksCache?(): Promise<void>;
}

export interface OpTarget {
  origin: string;
  endpoints: OpEndpoints;
  fakeMas: FakeMasServer;
  /** Primary live/cohort synthetic RP client (e.g. synthetic Moon) */
  primaryClient: SyntheticRpClient;
  /** Second isolated synthetic RP client for pairwise distinctness & cross-app swap tests */
  secondaryClient: SyntheticRpClient;
  /** Dark client (status=dark, must fail before MAS) */
  darkClient: SyntheticRpClient;
  /** Disabled client (status=disabled, must fail at every grant boundary) */
  disabledClient: SyntheticRpClient;
  /** Cohort-gated client (status=cohort, must refuse non-cohort principal after MAS) */
  cohortClient: SyntheticRpClient;
  /** Upstream MAS sub in the cohort allowlist */
  cohortAllowedMasSub: string;
  /** Upstream MAS sub NOT in the cohort allowlist */
  cohortDeniedMasSub: string;
  control: OpTargetControl;
}

export interface LoadedWs0Spec {
  contractPath: string;
  vectorsPath: string;
  contract: Record<string, unknown>;
  vectors: Record<string, unknown>;
}

/**
 * Read-only loader for WS-0 frozen spec pack (`spec/atum-id/v1/{contract.json,vectors.json}`).
 */
export function loadWs0SpecIfPresent(
  repoRoot = resolve(import.meta.dirname, "../../../.."),
): LoadedWs0Spec | null {
  const contractPath = resolve(repoRoot, "spec/atum-id/v1/contract.json");
  const vectorsPath = resolve(repoRoot, "spec/atum-id/v1/vectors.json");
  if (!existsSync(contractPath) || !existsSync(vectorsPath)) {
    return null;
  }
  return {
    contractPath,
    vectorsPath,
    contract: JSON.parse(readFileSync(contractPath, "utf8")) as Record<string, unknown>,
    vectors: JSON.parse(readFileSync(vectorsPath, "utf8")) as Record<string, unknown>,
  };
}

/** Every invocation boots an isolated real OP. Missing wiring is a hard failure. */
export async function resolveOpTarget(t: TestContext): Promise<OpTarget> {
  const { createTestTarget } = await import("./live-target.ts");
  return createTestTarget(t);
}

export interface DrivenFlowOptions {
  target: OpTarget;
  client: SyntheticRpClient;
  cookieJar?: TestCookieJar;
  masSub?: string;
  authorizeOverrides?: Record<string, string | undefined | null>;
  consentDecision?: "approve" | "decline" | "switch_account";
  /** Stop immediately after upstream callback and return consent page response */
  stopAtConsentPage?: boolean;
  /** Override Origin header on consent POST (for CSRF / cross-origin tests) */
  consentOriginOverride?: string | null;
  /** Override CSRF token on consent POST */
  consentCsrfOverride?: string | null;
  /** Extra headers on authorize or callback */
  extraHeaders?: Record<string, string>;
}

export interface DrivenFlowResult {
  cookieJar: TestCookieJar;
  authRequest: ReturnType<SyntheticRpClient["createAuthRequest"]>;
  authorizeResponse: HttpResponse;
  masAuthorizeResponse?: HttpResponse;
  upstreamCallbackResponse?: HttpResponse;
  consentPageResponse?: HttpResponse;
  consentPostResponse?: HttpResponse;
  resumeResponse?: HttpResponse;
  callbackUrl?: URL;
  code?: string;
  state?: string;
  iss?: string;
  error?: string;
  csrfToken?: string;
  consentActionUrl?: string;
  interactionUid?: string;
}

/** Submit only the controls on the selected hosted form, including the displayed versions. */
export function extractInteractionForm(res: HttpResponse, switching = false) {
  const kind = switching ? "switch" : "decision";
  const html = [...res.body.matchAll(/<form\b[^>]*>[\s\S]*?<\/form>/g)]
    .find(([tag]) => tag.includes('class="' + kind + '"'))?.[0];
  assert.ok(html, "Missing hosted " + kind + " form");
  const fields = Object.fromEntries([...html.matchAll(/<input [^>]*name="([^"]+)" value="([^"]+)"/g)]
    .map(m => [m[1], m[2]]));
  const actionUrl = html.match(/action="([^"]+)"/)?.[1];
  assert.ok(actionUrl && fields.csrf);
  return { csrfToken: fields.csrf, actionUrl, fields, copyDigest: fields.copy_digest };
}

/**
 * Drives the full browser-side OIDC authorization journey step-by-step without
 * auto-following redirects so every intermediate status, cookie, header, and
 * redirect can be asserted strictly.
 */
export async function driveAuthorizationFlow(
  options: DrivenFlowOptions,
): Promise<DrivenFlowResult> {
  const { target, client } = options;
  const cookieJar = options.cookieJar ?? new TestCookieJar();
  const masCookieJar = new TestCookieJar();
  if (options.masSub) {
    target.fakeMas.setDefaultSub(options.masSub);
  }

  const authRequest = client.createAuthRequest(
    target.endpoints.authorize,
    options.authorizeOverrides,
  );

  // Step 1: RP -> OP /auth
  let currentRes = await rawHttpRequest(authRequest.authorizeUrl, {
    method: "GET",
    cookieJar,
    headers: options.extraHeaders,
  });
  const authorizeResponse = currentRes;

  const result: DrivenFlowResult = {
    cookieJar,
    authRequest,
    authorizeResponse,
  };

  // Follow internal OP redirects until either MAS /authorize, consent page, or RP callback
  let hops = 0;
  while (
    (currentRes.status === 302 || currentRes.status === 303) &&
    hops < 8
  ) {
    hops += 1;
    const loc = currentRes.header("location");
    if (!loc) break;
    const nextUrl = new URL(loc, target.origin);

    // Did OP redirect directly back to the RP callback (e.g. error or completed grant)?
    if (nextUrl.origin === new URL(authRequest.redirectUri).origin) {
      result.callbackUrl = nextUrl;
      result.code = nextUrl.searchParams.get("code") ?? undefined;
      result.state = nextUrl.searchParams.get("state") ?? undefined;
      result.iss = nextUrl.searchParams.get("iss") ?? undefined;
      result.error = nextUrl.searchParams.get("error") ?? undefined;
      return result;
    }

    // Did OP redirect to Fake MAS /authorize?
    if (nextUrl.origin === target.fakeMas.getOrigin()) {
      const masRes = await rawHttpRequest(nextUrl.toString(), {
        method: "GET",
        cookieJar: masCookieJar,
      });
      result.masAuthorizeResponse = masRes;
      if (masRes.status !== 302 && masRes.status !== 303) {
        return result;
      }
      const backToOpLoc = masRes.header("location");
      if (!backToOpLoc) return result;

      // Step 2: MAS callback -> OP /upstream/callback
      const upstreamCbRes = await rawHttpRequest(backToOpLoc, {
        method: "GET",
        cookieJar,
        headers: {
          "sec-fetch-mode": "navigate",
          "sec-fetch-dest": "document",
        },
      });
      result.upstreamCallbackResponse = upstreamCbRes;
      currentRes = upstreamCbRes;
      continue;
    }

    // Internal OP redirect (e.g. /auth -> /interaction/:uid or /upstream/callback -> 303 /interaction/:uid)
    const uidMatch = nextUrl.pathname.match(/\/interaction\/([^/]+)/);
    if (uidMatch) {
      result.interactionUid = uidMatch[1];
    }
    currentRes = await rawHttpRequest(nextUrl.toString(), {
      method: "GET",
      cookieJar,
    });
  }

  result.consentPageResponse = currentRes;
  if (currentRes.status !== 200) return result;
  const decision = options.consentDecision ?? "approve";
  const switching = decision === "switch_account";
  const form = extractInteractionForm(currentRes, switching);
  result.csrfToken = form.csrfToken;
  const actionUrl = new URL(form.actionUrl, target.origin);
  assert.equal(actionUrl.origin, target.origin);
  result.consentActionUrl = actionUrl.href;
  if (options.stopAtConsentPage) return result;
  const postBody = new URLSearchParams(form.fields);
  if (!switching) postBody.set("decision", decision === "decline" ? "deny" : "approve");
  if (options.consentCsrfOverride === null) postBody.delete("csrf");
  else if (options.consentCsrfOverride !== undefined) postBody.set("csrf", options.consentCsrfOverride);

  const postHeaders: Record<string, string> = {
    "content-type": "application/x-www-form-urlencoded",
  };
  if (options.consentOriginOverride !== null) {
    postHeaders.origin = options.consentOriginOverride ?? target.origin;
  }

  const consentPostRes = await rawHttpRequest(actionUrl.href, {
    method: "POST",
    headers: postHeaders,
    body: postBody.toString(),
    cookieJar,
  });
  result.consentPostResponse = consentPostRes;

  // Follow resume redirects back to RP callback (or MAS prompt=login on switch_account)
  let resumeRes = consentPostRes;
  let resumeHops = 0;
  while ((resumeRes.status === 302 || resumeRes.status === 303) && resumeHops < 6) {
    resumeHops += 1;
    const loc = resumeRes.header("location");
    if (!loc) break;
    const nextUrl = new URL(loc, target.origin);

    if (nextUrl.origin === new URL(authRequest.redirectUri).origin) {
      result.resumeResponse = resumeRes;
      result.callbackUrl = nextUrl;
      result.code = nextUrl.searchParams.get("code") ?? undefined;
      result.state = nextUrl.searchParams.get("state") ?? undefined;
      result.iss = nextUrl.searchParams.get("iss") ?? undefined;
      result.error = nextUrl.searchParams.get("error") ?? undefined;
      return result;
    }

    if (nextUrl.origin === target.fakeMas.getOrigin()) {
      // switch_account redirected back to MAS with prompt=login
      result.resumeResponse = resumeRes;
      return result;
    }

    resumeRes = await rawHttpRequest(nextUrl.toString(), {
      method: "GET",
      cookieJar,
    });
  }

  result.resumeResponse = resumeRes;
  return result;
}

export interface FrozenIdTokenExpectation {
  issuer: string;
  clientId: string;
  nonce: string;
  jwks: ReadonlyArray<Record<string, unknown>>;
  nowSec: number;
  expectedLinkState?: AtumLinkState;
  expectLinkAttempt?: boolean;
  clockSkewSec?: number;
}

/**
 * Validates every invariant of the Master Plan §2.2 Frozen App Token Profile:
 * - ES256 signature against pinned issuer JWKS (rejects alg!=ES256, jku/jwk/x5u)
 * - exact iss (including trailing slash)
 * - scalar aud === client_id
 * - sub matches ^ps_[A-Za-z0-9_-]{43}$
 * - exp - iat <= 300s and fresh within clock skew
 * - exact nonce match
 * - atum_installation_id is valid UUID
 * - atum_link_state in {never_linked, linked, unlinked}
 * - atum_link_epoch integer: 0 for never_linked; 1..2147483647 for linked/unlinked
 * - atum_link_attempt present (43-char base64url) ONLY when never_linked + new-link approved
 * - strict allowlist: ZERO forbidden or unknown claims (no sid, email, phone, principal, etc.)
 */
export function assertFrozenIdTokenProfile(
  rawIdToken: string,
  expected: FrozenIdTokenExpectation,
): DecodedJwt {
  const decoded = verifyJwtEs256(rawIdToken, expected.jwks);
  assert.deepEqual(Object.keys(decoded.header).sort(), ["alg", "kid"]);
  const p = decoded.payload as JwtPayload;
  const skew = expected.clockSkewSec ?? 60;

  assert.equal(p.iss, expected.issuer, `ID token iss mismatch: got ${String(p.iss)}`);
  assert.equal(typeof p.aud, "string", "ID token aud must be a scalar string, not an array");
  assert.equal(p.aud, expected.clientId, `ID token aud mismatch: got ${String(p.aud)}`);
  assert.equal(p.nonce, expected.nonce, "ID token nonce mismatch");

  assert.equal(typeof p.sub, "string", "ID token sub must be string");
  assert.match(
    p.sub as string,
    PAIRWISE_SUB_PATTERN,
    `ID token sub must match ${PAIRWISE_SUB_PATTERN}: got ${String(p.sub)}`,
  );

  assert.equal(typeof p.iat, "number", "ID token iat must be numeric");
  assert.equal(typeof p.exp, "number", "ID token exp must be numeric");
  const ttl = (p.exp as number) - (p.iat as number);
  assert.ok(
    ttl > 0 && ttl <= MAX_TOKEN_TTL_SECONDS,
    `ID token TTL must be 1..${MAX_TOKEN_TTL_SECONDS}s, got ${ttl}s`,
  );
  assert.ok((p.exp as number) > expected.nowSec - skew, "ID token is expired");
  assert.ok((p.iat as number) <= expected.nowSec + skew, "ID token iat is in the future");

  assert.equal(
    typeof p.atum_installation_id,
    "string",
    "ID token atum_installation_id must be string UUID",
  );
  assert.match(
    p.atum_installation_id as string,
    UUID_PATTERN,
    `Invalid atum_installation_id UUID: ${String(p.atum_installation_id)}`,
  );

  const linkState = p.atum_link_state;
  assert.ok(
    linkState === "never_linked" || linkState === "linked" || linkState === "unlinked",
    `Invalid atum_link_state: ${String(linkState)}`,
  );
  if (expected.expectedLinkState !== undefined) {
    assert.equal(linkState, expected.expectedLinkState, "Unexpected atum_link_state");
  }

  const epoch = p.atum_link_epoch;
  assert.ok(
    typeof epoch === "number" && Number.isInteger(epoch),
    `atum_link_epoch must be an integer, got ${String(epoch)}`,
  );
  if (linkState === "never_linked") {
    assert.equal(epoch, 0, "never_linked requires atum_link_epoch === 0");
  } else {
    assert.ok(
      epoch >= 1 && epoch <= 2_147_483_647,
      `${linkState} requires atum_link_epoch in 1..2147483647, got ${epoch}`,
    );
  }

  const hasAttempt = Object.prototype.hasOwnProperty.call(p, "atum_link_attempt");
  if (linkState === "never_linked" && expected.expectLinkAttempt !== false) {
    if (expected.expectLinkAttempt === true) {
      assert.ok(hasAttempt, "Expected atum_link_attempt for approved never_linked transaction");
    }
    if (hasAttempt) {
      assert.equal(typeof p.atum_link_attempt, "string");
      assert.match(
        p.atum_link_attempt as string,
        LINK_ATTEMPT_PATTERN,
        `Invalid atum_link_attempt format: ${String(p.atum_link_attempt)}`,
      );
    }
  } else {
    assert.equal(
      hasAttempt,
      false,
      `atum_link_attempt is forbidden when atum_link_state=${linkState}`,
    );
  }

  // Strict claim allowlist check (N-C1 / G4 / A3)
  for (const forbidden of FORBIDDEN_ID_TOKEN_CLAIMS) {
    assert.equal(
      Object.prototype.hasOwnProperty.call(p, forbidden),
      false,
      `Forbidden claim "${forbidden}" leaked into ID token`,
    );
  }
  for (const key of Object.keys(p)) {
    if (key === "atum_link_attempt" && linkState === "never_linked") continue;
    assert.ok(
      ALLOWED_BASE_ID_TOKEN_CLAIMS.has(key),
      `Unexpected non-allowlisted claim "${key}" present in ID token`,
    );
  }

  return decoded;
}

export function assertOAuthErrorResponse(
  res: HttpResponse,
  expected: {
    status: number | number[];
    error: string | string[];
  },
): Record<string, unknown> {
  const allowedStatuses = Array.isArray(expected.status) ? expected.status : [expected.status];
  assert.ok(
    allowedStatuses.includes(res.status),
    `Expected HTTP status in ${JSON.stringify(allowedStatuses)}, got ${res.status} (body=${res.body})`,
  );
  const cacheControl = res.header("cache-control") ?? "";
  assert.match(
    cacheControl.toLowerCase(),
    /no-store/,
    `OAuth error response must include Cache-Control: no-store, got "${cacheControl}"`,
  );
  const data = res.json<Record<string, unknown>>();
  const allowedErrors = Array.isArray(expected.error) ? expected.error : [expected.error];
  assert.ok(
    typeof data.error === "string" && allowedErrors.includes(data.error),
    `Expected OAuth error in ${JSON.stringify(allowedErrors)}, got ${JSON.stringify(data)}`,
  );
  return data;
}

export function assertRedirectErrorResponse(
  res: HttpResponse,
  expected: {
    registeredRedirectUri: string;
    expectedIssuer: string;
    error: string | string[];
    expectedState?: string;
  },
): URL {
  assert.ok(
    res.status === 302 || res.status === 303,
    `Expected 302/303 redirect error, got ${res.status} (body=${res.body})`,
  );
  const loc = res.header("location");
  assert.ok(loc, "Redirect response missing Location header");
  const parsed = new URL(loc);
  const registered = new URL(expected.registeredRedirectUri);
  assert.equal(parsed.origin, registered.origin, "Redirect origin does not match registered URI");
  assert.equal(parsed.pathname, registered.pathname, "Redirect path does not match registered URI");
  assert.equal(parsed.searchParams.get("code"), null, "Error redirect must NOT include a code");

  const err = parsed.searchParams.get("error");
  const allowedErrors = Array.isArray(expected.error) ? expected.error : [expected.error];
  assert.ok(
    err !== null && allowedErrors.includes(err),
    `Expected redirect error in ${JSON.stringify(allowedErrors)}, got ${String(err)}`,
  );
  assert.equal(
    parsed.searchParams.get("iss"),
    expected.expectedIssuer,
    "RFC 9207 iss parameter must match exact OP issuer on error redirects",
  );
  if (expected.expectedState !== undefined) {
    assert.equal(parsed.searchParams.get("state"), expected.expectedState);
  }
  return parsed;
}

export function assertSecurityHeaders(
  res: HttpResponse,
  options: { requireCsp?: boolean; requireNoReferrer?: boolean } = {},
): void {
  const cc = (res.header("cache-control") ?? "").toLowerCase();
  assert.match(cc, /no-store/, `Expected Cache-Control: no-store, got "${cc}"`);

  if (options.requireNoReferrer !== false) {
    const rp = (res.header("referrer-policy") ?? "").toLowerCase();
    assert.match(rp, /no-referrer/, `Expected Referrer-Policy: no-referrer, got "${rp}"`);
  }

  if (options.requireCsp) {
    const csp = res.header("content-security-policy") ?? "";
    assert.match(
      csp.toLowerCase(),
      /frame-ancestors\s+'none'/,
      `CSP must include frame-ancestors 'none', got "${csp}"`,
    );
    assert.ok(
      !/script-src[^;]*https?:\/\//i.test(csp),
      `CSP must not allow third-party scripts: "${csp}"`,
    );
  }
}

export function assertHostCookieAttributes(
  setCookieHeaders: ReadonlyArray<string>,
  options: { requireSecure?: boolean } = {},
): void {
  const requireSecure = options.requireSecure ?? true;
  assert.ok(setCookieHeaders.length > 0, "Expected at least one Set-Cookie header");
  for (const raw of setCookieHeaders) {
    const c = parseSetCookieHeader(raw);
    assert.ok(
      c.name.startsWith("__Host-"),
      `OP cookie "${c.name}" must use __Host- prefix (raw: ${raw})`,
    );
    if (requireSecure) {
      assert.equal(c.secure, true, `Cookie "${c.name}" must set Secure`);
    }
    assert.equal(c.httpOnly, true, `Cookie "${c.name}" must set HttpOnly`);
    assert.equal(c.path, "/", `Cookie "${c.name}" must set Path=/`);
    assert.equal(c.domain, undefined, `Cookie "${c.name}" must NOT set Domain attribute`);
    assert.ok(
      c.sameSite?.toLowerCase() === "lax" || c.sameSite?.toLowerCase() === "strict",
      `Cookie "${c.name}" must set SameSite=Lax or Strict, got ${String(c.sameSite)}`,
    );
  }
}

export function assertNoSecretLeakage(
  surface: string,
  forbiddenSubstrings: ReadonlyArray<string>,
  label = "response",
): void {
  for (const secret of forbiddenSubstrings) {
    if (!secret) continue;
    assert.equal(
      surface.includes(secret),
      false,
      `Secret/canary leaked into ${label} (redacted length=${secret.length})`,
    );
  }
}

export async function assertNoStateMutation(
  control: OpTargetControl,
  before: OpAuditSnapshot | null,
  actionLabel: string,
): Promise<void> {
  if (!before || !control.snapshotState) return;
  const after = await control.snapshotState();
  assert.deepEqual(
    after,
    before,
    `Unauthorized state mutation detected during negative test (${actionLabel})`,
  );
}
