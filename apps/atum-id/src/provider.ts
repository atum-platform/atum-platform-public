import { ATUM_ID_COPY, pickAtumIdLocale } from "./copy/index.js";
import { renderErrorPage } from "./views/index.js";
import Provider, { errors } from "oidc-provider";
import { createLocalJWKSet, jwtVerify } from "jose";
import { adapter, approval } from "./adapter.js";
import { active, check, clientMetadata, sha256, type Runtime } from "./config.js";
import { ASSERTION_TYPE, checkAssertion } from "./link-complete.js";

export const cookies = {
  session: "__Host-atum-id-session",
  interaction: "__Host-atum-id-interaction",
  resume: "__Host-atum-id-resume",
};
const off = { enabled: false };
const cookieOptions = { secure: true, httpOnly: true, sameSite: "lax" as const, signed: true, path: "/" };
const fields = ["sub", "atum_installation_id", "atum_link_state", "atum_link_epoch", "atum_link_attempt"];
const allowed = new Set([...fields, "iss", "aud", "iat", "exp", "nonce"]);
const tokenParams = [
  "client_id",
  "client_assertion",
  "client_assertion_type",
  "redirect_uri",
  "code",
  "grant_type",
  "code_verifier",
];

export function createProvider(c: Runtime) {
  const releases = new WeakMap<object, () => Promise<void>>();
  const publicKeys = createLocalJWKSet({
    keys: c.signingKeys.map(({ kid, kty, crv, x, y, alg, use }) => ({ kid, kty, crv, x, y, alg, use })),
  });
  const op = new Provider(c.issuer, {
    adapter: adapter(c),
    jwks: { keys: c.signingKeys },
    clients: c.clients.map(clientMetadata),
    routes: { authorization: "/authorize", token: "/token", jwks: "/jwks" },
    features: {
      registration: off,
      devInteractions: off,
      userinfo: off,
      introspection: off,
      revocation: off,
      deviceFlow: off,
      clientCredentials: off,
      jwtResponseModes: off,
      requestObjects: off,
      backchannelLogout: off,
      rpInitiatedLogout: off,
      pushedAuthorizationRequests: off,
      resourceIndicators: off,
      dPoP: off,
      claimsParameter: off,
    },
    subjectTypes: ["pairwise"],
    responseTypes: ["code"],
    scopes: ["openid"],
    claims: { openid: fields },
    clientAuthMethods: ["private_key_jwt"],
    enabledJWA: { clientAuthSigningAlgValues: ["ES256"], idTokenSigningAlgValues: ["ES256"] },
    formats: { bitsOfOpaqueRandomness: 256 },
    // 9.x supports only S256. The HTTP boundary also explicitly requires it.
    pkce: { required: () => true },
    expiresWithSession: () => false,
    ttl: {
      AuthorizationCode: 60,
      AccessToken: 300,
      IdToken: 300,
      Interaction: 600,
      Session: 600,
      Grant: 600,
    },
    clockTolerance: 0,
    cookies: { names: cookies, keys: c.cookieKeys, long: cookieOptions, short: cookieOptions },
    interactions: { url: (_ctx, i) => "/interaction/" + i.uid },
    async pairwiseIdentifier(_ctx, accountId, client) {
      return (await approval(c, accountId, client.clientId)).sub;
    },
    async findAccount(ctx, accountId) {
      const a = await approval(c, accountId, ctx.oidc.client!.clientId);
      return {
        accountId,
        async claims() {
          return {
            sub: accountId,
            atum_installation_id: a.atum_installation_id,
            atum_link_state: a.atum_link_state,
            atum_link_epoch: a.atum_link_epoch,
            ...(a.atum_link_attempt ? { atum_link_attempt: a.atum_link_attempt } : {}),
          };
        },
      };
    },
    async assertJwtClientAuthClaimsAndHeader(ctx, p, h, client) {
      const body = ctx.oidc.body!;
      try {
        const d = await active(c, client.clientId);
        check(body.client_id === client.clientId && body.client_assertion_type === ASSERTION_TYPE &&
          typeof body.client_assertion === "string" && body.client_assertion.length <= 4096 &&
          !Object.hasOwn(body, "client_secret"));
        await checkAssertion(c, d, h, p, c.issuer + "token", "JWT");
      } catch {
        throw new errors.InvalidClientAuth();
      }
      if (body.grant_type !== "authorization_code") throw new errors.UnsupportedGrantType();
      // Let the provider verify the actual code, redirect and PKCE binding before consumption.
      if (Object.keys(body).some(k => !tokenParams.includes(k)) ||
        !body.code || !body.redirect_uri || Object.values(body).some(v => typeof v !== "string" || !v))
        throw new errors.InvalidRequest("invalid token form");
      releases.set(ctx.req, await c.vault.acquireCode(sha256(String(body.code))));
    },
    renderError(ctx) {
      ctx.type = "text/html";
      ctx.set("atum-id-error", "invalid_request");
      ctx.body = renderErrorPage("invalid_request", pickAtumIdLocale(null, ctx.get("accept-language")), {
        copy: ATUM_ID_COPY,
      });
    },
  });
  op.proxy = false;
  op.silent = true;
  op.use(async (ctx, next) => {
    try {
      await next();
    } finally {
      await releases.get(ctx.req)?.();
    }
  });
  op.use(async (ctx, next) => {
    await next();
    if (ctx.path === "/.well-known/openid-configuration" && ctx.status === 200) {
      delete (ctx.body as Record<string, unknown>).claims_supported;
      Object.assign(ctx.body as object, {
        response_modes_supported: ["query"],

        request_parameter_supported: false,
      });
    }
    if (ctx.path === "/token" && ctx.status === 200) {
      const body = ctx.body as Record<string, unknown>;
      // Guard the output of the pinned signer against accidental claim expansion on upgrade.
      try {
        const code = ctx.oidc.entities.AuthorizationCode;
        check(
          code?.grantId &&
            code.clientId &&
            code.nonce &&
            body.access_token === ctx.oidc.entities.AccessToken?.jti,
        );
        const a = await approval(c, code.grantId, code.clientId);
        const { payload: p, protectedHeader } = await jwtVerify(String(body.id_token), publicKeys, {
          algorithms: ["ES256"],
          issuer: c.issuer,
          audience: a.client,
          subject: a.sub,
        });
        check(
          Object.keys(protectedHeader).every(k => k === "alg" || k === "kid") &&
            protectedHeader.kid &&
            Object.keys(body).sort().join(",") === "access_token,expires_in,id_token,scope,token_type" &&
            body.scope === "openid" && body.token_type === "Bearer" &&
            typeof body.expires_in === "number" && body.expires_in > 0 && body.expires_in <= 300 &&
            Object.keys(p).every((k) => allowed.has(k)) &&
            p.nonce === code.nonce &&
            p.aud === a.client &&
            !body.refresh_token &&
            p.exp &&
            p.iat &&
            p.exp > p.iat &&
            p.exp - p.iat <= 300 &&
            p.atum_installation_id === a.atum_installation_id &&
            p.atum_link_state === a.atum_link_state &&
            p.atum_link_epoch === a.atum_link_epoch &&
            p.atum_link_attempt === a.atum_link_attempt,
        );
      } catch {
        ctx.status = 500;
        ctx.body = { error: "server_error" };
      }
    }
  });
  return op;
}
