import * as oidc from "openid-client";
import { createHash } from "node:crypto";
import { decodeProtectedHeader } from "jose";
import { check, ISSUER, MAS_ISSUER, now, Refusal } from "./config.js";

export interface MasConfig {
  clientId: string;
  secret: string;
  issuer?: string;
  authorization_endpoint: string;
  token_endpoint: string;
  jwks_uri: string;
  revocation_endpoint: string;
  alg: "RS256" | "ES256";
  requireIss?: boolean;
  fetch?: oidc.CustomFetch;
}
export interface MasTransaction {
  state: string;
  nonce: string;
  verifier: string;
  started: number;
}
export class UpstreamMas {
  readonly issuer: string;
  readonly callback: string;
  constructor(
    private readonly config: MasConfig,
    issuer: string,
  ) {
    this.issuer = config.issuer ?? MAS_ISSUER;
    this.callback = issuer + "upstream/callback";
    check(config.clientId && config.secret && (config.alg === "RS256" || config.alg === "ES256"));
    if (issuer === ISSUER) check(this.issuer === MAS_ISSUER && !config.fetch);
    else check(this.issuer === MAS_ISSUER || /^https:\/\/(localhost|127\.0\.0\.1):\d+\/$/.test(this.issuer));
    const urls = [
      config.authorization_endpoint,
      config.token_endpoint,
      config.jwks_uri,
      config.revocation_endpoint,
    ];
    check(new Set(urls).size === 4);
    for (const endpoint of urls) {
      const u = new URL(endpoint);
      check(
        u.origin + "/" === this.issuer &&
          endpoint === u.href &&
          !u.username &&
          !u.password &&
          !u.search &&
          !u.hash,
      );
    }
  }
  private client(capture?: (access?: string, refresh?: string) => void) {
    const c = this.config;
    const client = new oidc.Configuration(
      {
        issuer: this.issuer,
        authorization_endpoint: c.authorization_endpoint,
        token_endpoint: c.token_endpoint,
        jwks_uri: c.jwks_uri,
        revocation_endpoint: c.revocation_endpoint,
        authorization_response_iss_parameter_supported: !!c.requireIss,
      },
      c.clientId,
      { id_token_signed_response_alg: c.alg, [oidc.clockTolerance]: 5 },
      oidc.ClientSecretBasic(c.secret),
    );
    client.timeout = 6;
    client[oidc.customFetch] = async (url, init) => {
      const response = c.fetch ? await c.fetch(url, init) : await fetch(url, init as RequestInit);
      // Capture only in this exchange's closure, including on subsequent validation failure.
      if (url === c.token_endpoint && response.ok && capture) {
        const body = (await response.clone().json()) as Record<string, unknown>;
        capture(
          typeof body.access_token === "string" ? body.access_token : undefined,
          typeof body.refresh_token === "string" ? body.refresh_token : undefined,
        );
        check(!("refresh_token" in body));
      }
      return response;
    };
    oidc.enableNonRepudiationChecks(client);
    return client;
  }
  async start(switching: boolean) {
    const tx: MasTransaction = {
      state: oidc.randomState(),
      nonce: oidc.randomNonce(),
      verifier: oidc.randomPKCECodeVerifier(),
      started: now(),
    };
    const url = oidc.buildAuthorizationUrl(this.client(), {
      redirect_uri: this.callback,
      response_type: "code",
      response_mode: "query",
      scope: "openid",
      code_challenge_method: "S256",
      code_challenge: await oidc.calculatePKCECodeChallenge(tx.verifier),
      state: tx.state,
      nonce: tx.nonce,
      ...(switching ? { prompt: "login" } : {}),
    });
    return { url: url.href, tx };
  }
  async exchange(url: URL, tx: MasTransaction) {
    check(url.origin + url.pathname === this.callback && tx.started + 600 > now());
    const p = url.searchParams;
    check(p.get("state") === tx.state && p.get("code") && !p.has("error"));
    if (this.config.requireIss || p.has("iss")) check(p.get("iss") === this.issuer);
    let access: string | undefined, refresh: string | undefined;
    const client = this.client((a, r) => {
      access = a;
      refresh = r;
    });
    try {
      const tokens = await oidc.authorizationCodeGrant(client, url, {
        expectedState: tx.state,
        expectedNonce: tx.nonce,
        pkceCodeVerifier: tx.verifier,
        idTokenExpected: true,
      });
      const claims = tokens.claims();
      check(
        tokens.id_token &&
          claims &&
          access &&
          access === tokens.access_token &&
          !tokens.refresh_token &&
          tokens.token_type.toLowerCase() === "bearer" &&
          (tokens.scope === undefined || tokens.scope === "openid"),
      );
      const header = decodeProtectedHeader(tokens.id_token);
      check(header.alg === this.config.alg && header.kid && !header.jku && !header.x5u && !header.jwk);
      check(
        claims.iss === this.issuer &&
          claims.aud === this.config.clientId &&
          claims.nonce === tx.nonce &&
          (claims.azp === undefined || claims.azp === this.config.clientId) &&
          typeof claims.sub === "string" &&
          claims.sub.trim() &&
          claims.sub.length <= 255 &&
          Number.isInteger(claims.iat) &&
          Number.isInteger(claims.exp) &&
          claims.iat >= tx.started - 5 &&
          claims.iat <= now() + 5 &&
          claims.exp > now() &&
          claims.exp > claims.iat,
      );
      for (const [claim, value] of [
        ["at_hash", access],
        ["c_hash", p.get("code")!],
        ["s_hash", tx.state],
      ] as const) {
        if (claims[claim] !== undefined)
          check(
            claims[claim] ===
              createHash("sha256").update(value).digest().subarray(0, 16).toString("base64url"),
          );
      }
      return { verified_issuer: this.issuer, verified_sub: claims.sub };
    } catch {
      throw new Refusal(502, "upstream_error");
    } finally {
      const results = await Promise.allSettled([
        ...(access ? [oidc.tokenRevocation(client, access, { token_type_hint: "access_token" })] : []),
        ...(refresh ? [oidc.tokenRevocation(client, refresh, { token_type_hint: "refresh_token" })] : []),
      ]);
      check(!refresh && results.every((r) => r.status === "fulfilled"), 502, "upstream_error");
    }
  }
}
