// @vitest-environment node
import { createHash, createPublicKey, generateKeyPairSync, verify, type JsonWebKey as CryptoJsonWebKey } from "node:crypto";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import {
  WORK_DESKTOP_PEER_ASSERTION_TYP,
  WORK_DESKTOP_PEER_LIMITS,
  WorkDesktopPeerAssertionClaims11Schema,
  WorkDesktopPeerAssertionMintResponseSchema,
} from "@atum/protocol";
import { GET as getDesktopPeerJwks } from "../../app/api/work/desktop-peer/jwks/route";
import { workDesktopPeerAssertionSigner } from "../atum-work-desktop-peer-assertion";
import { matrixRpcError, type MasAuthority, type MatrixAuthorityConfig, type Rpc } from "../matrix-authority";
import {
  matrixWorkMobileSync,
  mobilePeerSessionState,
  WorkMobileSyncHostsResponseSchema,
} from "../work-mobile-sync";

const OWNER = "06690000-0000-4000-8000-000000000001";
const MAC_A = "06690000-0000-4000-8000-000000000002";
const MAC_B = "06690000-0000-4000-8000-000000000003";
const ENV_A = "06690000-0000-4000-8000-000000000004";
const ISSUER = "https://auth.atum.test/";
const SUBJECT = "01JM0B11ESYNC0000000000001";
const SESSION_A = "01JM0B11ESESS0000000000001";
const SESSION_B = "01JM0B11ESESS0000000000002";
const COMBINED_SCOPE = "openid urn:atum:account urn:matrix:client:api:* urn:matrix:client:device:";
const IOS_DOMAIN_CLIENT = "01M4AFFPZJKYKMRFVGWZ1GP3FJ";
const IOS_COMBINED_CLIENT = "01MDQW96M08CJ0D1ZS9C69PAMX";
const MAC_DOMAIN_CLIENT = "01H00000000000000000000001";
const BROWSER_DOMAIN_CLIENT = "01H00000000000000000000002";
const NOW_MS = 1_800_000_000_789;
const NOW_SEC = Math.floor(NOW_MS / 1000);

const BASE_CONFIG: MatrixAuthorityConfig = {
  issuer: ISSUER,
  nativeClientId: MAC_DOMAIN_CLIENT,
  introspectionClientId: "introspect-client",
  introspectionClientSecret: "introspect-secret",
  operatorClientId: "operator-client",
  operatorClientSecret: "operator-secret",
  adminBaseUrl: "https://admin.atum.test/",
  iosDomainClientId: IOS_DOMAIN_CLIENT,
  iosMatrixClientId: "01M4AFFPZJKYKMRFVGWZ1GP3FK",
  iosCombinedClientId: IOS_COMBINED_CLIENT,
};

const HOST_AD = {
  enrollmentEpoch: 7,
  endpoint: "https://owner-mac.atumplatform.com",
  environmentId: ENV_A,
  routeEpoch: 9,
  expiresAtMs: NOW_MS + 600_000,
};

const ONLINE_ROW = {
  deviceServiceId: MAC_A,
  displayName: "MacBook Pro",
  enrollmentEpoch: 7,
  livenessState: "online" as const,
  lastSeenAt: "2026-12-20T00:00:00Z",
  companyRestricted: false,
  host: HOST_AD,
};

function configureDesktopPeerSigner(issuer?: string) {
  const pair = generateKeyPairSync("ed25519");
  const d = pair.privateKey.export({ format: "jwk" }).d!;
  const kid = createHash("sha256")
    .update(pair.publicKey.export({ format: "der", type: "spki" }))
    .digest("base64url");
  vi.stubEnv("ATUM_WORK_DESKTOP_PEER_ASSERTION_PRIVATE_KEY", d);
  vi.stubEnv("ATUM_WORK_DESKTOP_PEER_ASSERTION_KEY_ID", kid);
  if (issuer !== undefined) {
    vi.stubEnv("ATUM_WORK_DESKTOP_PEER_ASSERTION_ISSUER", issuer);
  }
  return { kid, d };
}

function assertSecurityHeaders(res: Response) {
  expect(res.headers.get("cache-control")).toBe("no-store");
  expect(res.headers.get("vary")).toBe("Authorization");
  expect(res.headers.get("x-content-type-options")).toBe("nosniff");
}

const masSession = (id: string, clientId: string, scope = "openid", patch: Record<string, unknown> = {}) => ({
  type: "oauth2-session", id,
  attributes: { user_id: SUBJECT, client_id: clientId, finished_at: null, scope, created_at: "2026-12-01T00:00:00Z", ...patch },
});

function buildHarness(opts: {
  sessions?: unknown[] | Error;
  next?: string;
  clientId?: string;
  scope?: string;
  introspection?: Record<string, unknown> | Error;
  enabled?: boolean;
  audience?: "internal" | "public" | "unknown" | Error;
  targetAudience?: "internal" | "public";
  rateLimitResult?: unknown | Error;
  hostsSnapshot?: unknown | Error;
  onHostLookup?: () => void;
  principalRow?: unknown | Error;
  nowMs?: number;
} = {}) {
  const clientId = opts.clientId ?? IOS_DOMAIN_CLIENT;
  const scope =
    opts.scope
    ?? (clientId === IOS_COMBINED_CLIENT
      ? "openid urn:atum:account urn:matrix:client:api:* urn:matrix:client:device:IOSCOMBINED1"
      : "openid");
  const rpcCalls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const introspectCalls: string[] = [];

  const adminReads: string[] = [];
  const mas: Pick<MasAuthority, "introspect" | "adminRead"> = {
    async adminRead(route) {
      adminReads.push(route);
      if (opts.sessions instanceof Error) throw opts.sessions;
      return { data: opts.sessions ?? [masSession(SESSION_A, clientId, scope)], links: { self: route, next: opts.next } };
    },
    async introspect(token) {
      introspectCalls.push(token);
      if (opts.introspection instanceof Error) throw opts.introspection;
      if (opts.introspection) return opts.introspection;
      const wallNowSec = Math.floor(Date.now() / 1000);
      return {
        active: true,
        token_type: "access_token",
        client_id: clientId,
        sub: SUBJECT,
        scope,
        nbf: wallNowSec - 60,
        exp: wallNowSec + 3600,
      };
    },
  };

  const rpc: Rpc = async (name, args) => {
    rpcCalls.push({ name, args });
    if (name === "work_mobile_sync_hosts_admitted" || name === "work_mobile_sync_mint_admitted") {
      if (opts.principalRow instanceof Error) throw opts.principalRow;
      const resolvedOwner =
        opts.principalRow && typeof opts.principalRow === "object" && "principal" in opts.principalRow
          ? (opts.principalRow as { principal?: unknown }).principal
          : OWNER;
      if (typeof resolvedOwner !== "string") return { status: "ok", ownerPrincipal: resolvedOwner, snapshot: null };
      if (opts.audience instanceof Error) throw opts.audience;
      const aud = opts.audience ?? "internal";
      const targetAud = args.p_target_audience;
      if (aud !== "internal" && !(aud === "public" && targetAud === "public")) {
        return { status: "capability_off" };
      }
      if (opts.rateLimitResult instanceof Error) throw opts.rateLimitResult;
      if (opts.rateLimitResult !== undefined) {
        const row = Array.isArray(opts.rateLimitResult) ? opts.rateLimitResult[0] : opts.rateLimitResult;
        if (!row || typeof row !== "object" || typeof (row as { allowed?: unknown }).allowed !== "boolean") {
          throw new Error("rate_limit_unavailable");
        }
        if (!(row as { allowed: boolean }).allowed) {
          return {
            status: "rate_limited",
            retryAfterSeconds: Math.max(1, Number((row as { retry_after_seconds?: unknown }).retry_after_seconds) || 60),
          };
        }
      }
      if (args.p_read_hosts === false) return { status: "invalid" };
      if (name === "work_mobile_sync_mint_admitted") return { status: "admitted", ownerPrincipal: resolvedOwner };
      opts.onHostLookup?.();
      if (opts.hostsSnapshot instanceof Error) throw opts.hostsSnapshot;
      const snap = "hostsSnapshot" in opts ? opts.hostsSnapshot : { ownerPrincipal: resolvedOwner, hosts: [ONLINE_ROW] };
      if (snap && typeof snap === "object" && "error" in snap && (snap as { error?: unknown }).error === "caller_denied") {
        return { status: "caller_denied" };
      }
      return { status: "ok", ownerPrincipal: resolvedOwner, snapshot: snap };
    }
    if (name === "matrix_resolve_principal") {
      if (opts.principalRow instanceof Error) throw opts.principalRow;
      return opts.principalRow ?? { issuer: ISSUER, subject: SUBJECT, principal: OWNER };
    }
    if (name === "roster_policy_effective") {
      if (opts.audience instanceof Error) throw opts.audience;
      if (opts.audience === "unknown") return { audience: "unexpected" };
      return { audience: opts.audience ?? "internal" };
    }
    if (name === "check_rate_limit") {
      if (opts.rateLimitResult instanceof Error) throw opts.rateLimitResult;
      return opts.rateLimitResult ?? [{ allowed: true, retry_after_seconds: 60 }];
    }
    if (name === "work_mobile_sync_hosts" || name === "work_mobile_sync_mint") {
      opts.onHostLookup?.();
      if (opts.hostsSnapshot instanceof Error) throw opts.hostsSnapshot;
      return "hostsSnapshot" in opts ? opts.hostsSnapshot : { ownerPrincipal: OWNER, hosts: [ONLINE_ROW] };
    }
    throw new Error(`unexpected rpc ${name}`);
  };

  const handler = matrixWorkMobileSync(BASE_CONFIG, mas, rpc, {
    enabled: () => opts.enabled ?? true,
    targetAudience: () => opts.targetAudience ?? "internal",
    nowMs: () => opts.nowMs ?? NOW_MS,
  });

  return { handler, rpcCalls, introspectCalls, adminReads };
}

function hostsReq(headers: Record<string, string> = {}, url = "https://api.atum.test/api/matrix/v1/work/mobile-sync/hosts", init: RequestInit = {}) {
  return new Request(url, {
    method: "GET",
    headers: { authorization: "Bearer ios-access-token", ...headers },
    ...init,
  });
}

function assertionReq(
  body: unknown = { targetDeviceServiceId: MAC_A },
  headers: Record<string, string> = {},
  url = "https://api.atum.test/api/matrix/v1/work/mobile-sync/assertion",
) {
  return new Request(url, {
    method: "POST",
    headers: {
      authorization: "Bearer ios-access-token",
      "content-type": "application/json",
      ...headers,
    },
    body: typeof body === "string" ? body : JSON.stringify(body),
  });
}

beforeEach(() => {
  for (const key of ["PRIVATE_KEY", "KEY_ID", "ISSUER"]) {
    vi.stubEnv("ATUM_WORK_DESKTOP_PEER_ASSERTION_" + key, undefined);
  }
});

afterEach(() => {
  vi.restoreAllMocks();
  vi.unstubAllEnvs();
});

describe("mobile-sync admission, security headers, and rate limits", () => {
  it("refuses forbidden headers, wrong methods, query strings, disabled flag, and missing/invalid bearer before MAS or SQL", async () => {
    const { handler, introspectCalls, rpcCalls } = buildHarness();

    for (const badHeader of [
      { cookie: "sb-access-token=forged" },
      { origin: "https://evil.example" },
      { "x-atum-principal": OWNER },
      { "x-atum-controller": "ctrl" },
      { "x-atum-runtime-credential": "cred" },
      { "x-atum-executor": "exec" },
    ]) {
      const res = await handler(hostsReq(badHeader), "hosts");
      expect(res.status).toBe(403);
      assertSecurityHeaders(res);
      expect(await res.json()).toEqual({ error: "capability_off" });
    }

    const wrongGet = await handler(
      new Request("https://api.atum.test/api/matrix/v1/work/mobile-sync/hosts", {
        method: "POST",
        headers: { authorization: "Bearer ios-access-token" },
      }),
      "hosts",
    );
    expect(wrongGet.status).toBe(405);
    expect(wrongGet.headers.get("allow")).toBe("GET");
    assertSecurityHeaders(wrongGet);

    const wrongPost = await handler(
      new Request("https://api.atum.test/api/matrix/v1/work/mobile-sync/assertion", {
        method: "GET",
        headers: { authorization: "Bearer ios-access-token" },
      }),
      "assertion",
    );
    expect(wrongPost.status).toBe(405);
    expect(wrongPost.headers.get("allow")).toBe("POST");
    assertSecurityHeaders(wrongPost);

    const queryHosts = await handler(
      hostsReq({}, "https://api.atum.test/api/matrix/v1/work/mobile-sync/hosts?foo=1"),
      "hosts",
    );
    expect(queryHosts.status).toBe(400);
    assertSecurityHeaders(queryHosts);
    expect(await queryHosts.json()).toEqual({ error: "invalid" });

    const queryMint = await handler(
      assertionReq({ targetDeviceServiceId: MAC_A }, {}, "https://api.atum.test/api/matrix/v1/work/mobile-sync/assertion?x=1"),
      "assertion",
    );
    expect(queryMint.status).toBe(400);
    assertSecurityHeaders(queryMint);
    expect(await queryMint.json()).toEqual({ error: "invalid" });

    const off = buildHarness({ enabled: false });
    const offRes = await off.handler(hostsReq(), "hosts");
    expect(offRes.status).toBe(403);
    assertSecurityHeaders(offRes);
    expect(await offRes.json()).toEqual({ error: "capability_off" });
    expect(off.introspectCalls).toEqual([]);

    for (const auth of [undefined, "Basic abc", "Bearer ", `Bearer ${"a".repeat(16_385)}`]) {
      const headers: Record<string, string> = auth === undefined ? {} : { authorization: auth };
      const res = await handler(
        new Request("https://api.atum.test/api/matrix/v1/work/mobile-sync/hosts", {
          method: "GET",
          headers,
        }),
        "hosts",
      );
      expect(res.status).toBe(401);
      assertSecurityHeaders(res);
      expect(await res.json()).toEqual({ error: "unauthenticated" });
    }

    expect(introspectCalls).toEqual([]);
    expect(rpcCalls).toEqual([]);
  });

  it("validates MAS introspection strictly and admits only ios_domain and ios_combined", async () => {
    const wallNowSec = Math.floor(Date.now() / 1000);
    const badTokens: Array<Record<string, unknown>> = [
      { active: false, token_type: "access_token", client_id: IOS_DOMAIN_CLIENT, sub: SUBJECT, scope: "openid", nbf: wallNowSec - 10, exp: wallNowSec + 60 },
      { active: true, token_type: "refresh_token", client_id: IOS_DOMAIN_CLIENT, sub: SUBJECT, scope: "openid", nbf: wallNowSec - 10, exp: wallNowSec + 60 },
      { active: true, token_type: "access_token", client_id: IOS_DOMAIN_CLIENT, sub: SUBJECT, scope: "openid", nbf: wallNowSec - 10, exp: wallNowSec - 1 },
      { active: true, token_type: "access_token", client_id: IOS_DOMAIN_CLIENT, sub: SUBJECT, scope: "openid", nbf: wallNowSec + 60, exp: wallNowSec + 120 },
      { active: true, token_type: "access_token", client_id: IOS_DOMAIN_CLIENT, sub: SUBJECT, scope: "openid", iss: "https://wrong.test/", nbf: wallNowSec - 10, exp: wallNowSec + 60 },
      { active: true, token_type: "access_token", client_id: IOS_DOMAIN_CLIENT, sub: SUBJECT, scope: "wrong", nbf: wallNowSec - 10, exp: wallNowSec + 60 },
    ];
    for (const introspection of badTokens) {
      const { handler, rpcCalls } = buildHarness({ introspection });
      const res = await handler(hostsReq(), "hosts");
      expect(res.status).toBe(401);
      assertSecurityHeaders(res);
      expect(await res.json()).toEqual({ error: "unauthenticated" });
      expect(rpcCalls).toEqual([]);
    }

    // Desktop, browser, and unknown clients are rejected with 403 capability_off.
    for (const badClient of [MAC_DOMAIN_CLIENT, BROWSER_DOMAIN_CLIENT, "unknown-client"]) {
      const { handler, rpcCalls } = buildHarness({ clientId: badClient });
      const res = await handler(hostsReq(), "hosts");
      expect(res.status).toBe(403);
      assertSecurityHeaders(res);
      expect(await res.json()).toEqual({ error: "capability_off" });
      expect(rpcCalls).toEqual([]);
    }

    // ios_combined succeeds with no x-atum-matrix-authorization or exact matching bearer,
    // and rejects a mismatched x-atum-matrix-authorization with 401.
    const combined = buildHarness({ clientId: IOS_COMBINED_CLIENT });
    const okNoHeader = await combined.handler(hostsReq(), "hosts");
    expect(okNoHeader.status).toBe(200);
    const okSameHeader = await combined.handler(
      hostsReq({ "x-atum-matrix-authorization": "Bearer ios-access-token" }),
      "hosts",
    );
    expect(okSameHeader.status).toBe(200);
    const mismatchHeader = await combined.handler(
      hostsReq({ "x-atum-matrix-authorization": "Bearer different-token" }),
      "hosts",
    );
    expect(mismatchHeader.status).toBe(401);
    expect(await mismatchHeader.json()).toEqual({ error: "unauthenticated" });
  });

  it("enforces internal-vs-public roster audience gating and rate limits with exact bucket keys", async () => {
    // Public / App Review account when targetAudience is internal -> 403 capability_off.
    const publicBlocked = buildHarness({ audience: "public", targetAudience: "internal" });
    const blockedRes = await publicBlocked.handler(hostsReq(), "hosts");
    expect(blockedRes.status).toBe(403);
    assertSecurityHeaders(blockedRes);
    expect(await blockedRes.json()).toEqual({ error: "capability_off" });
    const blockedMint = await publicBlocked.handler(assertionReq(), "assertion");
    expect(blockedMint.status).toBe(403);
    expect(await blockedMint.json()).toEqual({ error: "capability_off" });
    expect(publicBlocked.adminReads).toEqual([]);
    expect(publicBlocked.rpcCalls.map((c) => c.name)).toEqual([
      "work_mobile_sync_hosts_admitted",
      "work_mobile_sync_mint_admitted",
    ]);

    // Public account admitted only when targetAudience is explicitly public.
    const publicAllowed = buildHarness({ audience: "public", targetAudience: "public" });
    expect((await publicAllowed.handler(hostsReq(), "hosts")).status).toBe(200);
    expect(publicAllowed.rpcCalls).toHaveLength(1);

    // Unknown audience or DB error fails closed.
    const unknownAudience = buildHarness({ audience: "unknown" });
    expect((await unknownAudience.handler(hostsReq(), "hosts")).status).toBe(403);
    const policyFailure = buildHarness({ audience: new Error("db_down") });
    const policyFailRes = await policyFailure.handler(hostsReq(), "hosts");
    expect(policyFailRes.status).toBe(503);
    expect(await policyFailRes.json()).toEqual({ error: "unavailable" });

    // Rate limit enforcement and single-RPC limit/window parameters.
    const hostsLimited = buildHarness({ rateLimitResult: [{ allowed: false, retry_after_seconds: 42 }] });
    const hostsLimitedRes = await hostsLimited.handler(hostsReq(), "hosts");
    expect(hostsLimitedRes.status).toBe(429);
    expect(hostsLimitedRes.headers.get("retry-after")).toBe("42");
    assertSecurityHeaders(hostsLimitedRes);
    expect(await hostsLimitedRes.json()).toEqual({ error: "rate_limited" });
    expect(hostsLimited.rpcCalls).toEqual([{
      name: "work_mobile_sync_hosts_admitted",
      args: {
        p_issuer: ISSUER,
        p_subject: SUBJECT,
        p_target_audience: "internal",
        p_limit: 60,
        p_window_seconds: 60,
      },
    }]);

    const mintLimited = buildHarness({ rateLimitResult: [{ allowed: false, retry_after_seconds: 17 }] });
    const mintLimitedRes = await mintLimited.handler(assertionReq(), "assertion");
    expect(mintLimitedRes.status).toBe(429);
    expect(mintLimitedRes.headers.get("retry-after")).toBe("17");
    expect(mintLimited.rpcCalls).toHaveLength(1);
    expect(mintLimited.rpcCalls[0]).toEqual({
      name: "work_mobile_sync_mint_admitted",
      args: expect.objectContaining({
        p_issuer: ISSUER,
        p_subject: SUBJECT,
        p_target_audience: "internal",
        p_limit: 30,
        p_window_seconds: 60,
      }),
    });
    expect(mintLimited.adminReads).toEqual([]);
    // Every worker consults the same bucket, including on retries.
    const mintBurstRes = await mintLimited.handler(assertionReq(), "assertion");
    expect(mintBurstRes.status).toBe(429);
    expect(mintBurstRes.headers.get("retry-after")).toBe("17");
    expect(mintLimited.adminReads).toEqual([]);
    expect(mintLimited.rpcCalls).toHaveLength(2);
    expect((await mintLimited.handler(assertionReq({}), "assertion")).status).toBe(429);
    expect(mintLimited.adminReads).toEqual([]);

    // Malformed rate limit response fails closed 503.
    const badRateLimit = buildHarness({ rateLimitResult: [{ unexpected: true }] });
    const badRateRes = await badRateLimit.handler(hostsReq(), "hosts");
    expect(badRateRes.status).toBe(503);
    expect(await badRateRes.json()).toEqual({ error: "unavailable" });
  });
});

describe("GET /api/matrix/v1/work/mobile-sync/hosts", () => {
  it("rejects chunked GET framing even when Next exposes no body stream", async () => {
    const { handler, rpcCalls } = buildHarness();
    const res = await handler(hostsReq({ "transfer-encoding": "chunked" }), "hosts");
    expect(res.status).toBe(400);
    expect(await res.json()).toEqual({ error: "invalid" });
    expect(rpcCalls[0]?.args.p_read_hosts).toBe(false);
    const limited = buildHarness({ rateLimitResult: [{ allowed: false, retry_after_seconds: 12 }] });
    const denied = await limited.handler(hostsReq({ "transfer-encoding": "chunked" }), "hosts");
    expect(denied.status).toBe(429);
    expect(denied.headers.get("retry-after")).toBe("12");
  });

  it("reports a broken host RPC grant as unavailable on both paths", async () => {
    const { handler } = buildHarness({ hostsSnapshot: matrixRpcError({ code: "42501" }) });
    for (const action of ["hosts", "assertion"] as const) {
      const res = await handler(action === "hosts" ? hostsReq() : assertionReq(), action);
      expect(res.status).toBe(503);
      expect(await res.json()).toEqual({ error: "unavailable" });
    }
  });

  it("projects sorted WorkDesktopPeerEntry rows, masks restricted/expired/mismatched hosts, and computes stable sha256 revision", async () => {
    const others = [
      { companyRestricted: true },
      { host: { ...HOST_AD, expiresAtMs: NOW_MS } },
      { host: { ...HOST_AD, enrollmentEpoch: 6 } },
      { host: null },
      { livenessState: "sleeping" as const, lastSeenAt: null },
    ].map((patch, idx) => ({
      ...ONLINE_ROW,
      ...patch,
      deviceServiceId: `06690000-0000-4000-8000-00000000001${idx}`,
    }));
    const rows = [ONLINE_ROW, ...others];

    const h1 = buildHarness({ hostsSnapshot: { ownerPrincipal: OWNER, hosts: rows } });
    const r1 = await h1.handler(hostsReq(), "hosts");
    expect(r1.status).toBe(200);
    assertSecurityHeaders(r1);
    const b1 = WorkMobileSyncHostsResponseSchema.parse(await r1.json());

    // Reverse input order produces byte-identical sorted output and identical revision.
    const h2 = buildHarness({ hostsSnapshot: { ownerPrincipal: OWNER, hosts: [...rows].reverse() } });
    const r2 = await h2.handler(hostsReq(), "hosts");
    expect(r2.status).toBe(200);
    const b2 = WorkMobileSyncHostsResponseSchema.parse(await r2.json());
    expect(b2).toEqual(b1);

    expect(h1.rpcCalls).toEqual([{
      name: "work_mobile_sync_hosts_admitted",
      args: {
        p_issuer: ISSUER,
        p_subject: SUBJECT,
        p_target_audience: "internal",
        p_limit: 60,
        p_window_seconds: 60,
      },
    }]);
    expect(b1.hosts).toHaveLength(6);
    expect(b1.hosts[0]).toEqual({
      deviceServiceId: MAC_A,
      displayName: "MacBook Pro",
      enrollmentEpoch: 7,
      livenessState: "online",
      lastSeenAt: ONLINE_ROW.lastSeenAt,
      reachable: true,
      endpoint: HOST_AD.endpoint,
      environmentId: HOST_AD.environmentId,
      routeEpoch: HOST_AD.routeEpoch,
      expiresAtMs: HOST_AD.expiresAtMs,
    });
    for (const masked of b1.hosts.slice(1, 5)) {
      expect(masked).toMatchObject({
        reachable: false,
        endpoint: null,
        environmentId: null,
        routeEpoch: null,
        expiresAtMs: null,
      });
      expect(masked).not.toHaveProperty("companyRestricted");
    }
    expect(b1.hosts[5]).toMatchObject({
      reachable: false,
      livenessState: "sleeping",
      lastSeenAt: null,
      endpoint: HOST_AD.endpoint,
      environmentId: HOST_AD.environmentId,
      routeEpoch: HOST_AD.routeEpoch,
      expiresAtMs: HOST_AD.expiresAtMs,
    });
    expect(b1.revision).toBe(createHash("sha256").update(JSON.stringify(b1.hosts)).digest("hex"));

    // Legitimate empty list returns 200 with empty hosts array.
    const empty = buildHarness({ hostsSnapshot: { ownerPrincipal: OWNER, hosts: [] } });
    const emptyRes = await empty.handler(hostsReq(), "hosts");
    expect(emptyRes.status).toBe(200);
    expect(await emptyRes.json()).toEqual({
      revision: createHash("sha256").update("[]").digest("hex"),
      hosts: [],
    });
  });

  it("never collapses errors to empty and rejects non-empty GET body, caller_denied, wrong owner, duplicate IDs, and malformed snapshots", async () => {
    const nonEmptyBody = buildHarness();
    const bodyRes = await nonEmptyBody.handler(
      hostsReq({ "content-length": "2" }),
      "hosts",
    );
    expect(bodyRes.status).toBe(400);
    expect(await bodyRes.json()).toEqual({ error: "invalid" });

    const rpcErr = buildHarness({ hostsSnapshot: new Error("pg_timeout") });
    const rpcErrRes = await rpcErr.handler(hostsReq(), "hosts");
    expect(rpcErrRes.status).toBe(503);
    expect(await rpcErrRes.json()).toEqual({ error: "unavailable" });

    const denied = buildHarness({ hostsSnapshot: { error: "caller_denied" } });
    const deniedRes = await denied.handler(hostsReq(), "hosts");
    expect(deniedRes.status).toBe(403);
    expect(await deniedRes.json()).toEqual({ error: "caller_denied" });

    for (const malformed of [
      null,
      { ownerPrincipal: MAC_B, hosts: [ONLINE_ROW] },
      { ownerPrincipal: OWNER, hosts: [ONLINE_ROW, ONLINE_ROW] },
      { ownerPrincipal: OWNER, hosts: [{ ...ONLINE_ROW, companyRestricted: undefined }] },
      { ownerPrincipal: OWNER, hosts: [{ ...ONLINE_ROW, host: { ...HOST_AD, endpoint: "https://evil.test" } }] },
    ]) {
      const h = buildHarness({ hostsSnapshot: malformed });
      const res = await h.handler(hostsReq(), "hosts");
      expect(res.status).toBe(503);
      expect(await res.json()).toEqual({ error: "unavailable" });
    }
  });
});

describe("POST /api/matrix/v1/work/mobile-sync/assertion", () => {
  it("rechecks host and bearer expiry after the lookup before signing", async () => {
    configureDesktopPeerSigner();
    const clock = vi.spyOn(Date, "now").mockReturnValue(NOW_MS);
    for (const [delay, status, error] of [
      [600_000, 409, "target_unavailable"],
      [3_600_000, 401, "unauthenticated"],
    ] as const) {
      clock.mockReturnValue(NOW_MS);
      const options = {
        nowMs: NOW_MS,
        onHostLookup() {
          options.nowMs += delay;
          clock.mockReturnValue(options.nowMs);
        },
      };
      const { handler } = buildHarness(options);
      const res = await handler(assertionReq(), "assertion");
      expect(res.status).toBe(status);
      expect(await res.json()).toEqual({ error });
    }
  });

  it("validates Content-Type, bounded JSON, and strict targetDeviceServiceId schema", async () => {
    const { handler, rpcCalls } = buildHarness();

    const wrongCt = await handler(
      new Request("https://api.atum.test/api/matrix/v1/work/mobile-sync/assertion", {
        method: "POST",
        headers: { authorization: "Bearer ios-access-token", "content-type": "text/plain" },
        body: JSON.stringify({ targetDeviceServiceId: MAC_A }),
      }),
      "assertion",
    );
    expect(wrongCt.status).toBe(400);
    expect(await wrongCt.json()).toEqual({ error: "invalid" });

    for (const badBody of [
      "",
      "{not-json",
      JSON.stringify({}),
      JSON.stringify({ targetDeviceServiceId: "not-a-uuid" }),
      JSON.stringify({ targetDeviceServiceId: "06690000-0000-4000-8000-00000000000A" }),
      JSON.stringify({ targetDeviceServiceId: MAC_A, extra: 1 }),
      JSON.stringify({ targetDeviceServiceId: MAC_A, pad: "x".repeat(5_000) }),
    ]) {
      const res = await handler(assertionReq(badBody), "assertion");
      expect(res.status, badBody.slice(0, 40)).toBe(400);
      assertSecurityHeaders(res);
      expect(await res.json()).toEqual({ error: "invalid" });
    }

    expect(rpcCalls.length).toBeGreaterThan(0);
    expect(rpcCalls.every(c => c.name === "work_mobile_sync_mint_admitted")).toBe(true);
  });

  it("refuses unknown, company-restricted, offline, sleeping, unavailable, and misbound targets before touching signer", async () => {
    for (const [hostsSnapshot, status, error] of [
      [{ ownerPrincipal: OWNER, hosts: [] }, 404, "target_unknown"],
      [{ ownerPrincipal: OWNER, hosts: [{ ...ONLINE_ROW, deviceServiceId: MAC_B }] }, 503, "unavailable"],
      [{ ownerPrincipal: OWNER, hosts: [ONLINE_ROW, { ...ONLINE_ROW, deviceServiceId: MAC_B }] }, 503, "unavailable"],
      [{ ownerPrincipal: OWNER, hosts: [{ ...ONLINE_ROW, companyRestricted: true, livenessState: "offline" }] }, 403, "company_host_restricted"],
      [{ ownerPrincipal: OWNER, hosts: [{ ...ONLINE_ROW, livenessState: "offline", host: null }] }, 409, "target_offline"],
      [{ ownerPrincipal: OWNER, hosts: [{ ...ONLINE_ROW, livenessState: "sleeping" }] }, 409, "target_offline"],
      [{ ownerPrincipal: OWNER, hosts: [{ ...ONLINE_ROW, host: null }] }, 409, "target_unavailable"],
      [{ ownerPrincipal: OWNER, hosts: [{ ...ONLINE_ROW, host: { ...HOST_AD, expiresAtMs: NOW_MS } }] }, 409, "target_unavailable"],
      [{ ownerPrincipal: OWNER, hosts: [{ ...ONLINE_ROW, host: { ...HOST_AD, enrollmentEpoch: 8 } }] }, 409, "target_unavailable"],
      [{ error: "caller_denied" }, 403, "caller_denied"],
      [new Error("sql_error"), 503, "unavailable"],
    ] as const) {
      const { handler } = buildHarness({ hostsSnapshot });
      const res = await handler(assertionReq(), "assertion");
      expect(res.status).toBe(status);
      assertSecurityHeaders(res);
      expect(await res.json()).toEqual({ error });
    }

    // Missing signer env fails closed with 503 signer_unavailable.
    const { handler } = buildHarness();
    const noSignerRes = await handler(assertionReq(), "assertion");
    expect(noSignerRes.status).toBe(503);
    assertSecurityHeaders(noSignerRes);
    expect(await noSignerRes.json()).toEqual({ error: "signer_unavailable" });
  });

  it("mints a Desktop 0.20.88-compatible Ed25519 JWT verified against signer.jwks and /api/work/desktop-peer/jwks", async () => {
    const { kid } = configureDesktopPeerSigner();
    const signer = workDesktopPeerAssertionSigner(process.env);
    const jwksRes = await getDesktopPeerJwks();
    expect(jwksRes.status).toBe(200);
    const jwks = (await jwksRes.json()) as { keys: CryptoJsonWebKey[] };
    expect(jwks).toEqual(signer.jwks);

    const { handler, rpcCalls } = buildHarness({ clientId: IOS_COMBINED_CLIENT });
    const res1 = await handler(
      assertionReq(
        { targetDeviceServiceId: MAC_A },
        { "content-type": "application/json; charset=utf-8" },
      ),
      "assertion",
    );
    expect(res1.status).toBe(200);
    assertSecurityHeaders(res1);
    expect(rpcCalls).toHaveLength(2);
    expect(rpcCalls[0]).toEqual({
      name: "work_mobile_sync_mint_admitted",
      args: {
        p_issuer: ISSUER,
        p_subject: SUBJECT,
        p_target_audience: "internal",
        p_limit: 30,
        p_window_seconds: 60,
      },
    });
    const recorded = rpcCalls[1]!;
    expect(recorded).toEqual({
      name: "work_mobile_sync_mint",
      args: {
        p_owner: OWNER,
        p_target: MAC_A,
        p_caller: expect.any(String),
        p_assertion_id: expect.any(String),
        p_session: { masUser: SUBJECT, clientId: IOS_COMBINED_CLIENT, sessionIds: [SESSION_A] },
      },
    });

    const wire1 = WorkDesktopPeerAssertionMintResponseSchema.parse(await res1.json());
    expect(wire1).toEqual({
      assertion: expect.any(String),
      expiresAt: NOW_SEC + WORK_DESKTOP_PEER_LIMITS.assertionTtlSeconds,
      endpoint: HOST_AD.endpoint,
      environmentId: ENV_A,
      targetDeviceServiceId: MAC_A,
      targetEnrollmentEpoch: 7,
      targetRouteEpoch: 9,
    });

    const [hB64, pB64, sB64] = wire1.assertion.split(".");
    const header = JSON.parse(Buffer.from(hB64!, "base64url").toString("utf8"));
    const payload = JSON.parse(Buffer.from(pB64!, "base64url").toString("utf8"));

    expect(header).toEqual({
      alg: "EdDSA",
      typ: WORK_DESKTOP_PEER_ASSERTION_TYP,
      kid,
    });

    const claims = WorkDesktopPeerAssertionClaims11Schema.parse(payload);
    expect(claims.iss).toBe("https://api.atumplatform.com");
    expect(claims.sub).toBe(OWNER);
    expect(claims.aud).toBe("atum-work-desktop-peer:" + MAC_A);
    expect(claims.target).toEqual({ id: MAC_A, epoch: 7, route: 9 });
    expect(claims.env).toBe(ENV_A);
    // The signed assertion names exactly the caller and assertion the platform recorded, and says it is a phone.
    expect(claims.caller).toEqual({ id: recorded.args.p_caller, epoch: 0, kind: "mobile" });
    expect(claims.jti).toBe(recorded.args.p_assertion_id);
    expect(claims.caller.id).not.toBe(MAC_A);
    expect(claims.iat).toBe(NOW_SEC);
    expect(claims.exp - claims.iat).toBe(90);

    const pubKey = createPublicKey({ key: jwks.keys[0]!, format: "jwk" });
    expect(
      verify(null, Buffer.from(`${hB64}.${pB64}`, "utf8"), pubKey, Buffer.from(sB64!, "base64url")),
    ).toBe(true);

    // Second mint produces a distinct jti and distinct assertion bytes.
    const res2 = await handler(assertionReq({ targetDeviceServiceId: MAC_A }), "assertion");
    expect(res2.status).toBe(200);
    const wire2 = WorkDesktopPeerAssertionMintResponseSchema.parse(await res2.json());
    expect(wire2.assertion).not.toBe(wire1.assertion);
    const claims2 = WorkDesktopPeerAssertionClaims11Schema.parse(
      JSON.parse(Buffer.from(wire2.assertion.split(".")[1]!, "base64url").toString("utf8")),
    );
    expect(claims2.jti).not.toBe(claims.jti);
  });

  it("binds the exact device session of a combined token, and every session of a legacy domain token", async () => {
    configureDesktopPeerSigner();
    const combinedSessions = [
      masSession(SESSION_A, IOS_COMBINED_CLIENT, COMBINED_SCOPE + "IOSCOMBINED2"),
      masSession(SESSION_B, IOS_COMBINED_CLIENT, COMBINED_SCOPE + "IOSCOMBINED1"),
    ];
    const combined = buildHarness({ clientId: IOS_COMBINED_CLIENT, sessions: combinedSessions });
    expect((await combined.handler(assertionReq(), "assertion")).status).toBe(200);
    expect(combined.rpcCalls.at(-1)!.args.p_session).toMatchObject({ sessionIds: [SESSION_B] });
    const query = new URL(combined.adminReads[0]!, ISSUER).searchParams;
    expect(Object.fromEntries(query)).toEqual({ "filter[user]": SUBJECT, "filter[client]": IOS_COMBINED_CLIENT,
      "filter[status]": "active", "page[first]": "100", count: "false" });

    const legacy = buildHarness({ sessions: [masSession(SESSION_B, IOS_DOMAIN_CLIENT), masSession(SESSION_A, IOS_DOMAIN_CLIENT)] });
    expect((await legacy.handler(assertionReq(), "assertion")).status).toBe(200);
    expect(legacy.rpcCalls.at(-1)!.args.p_session).toMatchObject({ sessionIds: [SESSION_A, SESSION_B] });

    // Listing hosts mints nothing, so it needs no session reference.
    const hosts = buildHarness({ sessions: new Error("mas_down") });
    expect((await hosts.handler(hostsReq(), "hosts")).status).toBe(200);
    expect(hosts.adminReads).toEqual([]);
  });

  it("mints nothing when the phone session is gone or cannot be read completely", async () => {
    configureDesktopPeerSigner();
    for (const [opts, status, error] of [
      [{ sessions: [] }, 401, "unauthenticated"],
      [{ clientId: IOS_COMBINED_CLIENT, sessions: [masSession(SESSION_A, IOS_COMBINED_CLIENT, COMBINED_SCOPE + "ANOTHERPHONE")] }, 401, "unauthenticated"],
      [{ sessions: new Error("mas_down") }, 503, "unavailable"],
      [{ next: "/api/admin/v1/oauth2-sessions?page[after]=x" }, 503, "unavailable"],
      [{ sessions: [masSession(SESSION_A, IOS_COMBINED_CLIENT)] }, 503, "unavailable"],
      [{ sessions: [masSession(SESSION_A, IOS_DOMAIN_CLIENT, "openid", { user_id: SESSION_B })] }, 503, "unavailable"],
      [{ sessions: [masSession(SESSION_A, IOS_DOMAIN_CLIENT, "openid", { finished_at: "2026-12-02T00:00:00Z" })] }, 503, "unavailable"],
    ] as const) {
      const { handler, rpcCalls } = buildHarness(opts as unknown as Parameters<typeof buildHarness>[0]);
      const res = await handler(assertionReq(), "assertion");
      expect(res.status).toBe(status);
      expect(await res.json()).toEqual({ error });
      expect(rpcCalls.map(c => c.name)).toEqual(["work_mobile_sync_mint_admitted"]);
    }
  });
});

describe("the phone session behind a mobile binding", () => {
  const reference = { masUser: SUBJECT, clientId: IOS_DOMAIN_CLIENT, sessionIds: [SESSION_A, SESSION_B] };
  const both = [masSession(SESSION_A, IOS_DOMAIN_CLIENT), masSession(SESSION_B, IOS_DOMAIN_CLIENT)];
  const state = (opts: { sessions?: unknown[]; user?: Record<string, unknown>; audience?: string; session?: unknown } = {}) =>
    mobilePeerSessionState({
      adminRead: async (route) => route.includes("/users/")
        ? { data: { type: "user", id: SUBJECT, attributes: { locked_at: null, deactivated_at: null, ...opts.user } } }
        : { data: opts.sessions ?? both, links: {} },
    }, async () => ({ audience: opts.audience ?? "internal" }), OWNER, opts.session ?? reference);

  beforeEach(() => vi.stubEnv("ATUM_WORK_PHONE_ENABLED", "true"));

  it("stands only while every bound session and the account stay active", async () => {
    expect(await state()).toBe("active");
    expect(await state({ sessions: [both[0]] })).toBe("revoked");
    expect(await state({ sessions: [] })).toBe("revoked");
    expect(await state({ user: { locked_at: "2026-12-21T00:00:00Z" } })).toBe("revoked");
    expect(await state({ user: { deactivated_at: "2026-12-21T00:00:00Z" } })).toBe("revoked");
  });

  it("follows the phone switch and audience, and throws rather than guess", async () => {
    expect(await state({ audience: "public" })).toBe("capability_off");
    vi.stubEnv("ATUM_WORK_PHONE_ENABLED", "false");
    expect(await state()).toBe("capability_off");
    vi.stubEnv("ATUM_WORK_PHONE_ENABLED", "true");
    await expect(state({ session: { ...reference, sessionIds: [] } })).rejects.toThrow();
    await expect(state({ user: { locked_at: undefined } })).rejects.toThrow();
    await expect(mobilePeerSessionState({}, async () => ({ audience: "internal" }), OWNER, reference)).rejects.toThrow();
  });
});
