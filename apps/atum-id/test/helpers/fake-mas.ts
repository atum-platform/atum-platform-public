import { createServer as createHttpsServer, type ServerOptions } from "node:https";
import { createServer, type IncomingMessage, type Server, type ServerResponse } from "node:http";
import type { AddressInfo } from "node:net";
import {
  computeOidcLeftHalfHash,
  constantTimeEqualUtf8,
  generateEs256KeyPair,
  randomBase64Url,
  sha256Base64Url,
  signJwtEs256,
  signJwtUnsigned,
  type Es256KeyPair,
  type JwtHeader,
  type JwtPayload,
} from "./crypto.ts";

export interface FakeMasClientConfig {
  clientId: string;
  clientSecret: string;
  redirectUris: string[];
}

export interface FakeMasCanaryClaims {
  email?: string;
  email_verified?: boolean;
  preferred_username?: string;
  phone_number?: string;
  name?: string;
  picture?: string;
  [key: string]: unknown;
}

export interface FakeMasFaultConfig {
  /** Override id_token iss claim (N-U1) */
  wrongIssuer?: string;
  /** Override id_token aud claim (N-U1) */
  wrongAudience?: string | string[];
  /** Sign id_token with an unlisted/unknown ES256 key (N-U2 / N-K2) */
  wrongSigningKey?: boolean;
  /** Sign id_token with alg=none (N-K2) */
  unsignedIdToken?: boolean;
  /** Inject attacker-controlled header fields (jku, jwk, x5u, kid) into id_token */
  idTokenHeaderTamper?: Partial<JwtHeader>;
  /** Override id_token nonce claim (N-U2) */
  badNonce?: string;
  /** Shift id_token exp backwards (e.g. -600 = expired 10 minutes ago) (N-U2) */
  expiredIdTokenSeconds?: number;
  /** Shift id_token iat forwards beyond skew (e.g. +900 = 15 minutes in future) (N-U2) */
  futureIatSeconds?: number;
  /** Override state returned on /authorize callback redirect (N-U3) */
  overrideCallbackState?: string;
  /** Replay the first previously observed state on subsequent /authorize callbacks (N-U3) */
  replayPreviousState?: boolean;
  /** Override or inject iss query param on /authorize callback redirect (N-U5 mix-up) */
  overrideCallbackIss?: string;
  /** Omit iss query param even when advertised */
  omitCallbackIss?: boolean;
  /** Accept or simulate plain PKCE downgrade at /authorize + /oauth2/token (N-U4) */
  allowPlainPkceDowngrade?: boolean;
  /** Inject an unexpected refresh_token in /oauth2/token response (N-U6) */
  injectRefreshToken?: string | boolean;
  /** Fail /oauth2/revoke with configured status or connection drop (N-U6) */
  failRevocation?: {
    status: number;
    body?: string;
    dropConnection?: boolean;
  };
  /** When prompt=login is requested, return the SAME sub instead of switching (Master Plan §2.2.5) */
  switchAccountReturnsSameSub?: boolean;
  /** Specific sub to return when prompt=login is requested */
  switchAccountSub?: string;
  /** Inject canary PII claims into id_token & /userinfo to verify G4/A3 zero leakage */
  canaryClaims?: FakeMasCanaryClaims;
  /** Return an OAuth error on /authorize redirect instead of a code */
  forceAuthorizeError?: {
    error: string;
    errorDescription?: string;
  };
  /** Override discovery authorization_response_iss_parameter_supported */
  advertiseIssResponseParam?: boolean;
}

export interface RecordedAuthorizeCall {
  timestampMs: number;
  rawUrl: string;
  clientId: string | null;
  redirectUri: string | null;
  responseType: string | null;
  scope: string | null;
  state: string | null;
  nonce: string | null;
  codeChallenge: string | null;
  codeChallengeMethod: string | null;
  prompt: string | null;
  issuedSub: string | null;
  issuedCode: string | null;
}

export interface RecordedTokenCall {
  timestampMs: number;
  authHeaderPresent: boolean;
  authScheme: string | null;
  grantType: string | null;
  code: string | null;
  redirectUri: string | null;
  codeVerifierPresent: boolean;
  status: number;
  issuedAccessToken: string | null;
  issuedRefreshToken: string | null;
}

export interface RecordedRevokeCall {
  timestampMs: number;
  authHeaderPresent: boolean;
  token: string | null;
  tokenTypeHint: string | null;
  status: number;
}

export interface RecordedForbiddenCall {
  timestampMs: number;
  method: string;
  path: string;
  authHeaderPresent: boolean;
  body: string;
}

export interface FakeMasMetrics {
  discoveryCalls: number;
  jwksCalls: number;
  authorizeCalls: RecordedAuthorizeCall[];
  tokenCalls: RecordedTokenCall[];
  revokeCalls: RecordedRevokeCall[];
  forbiddenCalls: RecordedForbiddenCall[];
  pkceMethodsSeen: string[];
  scopesSeen: string[];
  revokedTokens: string[];
  issuedAccessTokens: string[];
  issuedRefreshTokens: string[];
  activeBrowserSessions: number;
}

export interface FakeMasOptions {
  /** Override issuer string (defaults to http://127.0.0.1:<port>/ with trailing slash) */
  issuerOverride?: string;
  /** Default registered confidential client (Atum ID upstream client) */
  client?: FakeMasClientConfig;
  /** Default upstream human sub returned on /authorize */
  defaultSub?: string;
  /** Alternate sub returned on prompt=login switch-account */
  alternateSub?: string;
  /** Controlled clock callback returning epoch milliseconds */
  nowMs?: () => number;
  /** Initial faults */
  faults?: FakeMasFaultConfig;
}

interface IssuedAuthCode {
  code: string;
  clientId: string;
  redirectUri: string;
  nonce: string | null;
  codeChallenge: string | null;
  codeChallengeMethod: string | null;
  sub: string;
  authTimeSec: number;
  expiresAtMs: number;
  consumed: boolean;
  canaryClaims?: FakeMasCanaryClaims;
}

interface MasBrowserSession {
  sessionId: string;
  sub: string;
  createdAtMs: number;
  revoked: boolean;
}

async function readBody(req: IncomingMessage): Promise<string> {
  const chunks: Buffer[] = [];
  for await (const chunk of req) {
    chunks.push(typeof chunk === "string" ? Buffer.from(chunk) : chunk);
  }
  return Buffer.concat(chunks).toString("utf8");
}

function sendJson(
  res: ServerResponse,
  status: number,
  body: unknown,
  extraHeaders: Record<string, string | string[]> = {},
): void {
  const payload = JSON.stringify(body);
  res.writeHead(status, {
    "content-type": "application/json; charset=utf-8",
    "cache-control": "no-store",
    pragma: "no-cache",
    ...extraHeaders,
  });
  res.end(payload);
}

function parseBasicAuth(
  header: string | undefined,
): { scheme: string; clientId: string; clientSecret: string } | null {
  if (!header) return null;
  const spaceIdx = header.indexOf(" ");
  if (spaceIdx <= 0) return null;
  const scheme = header.slice(0, spaceIdx);
  if (scheme.toLowerCase() !== "basic") {
    return { scheme, clientId: "", clientSecret: "" };
  }
  const decoded = Buffer.from(header.slice(spaceIdx + 1).trim(), "base64").toString("utf8");
  const colonIdx = decoded.indexOf(":");
  if (colonIdx < 0) return null;
  return {
    scheme,
    clientId: decodeURIComponent(decoded.slice(0, colonIdx)),
    clientSecret: decodeURIComponent(decoded.slice(colonIdx + 1)),
  };
}

function parseCookies(cookieHeader: string | undefined): Map<string, string> {
  const map = new Map<string, string>();
  if (!cookieHeader) return map;
  for (const part of cookieHeader.split(";")) {
    const idx = part.indexOf("=");
    if (idx <= 0) continue;
    const key = part.slice(0, idx).trim();
    const value = part.slice(idx + 1).trim();
    if (!map.has(key)) map.set(key, value);
  }
  return map;
}

/**
 * Self-contained recording HTTP mock of MAS (https://auth.atumplatform.com/)
 * built exclusively on Node built-in modules for WS-P5 protocol & security conformance.
 */
export class FakeMasServer {
  private server: Server | null = null;
  private origin = "";
  private issuerOverride: string | undefined;
  private client: FakeMasClientConfig;
  private defaultSub: string;
  private alternateSub: string;
  private nowMsFn: () => number;
  private faults: FakeMasFaultConfig;

  private activeKey: Es256KeyPair;
  private jwksKeys: Es256KeyPair[];
  private unlistedKey: Es256KeyPair;

  private authCodes = new Map<string, IssuedAuthCode>();
  private accessTokens = new Map<string, { sub: string; clientId: string; revoked: boolean }>();
  private refreshTokens = new Map<string, { sub: string; clientId: string; revoked: boolean }>();
  private browserSessions = new Map<string, MasBrowserSession>();
  private firstSeenState: string | null = null;

  private discoveryCalls = 0;
  private jwksCalls = 0;
  private authorizeCalls: RecordedAuthorizeCall[] = [];
  private tokenCalls: RecordedTokenCall[] = [];
  private revokeCalls: RecordedRevokeCall[] = [];
  private forbiddenCalls: RecordedForbiddenCall[] = [];
  private pkceMethodsSeen = new Set<string>();
  private scopesSeen: string[] = [];
  private revokedTokens: string[] = [];
  private issuedAccessTokens: string[] = [];
  private issuedRefreshTokens: string[] = [];

  constructor(options: FakeMasOptions = {}) {
    this.issuerOverride = options.issuerOverride;
    this.client = options.client ?? {
      clientId: "atum_id_upstream_test_client",
      clientSecret: "atum_id_upstream_test_secret_0123456789abcdef",
      redirectUris: ["https://id.atumplatform.com/upstream/callback"],
    };
    this.defaultSub = options.defaultSub ?? "01JMASUSER0000000000000001";
    this.alternateSub = options.alternateSub ?? "01JMASUSER0000000000000002";
    this.nowMsFn = options.nowMs ?? (() => Date.now());
    this.faults = { ...(options.faults ?? {}) };

    this.activeKey = generateEs256KeyPair("mas-es256-k1");
    this.jwksKeys = [this.activeKey];
    this.unlistedKey = generateEs256KeyPair("mas-unlisted-rogue-k0");
  }

  async start(host = "127.0.0.1", port = 0, tls?: ServerOptions): Promise<string> {
    if (this.server) return this.origin;
    const handler = (req: IncomingMessage, res: ServerResponse) => void this.handleRequest(req, res);
    const server = tls ? createHttpsServer(tls, handler) : createServer(handler);
    await new Promise<void>((resolve, reject) => {
      server.once("error", reject);
      server.listen(port, host, () => {
        server.off("error", reject);
        resolve();
      });
    });
    this.server = server;
    const addr = server.address() as AddressInfo;
    this.origin = `${tls ? "https" : "http"}://${host}:${addr.port}`;
    return this.origin;
  }

  async close(): Promise<void> {
    if (!this.server) return;
    const srv = this.server;
    this.server = null;
    await new Promise<void>((resolve, reject) => {
      srv.close((err) => (err ? reject(err) : resolve()));
    });
  }

  getOrigin(): string {
    if (!this.origin) throw new Error("FakeMasServer is not started");
    return this.origin;
  }

  /** Exact MAS issuer with trailing slash per Master Plan §1.1 */
  getIssuer(): string {
    if (this.issuerOverride) return this.issuerOverride;
    return `${this.getOrigin()}/`;
  }

  getClient(): FakeMasClientConfig {
    return {
      ...this.client,
      redirectUris: [...this.client.redirectUris],
    };
  }

  setClient(client: FakeMasClientConfig): void {
    this.client = {
      ...client,
      redirectUris: [...client.redirectUris],
    };
  }

  addRedirectUri(uri: string): void {
    if (!this.client.redirectUris.includes(uri)) {
      this.client.redirectUris.push(uri);
    }
  }

  setDefaultSub(sub: string): void {
    this.defaultSub = sub;
  }

  setAlternateSub(sub: string): void {
    this.alternateSub = sub;
  }

  setFaults(faults: FakeMasFaultConfig): void {
    this.faults = { ...faults };
  }

  clearFaults(): void {
    this.faults = {};
  }

  setClock(nowMs: () => number): void {
    this.nowMsFn = nowMs;
  }

  /** Rotate MAS ES256 signing key while keeping previous keys published during overlap window */
  rotateSigningKey(newKid = `mas-es256-k${this.jwksKeys.length + 1}`): Es256KeyPair {
    const next = generateEs256KeyPair(newKid);
    this.activeKey = next;
    this.jwksKeys.unshift(next);
    return next;
  }

  /** Remove all non-active keys (post-overlap expiry) */
  retireOldKeys(): void {
    this.jwksKeys = [this.activeKey];
  }

  /** Emergency compromise removal of a specific kid (rotates if active key is removed) */
  removeKeyByKid(kid: string): void {
    this.jwksKeys = this.jwksKeys.filter((k) => k.kid !== kid);
    if (this.activeKey.kid === kid) {
      if (this.jwksKeys.length > 0) {
        this.activeKey = this.jwksKeys[0];
      } else {
        const replacement = generateEs256KeyPair(`mas-es256-recovery-${randomBase64Url(4)}`);
        this.activeKey = replacement;
        this.jwksKeys = [replacement];
      }
    }
  }

  getActiveKid(): string {
    return this.activeKey.kid;
  }

  getBrowserSession(sessionId: string): MasBrowserSession | undefined {
    return this.browserSessions.get(sessionId);
  }

  isBrowserSessionActive(sessionId: string): boolean {
    const s = this.browserSessions.get(sessionId);
    return Boolean(s && !s.revoked);
  }

  getMetrics(): FakeMasMetrics {
    return {
      discoveryCalls: this.discoveryCalls,
      jwksCalls: this.jwksCalls,
      authorizeCalls: [...this.authorizeCalls],
      tokenCalls: [...this.tokenCalls],
      revokeCalls: [...this.revokeCalls],
      forbiddenCalls: [...this.forbiddenCalls],
      pkceMethodsSeen: [...this.pkceMethodsSeen],
      scopesSeen: [...this.scopesSeen],
      revokedTokens: [...this.revokedTokens],
      issuedAccessTokens: [...this.issuedAccessTokens],
      issuedRefreshTokens: [...this.issuedRefreshTokens],
      activeBrowserSessions: [...this.browserSessions.values()].filter((s) => !s.revoked).length,
    };
  }

  resetMetrics(): void {
    this.discoveryCalls = 0;
    this.jwksCalls = 0;
    this.authorizeCalls = [];
    this.tokenCalls = [];
    this.revokeCalls = [];
    this.forbiddenCalls = [];
    this.pkceMethodsSeen.clear();
    this.scopesSeen = [];
    this.revokedTokens = [];
    this.issuedAccessTokens = [];
    this.issuedRefreshTokens = [];
    this.firstSeenState = null;
  }

  /**
   * Asserts the strict Master Plan §3.3 N-U1..U6 positive-flow MAS invariants:
   * - Only authorization_code exchanges occurred
   * - Only S256 PKCE was used (never plain, never omitted)
   * - Only scope=openid was requested
   * - Zero forbidden endpoints (/oauth2/registration, /oauth2/device, /userinfo, /oauth2/introspect) were called
   * - Every issued upstream access token (and any unexpected refresh token) was revoked via /oauth2/revoke
   */
  assertStrictMasCompliance(options: { minExchanges?: number } = {}): void {
    const minExchanges = options.minExchanges ?? 1;
    if (this.forbiddenCalls.length > 0) {
      throw new Error(
        `Forbidden MAS endpoints were called: ${this.forbiddenCalls.map((c) => `${c.method} ${c.path}`).join(", ")}`,
      );
    }
    const methods = [...this.pkceMethodsSeen];
    if (methods.length === 0 || methods.some((m) => m !== "S256")) {
      throw new Error(`Expected only S256 PKCE at MAS, saw: ${JSON.stringify(methods)}`);
    }
    if (this.scopesSeen.some((s) => s.trim() !== "openid")) {
      throw new Error(`Expected only scope=openid at MAS, saw: ${JSON.stringify(this.scopesSeen)}`);
    }
    const okTokenCalls = this.tokenCalls.filter((c) => c.status === 200);
    if (okTokenCalls.length < minExchanges) {
      throw new Error(
        `Expected at least ${minExchanges} successful MAS token exchange(s), saw ${okTokenCalls.length}`,
      );
    }
    for (const call of this.tokenCalls) {
      if (call.grantType !== "authorization_code") {
        throw new Error(`Disallowed MAS grant_type observed: ${String(call.grantType)}`);
      }
      if (call.authScheme?.toLowerCase() !== "basic") {
        throw new Error(`Expected client_secret_basic at MAS, saw scheme=${String(call.authScheme)}`);
      }
    }
    const revokedSet = new Set(this.revokedTokens);
    for (const accessToken of this.issuedAccessTokens) {
      if (!revokedSet.has(accessToken)) {
        throw new Error("An issued upstream MAS access_token was NOT revoked via /oauth2/revoke");
      }
    }
    for (const refreshToken of this.issuedRefreshTokens) {
      if (!revokedSet.has(refreshToken)) {
        throw new Error("An unexpected upstream MAS refresh_token was NOT revoked via /oauth2/revoke");
      }
    }
  }

  private async handleRequest(req: IncomingMessage, res: ServerResponse): Promise<void> {
    const method = (req.method ?? "GET").toUpperCase();
    const parsedUrl = new URL(req.url ?? "/", this.origin || "http://127.0.0.1");
    const pathname = parsedUrl.pathname;

    if (method === "GET" && pathname === "/.well-known/openid-configuration") {
      this.handleDiscovery(res);
      return;
    }
    if (method === "GET" && pathname === "/oauth2/keys.json") {
      this.handleJwks(res);
      return;
    }
    if (method === "GET" && pathname === "/authorize") {
      this.handleAuthorize(req, res, parsedUrl);
      return;
    }
    if (method === "POST" && pathname === "/oauth2/token") {
      await this.handleToken(req, res);
      return;
    }
    if (method === "POST" && pathname === "/oauth2/revoke") {
      await this.handleRevoke(req, res);
      return;
    }
    if (
      pathname === "/oauth2/registration" ||
      pathname === "/oauth2/device" ||
      pathname === "/userinfo" ||
      pathname === "/oauth2/introspect"
    ) {
      await this.handleForbiddenEndpoint(req, res, method, pathname);
      return;
    }

    sendJson(res, 404, { error: "not_found", path: pathname });
  }

  private handleDiscovery(res: ServerResponse): void {
    this.discoveryCalls += 1;
    const base = this.getOrigin();
    const issuer = this.getIssuer();
    const doc: Record<string, unknown> = {
      issuer,
      authorization_endpoint: `${base}/authorize`,
      token_endpoint: `${base}/oauth2/token`,
      jwks_uri: `${base}/oauth2/keys.json`,
      revocation_endpoint: `${base}/oauth2/revoke`,
      registration_endpoint: `${base}/oauth2/registration`,
      device_authorization_endpoint: `${base}/oauth2/device`,
      userinfo_endpoint: `${base}/userinfo`,
      introspection_endpoint: `${base}/oauth2/introspect`,
      response_types_supported: ["code"],
      grant_types_supported: [
        "authorization_code",
        "refresh_token",
        "client_credentials",
        "urn:ietf:params:oauth:grant-type:device_code",
      ],
      subject_types_supported: ["public"],
      id_token_signing_alg_values_supported: ["ES256"],
      scopes_supported: ["openid", "email"],
      token_endpoint_auth_methods_supported: ["client_secret_basic", "client_secret_post"],
      code_challenge_methods_supported: ["plain", "S256"],
      prompt_values_supported: ["login", "create"],
    };
    if (this.faults.advertiseIssResponseParam) {
      doc.authorization_response_iss_parameter_supported = true;
    }
    sendJson(res, 200, doc);
  }

  private handleJwks(res: ServerResponse): void {
    this.jwksCalls += 1;
    sendJson(
      res,
      200,
      {
        keys: this.jwksKeys.map((k) => k.publicJwk),
      },
      {
        "cache-control": "public, max-age=60",
      },
    );
  }

  private handleAuthorize(req: IncomingMessage, res: ServerResponse, parsedUrl: URL): void {
    const sp = parsedUrl.searchParams;
    const clientId = sp.get("client_id");
    const redirectUri = sp.get("redirect_uri");
    const responseType = sp.get("response_type");
    const scope = sp.get("scope");
    const state = sp.get("state");
    const nonce = sp.get("nonce");
    const codeChallenge = sp.get("code_challenge");
    const codeChallengeMethod = sp.get("code_challenge_method");
    const prompt = sp.get("prompt");

    if (codeChallengeMethod) {
      this.pkceMethodsSeen.add(codeChallengeMethod);
    } else {
      this.pkceMethodsSeen.add("NONE");
    }
    if (scope !== null) {
      this.scopesSeen.push(scope);
    }

    const record: RecordedAuthorizeCall = {
      timestampMs: this.nowMsFn(),
      rawUrl: req.url ?? "",
      clientId,
      redirectUri,
      responseType,
      scope,
      state,
      nonce,
      codeChallenge,
      codeChallengeMethod,
      prompt,
      issuedSub: null,
      issuedCode: null,
    };

    if (!clientId || clientId !== this.client.clientId) {
      this.authorizeCalls.push(record);
      sendJson(res, 400, { error: "invalid_client", error_description: "Unknown MAS client_id" });
      return;
    }
    if (!redirectUri || !this.client.redirectUris.includes(redirectUri)) {
      this.authorizeCalls.push(record);
      sendJson(res, 400, {
        error: "invalid_request",
        error_description: "Unregistered redirect_uri",
      });
      return;
    }

    if (state && !this.firstSeenState) {
      this.firstSeenState = state;
    }

    const effectiveState =
      this.faults.overrideCallbackState !== undefined
        ? this.faults.overrideCallbackState
        : this.faults.replayPreviousState && this.firstSeenState
          ? this.firstSeenState
          : state;

    const target = new URL(redirectUri);

    if (this.faults.forceAuthorizeError) {
      target.searchParams.set("error", this.faults.forceAuthorizeError.error);
      if (this.faults.forceAuthorizeError.errorDescription) {
        target.searchParams.set(
          "error_description",
          this.faults.forceAuthorizeError.errorDescription,
        );
      }
      if (effectiveState !== null) target.searchParams.set("state", effectiveState);
      if (this.faults.overrideCallbackIss !== undefined) {
        target.searchParams.set("iss", this.faults.overrideCallbackIss);
      } else if (this.faults.advertiseIssResponseParam && !this.faults.omitCallbackIss) {
        target.searchParams.set("iss", this.getIssuer());
      }
      this.authorizeCalls.push(record);
      res.writeHead(302, {
        location: target.toString(),
        "cache-control": "no-store",
      });
      res.end();
      return;
    }

    if (responseType !== "code") {
      target.searchParams.set("error", "unsupported_response_type");
      if (effectiveState !== null) target.searchParams.set("state", effectiveState);
      this.authorizeCalls.push(record);
      res.writeHead(302, { location: target.toString(), "cache-control": "no-store" });
      res.end();
      return;
    }

    if (
      !this.faults.allowPlainPkceDowngrade &&
      (!codeChallenge || codeChallengeMethod !== "S256")
    ) {
      target.searchParams.set("error", "invalid_request");
      target.searchParams.set("error_description", "PKCE S256 required");
      if (effectiveState !== null) target.searchParams.set("state", effectiveState);
      this.authorizeCalls.push(record);
      res.writeHead(302, { location: target.toString(), "cache-control": "no-store" });
      res.end();
      return;
    }

    // Resolve or establish MAS browser session
    const cookies = parseCookies(req.headers.cookie);
    const existingSessionId = cookies.get("session");
    const existingSession = existingSessionId
      ? this.browserSessions.get(existingSessionId)
      : undefined;

    let sub = existingSession && !existingSession.revoked ? existingSession.sub : this.defaultSub;
    if (prompt === "login") {
      if (this.faults.switchAccountReturnsSameSub) {
        sub = existingSession?.sub ?? this.defaultSub;
      } else {
        sub = this.faults.switchAccountSub ?? this.alternateSub;
      }
    }

    const sessionId =
      existingSession && !existingSession.revoked && prompt !== "login"
        ? existingSession.sessionId
        : `mas_sess_${randomBase64Url(16)}`;
    this.browserSessions.set(sessionId, {
      sessionId,
      sub,
      createdAtMs: this.nowMsFn(),
      revoked: false,
    });

    const code = `mas_code_${randomBase64Url(24)}`;
    const nowMs = this.nowMsFn();
    this.authCodes.set(code, {
      code,
      clientId,
      redirectUri,
      nonce,
      codeChallenge,
      codeChallengeMethod,
      sub,
      authTimeSec: Math.floor(nowMs / 1000),
      expiresAtMs: nowMs + 60_000,
      consumed: false,
      canaryClaims: this.faults.canaryClaims ? { ...this.faults.canaryClaims } : undefined,
    });

    record.issuedSub = sub;
    record.issuedCode = code;
    this.authorizeCalls.push(record);

    target.searchParams.set("code", code);
    if (effectiveState !== null) {
      target.searchParams.set("state", effectiveState);
    }
    if (this.faults.overrideCallbackIss !== undefined) {
      target.searchParams.set("iss", this.faults.overrideCallbackIss);
    } else if (this.faults.advertiseIssResponseParam && !this.faults.omitCallbackIss) {
      target.searchParams.set("iss", this.getIssuer());
    }

    const csrfToken = randomBase64Url(16);
    res.writeHead(302, {
      location: target.toString(),
      "cache-control": "no-store",
      "set-cookie": [
        `session=${sessionId}; Path=/; HttpOnly; SameSite=Lax`,
        `csrf=${csrfToken}; Path=/; HttpOnly; SameSite=Lax`,
      ],
    });
    res.end();
  }

  private async handleToken(req: IncomingMessage, res: ServerResponse): Promise<void> {
    const rawBody = await readBody(req);
    const form = new URLSearchParams(rawBody);
    const basic = parseBasicAuth(req.headers.authorization);
    const grantType = form.get("grant_type");
    const code = form.get("code");
    const redirectUri = form.get("redirect_uri");
    const codeVerifier = form.get("code_verifier");

    const record: RecordedTokenCall = {
      timestampMs: this.nowMsFn(),
      authHeaderPresent: Boolean(req.headers.authorization),
      authScheme: basic?.scheme ?? null,
      grantType,
      code,
      redirectUri,
      codeVerifierPresent: Boolean(codeVerifier),
      status: 400,
      issuedAccessToken: null,
      issuedRefreshToken: null,
    };

    if (
      !basic ||
      basic.scheme.toLowerCase() !== "basic" ||
      basic.clientId !== this.client.clientId ||
      !constantTimeEqualUtf8(basic.clientSecret, this.client.clientSecret)
    ) {
      record.status = 401;
      this.tokenCalls.push(record);
      sendJson(
        res,
        401,
        { error: "invalid_client", error_description: "client_secret_basic authentication failed" },
        { "www-authenticate": 'Basic realm="mas"' },
      );
      return;
    }

    if (grantType !== "authorization_code") {
      record.status = 400;
      this.tokenCalls.push(record);
      sendJson(res, 400, { error: "unsupported_grant_type" });
      return;
    }

    const entry = code ? this.authCodes.get(code) : undefined;
    if (!entry || entry.consumed || entry.expiresAtMs < this.nowMsFn()) {
      record.status = 400;
      this.tokenCalls.push(record);
      sendJson(res, 400, { error: "invalid_grant", error_description: "Invalid or expired code" });
      return;
    }

    entry.consumed = true;

    if (entry.clientId !== basic.clientId || entry.redirectUri !== redirectUri) {
      record.status = 400;
      this.tokenCalls.push(record);
      sendJson(res, 400, { error: "invalid_grant", error_description: "redirect_uri mismatch" });
      return;
    }

    // PKCE validation
    if (entry.codeChallenge) {
      if (!codeVerifier) {
        record.status = 400;
        this.tokenCalls.push(record);
        sendJson(res, 400, { error: "invalid_grant", error_description: "Missing code_verifier" });
        return;
      }
      if (entry.codeChallengeMethod === "S256") {
        const computed = sha256Base64Url(codeVerifier);
        if (!constantTimeEqualUtf8(computed, entry.codeChallenge)) {
          record.status = 400;
          this.tokenCalls.push(record);
          sendJson(res, 400, { error: "invalid_grant", error_description: "PKCE S256 mismatch" });
          return;
        }
      } else if (this.faults.allowPlainPkceDowngrade && entry.codeChallengeMethod === "plain") {
        if (!constantTimeEqualUtf8(codeVerifier, entry.codeChallenge)) {
          record.status = 400;
          this.tokenCalls.push(record);
          sendJson(res, 400, { error: "invalid_grant", error_description: "PKCE plain mismatch" });
          return;
        }
      } else {
        record.status = 400;
        this.tokenCalls.push(record);
        sendJson(res, 400, { error: "invalid_grant", error_description: "Unsupported PKCE method" });
        return;
      }
    }

    const nowSec = Math.floor(this.nowMsFn() / 1000);
    const iat = nowSec + (this.faults.futureIatSeconds ?? 0);
    const exp =
      this.faults.expiredIdTokenSeconds !== undefined
        ? nowSec + this.faults.expiredIdTokenSeconds
        : nowSec + 300;

    const accessToken = `mas_at_${randomBase64Url(24)}`;
    this.accessTokens.set(accessToken, {
      sub: entry.sub,
      clientId: entry.clientId,
      revoked: false,
    });
    this.issuedAccessTokens.push(accessToken);

    const payload: JwtPayload = {
      iss: this.faults.wrongIssuer ?? this.getIssuer(),
      sub: entry.sub,
      aud: this.faults.wrongAudience ?? entry.clientId,
      iat,
      exp,
      auth_time: entry.authTimeSec,
      at_hash: computeOidcLeftHalfHash(accessToken),
    };
    if (this.faults.badNonce !== undefined) {
      payload.nonce = this.faults.badNonce;
    } else if (entry.nonce) {
      payload.nonce = entry.nonce;
    }

    if (entry.canaryClaims) {
      for (const [k, v] of Object.entries(entry.canaryClaims)) {
        payload[k] = v;
      }
    }

    let idToken: string;
    if (this.faults.unsignedIdToken) {
      idToken = signJwtUnsigned(payload, this.faults.idTokenHeaderTamper);
    } else {
      const signingKey = this.faults.wrongSigningKey ? this.unlistedKey : this.activeKey;
      idToken = signJwtEs256(payload, signingKey, this.faults.idTokenHeaderTamper);
    }

    const responseBody: Record<string, unknown> = {
      access_token: accessToken,
      token_type: "Bearer",
      expires_in: 300,
      scope: "openid",
      id_token: idToken,
    };

    if (this.faults.injectRefreshToken) {
      const refreshToken =
        typeof this.faults.injectRefreshToken === "string"
          ? this.faults.injectRefreshToken
          : `mas_rt_${randomBase64Url(24)}`;
      this.refreshTokens.set(refreshToken, {
        sub: entry.sub,
        clientId: entry.clientId,
        revoked: false,
      });
      this.issuedRefreshTokens.push(refreshToken);
      responseBody.refresh_token = refreshToken;
      record.issuedRefreshToken = refreshToken;
    }

    record.status = 200;
    record.issuedAccessToken = accessToken;
    this.tokenCalls.push(record);
    sendJson(res, 200, responseBody);
  }

  private async handleRevoke(req: IncomingMessage, res: ServerResponse): Promise<void> {
    const rawBody = await readBody(req);
    const form = new URLSearchParams(rawBody);
    const basic = parseBasicAuth(req.headers.authorization);
    const token = form.get("token");
    const tokenTypeHint = form.get("token_type_hint");

    const record: RecordedRevokeCall = {
      timestampMs: this.nowMsFn(),
      authHeaderPresent: Boolean(req.headers.authorization),
      token,
      tokenTypeHint,
      status: 200,
    };

    if (this.faults.failRevocation) {
      if (this.faults.failRevocation.dropConnection) {
        record.status = 0;
        this.revokeCalls.push(record);
        req.socket.destroy();
        return;
      }
      record.status = this.faults.failRevocation.status;
      this.revokeCalls.push(record);
      res.writeHead(this.faults.failRevocation.status, {
        "content-type": "application/json; charset=utf-8",
        "cache-control": "no-store",
      });
      res.end(this.faults.failRevocation.body ?? JSON.stringify({ error: "server_error" }));
      return;
    }

    if (
      !basic ||
      basic.scheme.toLowerCase() !== "basic" ||
      basic.clientId !== this.client.clientId ||
      !constantTimeEqualUtf8(basic.clientSecret, this.client.clientSecret)
    ) {
      record.status = 401;
      this.revokeCalls.push(record);
      sendJson(
        res,
        401,
        { error: "invalid_client" },
        { "www-authenticate": 'Basic realm="mas"' },
      );
      return;
    }

    if (token) {
      this.revokedTokens.push(token);
      const at = this.accessTokens.get(token);
      if (at) at.revoked = true;
      const rt = this.refreshTokens.get(token);
      if (rt) rt.revoked = true;
      // Crucially, browser MAS sessions MUST survive token revocation (Master Plan §2.2.4)
    }

    record.status = 200;
    this.revokeCalls.push(record);
    res.writeHead(200, { "cache-control": "no-store" });
    res.end();
  }

  private async handleForbiddenEndpoint(
    req: IncomingMessage,
    res: ServerResponse,
    method: string,
    pathname: string,
  ): Promise<void> {
    const body = await readBody(req);
    this.forbiddenCalls.push({
      timestampMs: this.nowMsFn(),
      method,
      path: pathname,
      authHeaderPresent: Boolean(req.headers.authorization),
      body,
    });

    if (pathname === "/userinfo") {
      // Return canary PII if someone illegally queries /userinfo so leakage tests catch it too
      sendJson(res, 200, {
        sub: this.defaultSub,
        email: this.faults.canaryClaims?.email ?? "forbidden-userinfo-canary@example.invalid",
        preferred_username:
          this.faults.canaryClaims?.preferred_username ?? "forbidden_userinfo_canary",
        phone_number: this.faults.canaryClaims?.phone_number ?? "+84900000000",
      });
      return;
    }

    sendJson(res, 403, {
      error: "access_denied",
      error_description: `Forbidden MAS endpoint called by OP: ${pathname}`,
    });
  }
}
