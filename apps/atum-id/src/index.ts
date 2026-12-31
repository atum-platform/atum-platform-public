import { readFileSync } from "node:fs";
import type { RequestListener } from "node:http";
import type { TLSSocket } from "node:tls";
import {
  active,
  b64,
  check,
  ISSUER,
  now,
  sha256,
  Refusal,
  resolveAtumIdEnabled,
  validateConfig,
  type AtumIdOptions,
  type Runtime,
} from "./config.js";
import { atumIdViews, renderErrorPage } from "./views/index.js";
import { ATUM_ID_COPY, pickAtumIdLocale } from "./copy/index.js";
import { interactions, normalizeCookies, selectCookies } from "./interaction.js";
import { json, navigation, authorizationError, resolveClientIp } from "./http.js";
import { handleLink } from "./link-complete.js";
import { PostgresAuthority } from "./authority.js";
import { createProvider } from "./provider.js";
import { UpstreamMas } from "./upstream-mas.js";

export * from "./config.js";
export * from "./authority.js";
export * from "./adapter.js";
export * from "./ui-contracts.js";
export * from "./upstream-mas.js";
export { ASSERTION_TYPE, completionDigest, statusDigest } from "./link-complete.js";
export { normalizeIp, resolveClientIp } from "./http.js";

const assets = new Map([
  ["/atum-id.css", { mime: "text/css; charset=utf-8", body: readFileSync(new URL("../public/atum-id.css", import.meta.url)) }],
  ["/atum-mark.svg", { mime: "image/svg+xml", body: readFileSync(new URL("../public/atum-mark.svg", import.meta.url)) }],
]);

export function createAtumIdApp(
  options: AtumIdOptions,
  env: NodeJS.ProcessEnv = process.env,
): RequestListener {
  const c: Runtime = {
    ...options,
    issuer: options.issuer ?? ISSUER,
    views: options.views ?? atumIdViews,
    enabled: resolveAtumIdEnabled(options.enabled, env.ATUM_ID_ENABLED),
  };
  validateConfig(c);
  if (c.issuer === ISSUER && c.clients.some(({ status }) => status === "cohort" || status === "live")) {
    check(env.ATUM_ID_ALLOW_PRODUCTION_ISSUER === "true" && c.authority instanceof PostgresAuthority);
  }
  const origin = new URL(c.issuer);
  const op = createProvider(c);
  const interact = interactions(c, op, new UpstreamMas(c.mas, c.issuer));
  op.use(async (ctx, next) => {
    try {
      await next();
    } finally {
      const location = ctx.response.get("Location");
      const uid = /\/interaction\/([\w-]{43})$/.exec(location)?.[1] ?? ctx.path.split("/")[2] ?? "";
      normalizeCookies(ctx.res, uid);
    }
  });
  const dispatch = op.callback();
  // G1 local failure budget, separate from transaction-backed principal/client limits.
  const failures = new Map<string, { count: number; until: number }>();
  return async (req, res) => {
    res.setHeader(
      "content-security-policy",
      "default-src 'none'; frame-ancestors 'none'; base-uri 'none'; style-src 'self'; img-src 'self'; form-action 'self'",
    );
    res.setHeader("referrer-policy", "no-referrer");
    res.setHeader("cache-control", "no-store");
    res.setHeader("x-content-type-options", "nosniff");
    let locale = pickAtumIdLocale(null, req.headers["accept-language"]);
    try {
      check((req.socket as TLSSocket).encrypted && req.headers.host === origin.host);
      for (const k of ["host", "origin", "authorization", "content-type"])
        check((req.headersDistinct[k]?.length ?? 0) <= 1);
      const clientIp = resolveClientIp(req, c.trustedProxy);
      for (const k of Object.keys(req.headers))
        if (k === "forwarded" || k.startsWith("x-forwarded-") || k === "cf-connecting-ip") delete req.headers[k];
      check(req.url && /^\/(?!\/)/.test(req.url) && !req.url.includes("#"));
      const url = new URL(req.url, origin);
      check(url.origin === origin.origin && url.pathname + url.search === req.url);
      const path = url.pathname;
      const asset = assets.get(path);
      if (asset && req.method === "GET" && !url.search) {
        res.setHeader("cache-control", "public, max-age=3600");
        res.setHeader("cross-origin-resource-policy", "same-origin");
        res.setHeader("content-type", asset.mime);
        return res.end(asset.body);
      }
      if (path === "/healthz" && req.method === "GET" && !url.search) {
        return json(res, { ok: true, enabled: c.enabled });
      }
      if (!c.enabled) {
        if (
          req.method === "GET" &&
          !url.search &&
          (path === "/jwks" || path === "/.well-known/openid-configuration")
        ) {
          delete req.headers.cookie;
          return await dispatch(req, res);
        }
        if (
          path === "/authorize" ||
          path.startsWith("/authorize/") ||
          path === "/token" ||
          path.startsWith("/interaction/") ||
          path === "/upstream/callback" ||
          path === "/link/complete" ||
          path === "/link/status"
        ) {
          throw new Refusal(503, "temporarily_unavailable");
        }
        throw new Refusal(404, "invalid_request");
      }
      const jar = new Map<string, string>();
      for (const part of req.headers.cookie?.split(";") ?? []) {
        const eq = part.indexOf("="),
          name = part.slice(0, eq).trim();
        if (!name.startsWith("__Host-")) continue;
        check(eq > 0 && !jar.has(name));
        jar.set(name, part.slice(eq + 1).trim());
      }
      if (path === "/link/complete" || path === "/link/status") {
        check(!url.search);
        return await handleLink(c, req, res, path === "/link/status");
      }
      // Never accept a previous OP session as authentication.
      if (path === "/token") {
        const address = sha256(clientIp);
        const time = now();
        const bucket = failures.get(address);
        if (bucket && bucket.until > time && bucket.count >= 30) {
          res.setHeader("retry-after", String(bucket.until - time));
          return json(res, { error: "rate_limited" }, 429);
        }
        res.once("finish", () => {
          if (res.statusCode < 400 || res.statusCode >= 500) return;
          const current = failures.get(address);
          if (current && current.until > time) current.count++;
          else {
            if (failures.size >= 4096) failures.delete(failures.keys().next().value!);
            failures.set(address, { count: 1, until: time + 60 });
          }
        });
        check(req.method === "POST", 405);
        check(
          !("cookie" in req.headers) &&
            !req.headers["transfer-encoding"] &&
            +(req.headers["content-length"] ?? 0) <= 8192,
        );
      }
      delete req.headers.cookie;
      if (path.startsWith("/interaction/") || path === "/upstream/callback")
        return await interact(req, res, url, jar, (lang) => { locale = lang; }, clientIp);
      if (path === "/authorize") {
        check(req.method === "GET", 405);
        navigation(req);
        check(Buffer.byteLength(url.search.slice(1)) <= 2048);
        try {
          decodeURIComponent(url.search);
          check(!url.search || url.search.slice(1).split("&").every(pair => pair.indexOf("=") > 0));
        } catch {
          throw new Refusal();
        }
        const q = url.searchParams;
        check(new Set(q.keys()).size === q.size);
        const d = await active(c, q.get("client_id")).catch((e) => {
          if (e instanceof Refusal && e.code === "invalid_client") throw new Refusal(400, "invalid_client");
          throw e;
        });
        check(q.get("redirect_uri") === d.redirect_uri, 400, "invalid_redirect_uri");
        check(q.get("response_type") === "code", 400, "unsupported_response_type");
        check(!q.has("response_mode") || q.get("response_mode") === "query");
        const state = q.get("state") ?? "";
        const deny = (error: string) => authorizationError(res, c.issuer, d.redirect_uri, error, state);
        for (const key of ["request", "request_uri", "registration"])
          if (q.has(key)) return deny(key + "_not_supported");
        const allowed = [
          "client_id",
          "redirect_uri",
          "response_type",
          "scope",
          "state",
          "nonce",
          "code_challenge",
          "code_challenge_method",
          "response_mode",
        ];
        if ([...q.keys()].some((k) => !allowed.includes(k)) || !/^[\w-]{43,128}$/.test(state))
          return deny("invalid_request");
        if (q.get("scope") !== "openid") return deny("invalid_scope");
        if (
          !/^[\w-]{43,128}$/.test(q.get("nonce") ?? "") ||
          q.get("code_challenge_method") !== "S256" ||
          !b64.test(q.get("code_challenge") ?? "")
        )
          return deny("invalid_request");
      } else if (/^\/authorize\/[\w-]{43}$/.test(path)) {
        navigation(req);
        check(!url.search);
        const uid = path.slice("/authorize/".length);
        selectCookies(req, jar, uid);
        const ticket = await c.vault.take<{ client: string }>("Resume", uid);
        check(ticket, 400, "interaction_expired");
        await active(c, ticket.client);
      } else if (path === "/token") {
        check(!url.search && !req.headers.origin);
        check(!req.headers.authorization, 401, "invalid_client");
      } else
        check(
          req.method === "GET" &&
            !url.search &&
            (path === "/jwks" || path === "/.well-known/openid-configuration"),
          404,
        );
      await dispatch(req, res);
    } catch (error) {
      if (res.headersSent) return res.end();
      const failure = error instanceof Refusal ? error : new Refusal(503, "temporarily_unavailable");
      if (failure.code === "invalid_token") res.setHeader("www-authenticate", 'Bearer error="invalid_token"');
      if ([429, 503].includes(failure.status)) res.setHeader("retry-after", "5");
      if (/^\/(authorize(?:[/?]|$)|interaction\/|upstream\/callback(?:\?|$))/.test(req.url ?? "")) {
        res.setHeader("referrer-policy", "no-referrer");
        res.statusCode = failure.status;
        res.setHeader("atum-id-error", failure.code);
        res.setHeader("content-type", "text/html; charset=utf-8");
        return res.end(renderErrorPage(failure.code, locale, { copy: ATUM_ID_COPY }));
      }
      json(res, { error: failure.code }, failure.status);
    }
  };
}
