import { request as httpRequest } from "node:http";
import { request as httpsRequest } from "node:https";
import {
  computeLinkCompleteRequestDigest,
  generateEs256KeyPair,
  generatePkceS256,
  randomBase64Url,
  signJwtEs256,
  signJwtUnsigned,
  type Es256Jwk,
  type Es256KeyPair,
  type JwtHeader,
  type JwtPayload,
  type PkcePair,
} from "./crypto.ts";

export const JWT_BEARER_CLIENT_ASSERTION_TYPE =
  "urn:ietf:params:oauth:client-assertion-type:jwt-bearer";

export const LINK_COMPLETE_ASSERTION_TYP = "atum-id-link-complete+jwt";

export interface ParsedCookie {
  name: string;
  value: string;
  raw: string;
  secure: boolean;
  httpOnly: boolean;
  path?: string;
  domain?: string;
  sameSite?: string;
  maxAge?: number;
  expires?: string;
}

export function parseSetCookieHeader(header: string): ParsedCookie {
  const segments = header.split(";").map((s) => s.trim());
  const first = segments[0] ?? "";
  const eqIdx = first.indexOf("=");
  const name = eqIdx >= 0 ? first.slice(0, eqIdx).trim() : first.trim();
  const value = eqIdx >= 0 ? first.slice(eqIdx + 1).trim() : "";

  const parsed: ParsedCookie = {
    name,
    value,
    raw: header,
    secure: false,
    httpOnly: false,
  };

  for (const attr of segments.slice(1)) {
    const idx = attr.indexOf("=");
    const attrName = (idx >= 0 ? attr.slice(0, idx) : attr).trim().toLowerCase();
    const attrVal = idx >= 0 ? attr.slice(idx + 1).trim() : "";
    if (attrName === "secure") parsed.secure = true;
    else if (attrName === "httponly") parsed.httpOnly = true;
    else if (attrName === "path") parsed.path = attrVal;
    else if (attrName === "domain") parsed.domain = attrVal;
    else if (attrName === "samesite") parsed.sameSite = attrVal;
    else if (attrName === "max-age") {
      const n = Number(attrVal);
      if (!Number.isNaN(n)) parsed.maxAge = n;
    } else if (attrName === "expires") parsed.expires = attrVal;
  }

  return parsed;
}

/**
 * Per-tab cookie jar supporting strict __Host- cookie inspection,
 * hostile sibling-domain cookie injection, and duplicate cookie headers (N-H1..H2).
 */
export class TestCookieJar {
  private cookies = new Map<string, ParsedCookie>();
  private history: ParsedCookie[] = [];

  ingestSetCookie(headers: string[] | string | undefined): ParsedCookie[] {
    if (!headers) return [];
    const list = Array.isArray(headers) ? headers : [headers];
    const parsedList: ParsedCookie[] = [];
    for (const raw of list) {
      const parsed = parseSetCookieHeader(raw);
      parsedList.push(parsed);
      this.history.push(parsed);
      if (parsed.maxAge === 0 || parsed.value === "") {
        this.cookies.delete(parsed.name);
      } else {
        this.cookies.set(parsed.name, parsed);
      }
    }
    return parsedList;
  }

  get(name: string): ParsedCookie | undefined {
    return this.cookies.get(name);
  }

  list(): ParsedCookie[] {
    return [...this.cookies.values()];
  }

  getHistory(): ParsedCookie[] {
    return [...this.history];
  }

  delete(name: string): void {
    this.cookies.delete(name);
  }

  clear(): void {
    this.cookies.clear();
  }

  clone(): TestCookieJar {
    const copy = new TestCookieJar();
    for (const [k, v] of this.cookies.entries()) {
      copy.cookies.set(k, { ...v });
    }
    copy.history = this.history.map((c) => ({ ...c }));
    return copy;
  }

  /** Inject a hostile cookie (e.g. planted from a compromised sibling subdomain with Domain=.atumplatform.com) */
  injectHostileCookie(name: string, value: string, domain = ".atumplatform.com"): void {
    this.cookies.set(name, {
      name,
      value,
      raw: `${name}=${value}; Domain=${domain}; Path=/`,
      secure: false,
      httpOnly: false,
      path: "/",
      domain,
    });
  }

  toHeader(extraPairs: Array<[string, string]> = []): string {
    const parts: string[] = [];
    for (const cookie of this.cookies.values()) {
      parts.push(`${cookie.name}=${cookie.value}`);
    }
    for (const [k, v] of extraPairs) {
      parts.push(`${k}=${v}`);
    }
    return parts.join("; ");
  }

  /** Produces a Cookie header containing duplicate names (e.g. sibling-domain shadowing attack) */
  toHeaderWithDuplicate(name: string, duplicateValue: string, duplicateFirst = true): string {
    const parts: string[] = [];
    if (duplicateFirst) {
      parts.push(`${name}=${duplicateValue}`);
    }
    for (const cookie of this.cookies.values()) {
      parts.push(`${cookie.name}=${cookie.value}`);
    }
    if (!duplicateFirst) {
      parts.push(`${name}=${duplicateValue}`);
    }
    return parts.join("; ");
  }
}

export interface HttpResponse {
  status: number;
  headers: Record<string, string | string[] | undefined>;
  setCookies: string[];
  body: string;
  url: string;
  json<T = Record<string, unknown>>(): T;
  header(name: string): string | undefined;
}

export interface RawHttpOptions {
  method?: string;
  headers?: Record<string, string>;
  body?: string;
  cookieJar?: TestCookieJar;
  rawCookieHeader?: string;
  timeoutMs?: number;
  rejectUnauthorized?: boolean;
}

export async function rawHttpRequest(
  url: string,
  options: RawHttpOptions = {},
): Promise<HttpResponse> {
  const parsed = new URL(url);
  const method = (options.method ?? "GET").toUpperCase();
  const headers: Record<string, string> = { ...(options.headers ?? {}) };

  if (options.rawCookieHeader !== undefined) {
    headers.cookie = options.rawCookieHeader;
  } else if (options.cookieJar) {
    const cookieStr = options.cookieJar.toHeader();
    if (cookieStr.length > 0) {
      headers.cookie = cookieStr;
    }
  }

  if (options.body !== undefined && !Object.keys(headers).some((k) => k.toLowerCase() === "content-length")) {
    headers["content-length"] = String(Buffer.byteLength(options.body, "utf8"));
  }

  const requester = parsed.protocol === "https:" ? httpsRequest : httpRequest;

  return new Promise<HttpResponse>((resolve, reject) => {
    const req = requester(
      parsed,
      {
        method,
        headers,
        timeout: options.timeoutMs ?? 15_000,
        ...(parsed.protocol === "https:"
          ? { rejectUnauthorized: options.rejectUnauthorized ?? true }
          : {}),
      },
      (res) => {
        const chunks: Buffer[] = [];
        res.on("data", (chunk: Buffer | string) => {
          chunks.push(typeof chunk === "string" ? Buffer.from(chunk) : chunk);
        });
        res.on("end", () => {
          const body = Buffer.concat(chunks).toString("utf8");
          const rawSetCookie = res.headers["set-cookie"];
          const setCookies = Array.isArray(rawSetCookie)
            ? rawSetCookie
            : rawSetCookie
              ? [rawSetCookie]
              : [];
          if (options.cookieJar && setCookies.length > 0) {
            options.cookieJar.ingestSetCookie(setCookies);
          }

          const normalizedHeaders: Record<string, string | string[] | undefined> = {};
          for (const [k, v] of Object.entries(res.headers)) {
            normalizedHeaders[k.toLowerCase()] = v;
          }

          resolve({
            status: res.statusCode ?? 0,
            headers: normalizedHeaders,
            setCookies,
            body,
            url,
            json<T = Record<string, unknown>>(): T {
              return JSON.parse(body) as T;
            },
            header(name: string): string | undefined {
              const val = normalizedHeaders[name.toLowerCase()];
              if (Array.isArray(val)) return val.join(", ");
              return val;
            },
          });
        });
      },
    );

    req.on("timeout", () => {
      req.destroy(new Error(`HTTP request timed out after ${options.timeoutMs ?? 15_000}ms: ${method} ${url}`));
    });
    req.on("error", reject);

    if (options.body !== undefined) {
      req.write(options.body);
    }
    req.end();
  });
}

export interface SyntheticRpOptions {
  clientId: string;
  redirectUri: string;
  extraRedirectUris?: string[];
  appId?: string;
  keyPair?: Es256KeyPair;
  nowMs?: () => number;
}

export interface ClientAssertionOverrides {
  iss?: string;
  sub?: string;
  aud?: string | string[];
  iat?: number;
  exp?: number;
  jti?: string;
  typ?: string;
  kid?: string;
  keyPair?: Es256KeyPair;
  unsigned?: boolean;
  headerOverrides?: Partial<JwtHeader>;
  extraClaims?: Record<string, unknown>;
}

export interface LinkCompleteAssertionInput {
  linkCompleteUrl: string;
  bearerToken: string;
  claimId: string;
  claimToken: string;
  method?: string;
  requestDigestOverride?: string;
  /** Claim name for request digest (default "atum_request_digest") */
  digestClaimName?: string;
}

export interface AuthRequestState {
  state: string;
  nonce: string;
  pkce: PkcePair;
  redirectUri: string;
  authorizeUrl: string;
}

/**
 * Synthetic confidential OIDC RP client (ES256 private_key_jwt + PKCE S256)
 * for exercising Atum ID authorization, token exchange, key rotation, and /link/complete.
 */
export class SyntheticRpClient {
  readonly clientId: string;
  readonly redirectUri: string;
  readonly extraRedirectUris: string[];
  readonly appId: string;
  private activeKey: Es256KeyPair;
  private keys: Es256KeyPair[];
  private nowMsFn: () => number;

  constructor(options: SyntheticRpOptions) {
    this.clientId = options.clientId;
    this.redirectUri = options.redirectUri;
    this.extraRedirectUris = options.extraRedirectUris ?? [];
    this.appId = options.appId ?? `app-${options.clientId}`;
    this.activeKey = options.keyPair ?? generateEs256KeyPair(`${options.clientId}-k1`);
    this.keys = [this.activeKey];
    this.nowMsFn = options.nowMs ?? (() => Date.now());
  }

  getActiveKey(): Es256KeyPair {
    return this.activeKey;
  }

  getJwks(): { keys: Es256Jwk[] } {
    return {
      keys: this.keys.map((k) => k.publicJwk),
    };
  }

  rotateKey(newKid = `${this.clientId}-k${this.keys.length + 1}`): Es256KeyPair {
    const next = generateEs256KeyPair(newKid);
    this.activeKey = next;
    this.keys.unshift(next);
    return next;
  }

  retireOldKeys(): void {
    this.keys = [this.activeKey];
  }

  setClock(nowMs: () => number): void {
    this.nowMsFn = nowMs;
  }

  createAuthRequest(
    authorizeEndpoint: string,
    overrides: Record<string, string | undefined | null> = {},
  ): AuthRequestState {
    const pkce = generatePkceS256();
    const state = randomBase64Url(32);
    const nonce = randomBase64Url(32);

    const params: Record<string, string | undefined | null> = {
      client_id: this.clientId,
      redirect_uri: this.redirectUri,
      response_type: "code",
      scope: "openid",
      state,
      nonce,
      code_challenge: pkce.codeChallenge,
      code_challenge_method: "S256",
      ...overrides,
    };

    const url = new URL(authorizeEndpoint);
    for (const [k, v] of Object.entries(params)) {
      if (v !== undefined && v !== null) {
        url.searchParams.set(k, v);
      }
    }

    return {
      state: params.state ?? state,
      nonce: params.nonce ?? nonce,
      pkce,
      redirectUri: params.redirect_uri ?? this.redirectUri,
      authorizeUrl: url.toString(),
    };
  }

  /**
   * Builds RFC 7523 private_key_jwt client assertion targeted strictly at /token
   * (Master Plan §2.3.3: exp <= 60s, ES256, iss=sub=client_id, aud=tokenEndpoint, unique jti).
   */
  buildTokenClientAssertion(
    tokenEndpoint: string,
    overrides: ClientAssertionOverrides = {},
  ): { assertion: string; jti: string; iat: number; exp: number } {
    const nowSec = Math.floor(this.nowMsFn() / 1000);
    const iat = overrides.iat ?? nowSec;
    const exp = overrides.exp ?? iat + 60;
    const jti = overrides.jti ?? `tok-jti-${randomBase64Url(16)}`;
    const keyPair = overrides.keyPair ?? this.activeKey;

    const payload: JwtPayload = {
      iss: overrides.iss ?? this.clientId,
      sub: overrides.sub ?? this.clientId,
      aud: overrides.aud ?? tokenEndpoint,
      iat,
      exp,
      jti,
      ...(overrides.extraClaims ?? {}),
    };

    const headerOverrides: Partial<JwtHeader> = {
      typ: overrides.typ ?? "JWT",
      kid: overrides.kid ?? keyPair.kid,
      ...(overrides.headerOverrides ?? {}),
    };

    const assertion = overrides.unsigned
      ? signJwtUnsigned(payload, headerOverrides)
      : signJwtEs256(payload, keyPair, headerOverrides);

    return { assertion, jti, iat, exp };
  }

  /**
   * Builds distinct RFC 7523 client assertion for POST /link/complete
   * per Master Plan §2.3.3:
   * - ES256, known kid, iss=sub=client_id
   * - sole aud = exact completion URL
   * - fresh iat, exp <= 60s, unique jti
   * - distinct typ = "atum-id-link-complete+jwt"
   * - signed canonical digest of (POST, URL, sha256(bearer), claim_id, sha256(claim_token))
   */
  buildLinkCompleteAssertion(
    input: LinkCompleteAssertionInput,
    overrides: ClientAssertionOverrides = {},
  ): { assertion: string; jti: string; requestDigest: string; iat: number; exp: number } {
    const nowSec = Math.floor(this.nowMsFn() / 1000);
    const iat = overrides.iat ?? nowSec;
    const exp = overrides.exp ?? iat + 60;
    const jti = overrides.jti ?? `lc-jti-${randomBase64Url(16)}`;
    const keyPair = overrides.keyPair ?? this.activeKey;

    const requestDigest =
      input.requestDigestOverride ??
      computeLinkCompleteRequestDigest({
        method: input.method ?? "POST",
        url: input.linkCompleteUrl,
        bearerToken: input.bearerToken,
        claimId: input.claimId,
        claimToken: input.claimToken,
      });

    const digestClaimName = input.digestClaimName ?? "atum_request_digest";

    const payload: JwtPayload = {
      iss: overrides.iss ?? this.clientId,
      sub: overrides.sub ?? this.clientId,
      aud: overrides.aud ?? input.linkCompleteUrl,
      iat,
      exp,
      jti,
      [digestClaimName]: requestDigest,
      ...(overrides.extraClaims ?? {}),
    };

    const headerOverrides: Partial<JwtHeader> = {
      typ: overrides.typ ?? LINK_COMPLETE_ASSERTION_TYP,
      kid: overrides.kid ?? keyPair.kid,
      ...(overrides.headerOverrides ?? {}),
    };

    const assertion = overrides.unsigned
      ? signJwtUnsigned(payload, headerOverrides)
      : signJwtEs256(payload, keyPair, headerOverrides);

    return { assertion, jti, requestDigest, iat, exp };
  }

  async exchangeAuthorizationCode(
    tokenEndpoint: string,
    params: {
      code: string;
      codeVerifier?: string;
      redirectUri?: string;
      grantType?: string;
      clientAssertionOverride?: string;
      clientAssertionTypeOverride?: string;
      assertionOverrides?: ClientAssertionOverrides;
      omitClientAssertion?: boolean;
      extraFormParams?: Record<string, string>;
      headers?: Record<string, string>;
    },
  ): Promise<{ response: HttpResponse; jti: string | null }> {
    const form = new URLSearchParams();
    form.set("client_id", this.clientId);
    form.set("grant_type", params.grantType ?? "authorization_code");
    form.set("code", params.code);
    form.set("redirect_uri", params.redirectUri ?? this.redirectUri);
    if (params.codeVerifier !== undefined) {
      form.set("code_verifier", params.codeVerifier);
    }

    let jti: string | null = null;
    if (!params.omitClientAssertion) {
      form.set(
        "client_assertion_type",
        params.clientAssertionTypeOverride ?? JWT_BEARER_CLIENT_ASSERTION_TYPE,
      );
      if (params.clientAssertionOverride !== undefined) {
        form.set("client_assertion", params.clientAssertionOverride);
      } else {
        const built = this.buildTokenClientAssertion(tokenEndpoint, params.assertionOverrides);
        jti = built.jti;
        form.set("client_assertion", built.assertion);
      }
    }

    if (params.extraFormParams) {
      for (const [k, v] of Object.entries(params.extraFormParams)) {
        form.set(k, v);
      }
    }

    const response = await rawHttpRequest(tokenEndpoint, {
      method: "POST",
      headers: {
        "content-type": "application/x-www-form-urlencoded",
        accept: "application/json",
        ...(params.headers ?? {}),
      },
      body: form.toString(),
    });

    return { response, jti };
  }

  async callLinkComplete(
    linkCompleteUrl: string,
    params: {
      bearerToken?: string;
      claimId: string;
      claimToken: string;
      clientIdOverride?: string;
      clientAssertionOverride?: string;
      clientAssertionTypeOverride?: string;
      assertionOverrides?: ClientAssertionOverrides;
      requestDigestOverride?: string;
      omitClientAssertion?: boolean;
      extraHeaders?: Record<string, string>;
      cookieJar?: TestCookieJar;
    },
  ): Promise<{ response: HttpResponse; jti: string | null; requestDigest: string | null }> {
    const form = new URLSearchParams();
    form.set("client_id", params.clientIdOverride ?? this.clientId);
    form.set("claim_id", params.claimId);
    form.set("claim_token", params.claimToken);

    let jti: string | null = null;
    let requestDigest: string | null = null;

    if (!params.omitClientAssertion) {
      form.set(
        "client_assertion_type",
        params.clientAssertionTypeOverride ?? JWT_BEARER_CLIENT_ASSERTION_TYPE,
      );
      if (params.clientAssertionOverride !== undefined) {
        form.set("client_assertion", params.clientAssertionOverride);
      } else {
        const built = this.buildLinkCompleteAssertion(
          {
            linkCompleteUrl,
            bearerToken: params.bearerToken ?? "",
            claimId: params.claimId,
            claimToken: params.claimToken,
            requestDigestOverride: params.requestDigestOverride,
          },
          params.assertionOverrides,
        );
        jti = built.jti;
        requestDigest = built.requestDigest;
        form.set("client_assertion", built.assertion);
      }
    }

    const headers: Record<string, string> = {
      "content-type": "application/x-www-form-urlencoded",
      accept: "application/json",
      ...(params.extraHeaders ?? {}),
    };
    if (params.bearerToken !== undefined) {
      headers.authorization = `Bearer ${params.bearerToken}`;
    }

    const response = await rawHttpRequest(linkCompleteUrl, {
      method: "POST",
      headers,
      body: form.toString(),
      cookieJar: params.cookieJar,
    });

    return { response, jti, requestDigest };
  }
}
