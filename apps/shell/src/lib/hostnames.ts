/**
 * Two hostnames, one deployment (docs/operations/shell-hostnames.md).
 *
 * `ATUM_API_HOSTNAME` (e.g. `api.atumplatform.com`) is what the Desktop bakes
 * in and what other services call. `ATUM_ACCOUNT_ORIGIN` (e.g.
 * `https://account.atumplatform.com`) is where people land: sign-in handoff,
 * Proton checkout, invites, device pairing. The routes are identical on both;
 * the split is enforced at the edge by moving *browser navigations* off the
 * API host. Fetches, webhooks and the Desktop's JSON calls never redirect, so
 * a machine that reaches the API host on a page path keeps working, and a
 * person who follows a link minted from an API-host request ends up on the
 * account host with the same path and query.
 *
 * Both variables unset (nonprod, local) disables the rule entirely. The
 * historical `*.vercel.app` hostname is not redirected: installed Desktop
 * builds that still bake it keep their sign-in flow unchanged.
 *
 * This module is framework-free so it runs under `node --test`; the
 * middleware turns the returned target into the actual 308.
 */
import { bypassesBrowserSession } from "./browser-session-paths.ts";

type Env = Record<string, string | undefined>;

export const DEFAULT_PUBLIC_SITE_ORIGIN = "https://atumplatform.com";

/**
 * The first-party browser origin used for links that leave the API surface.
 * Production already configures `ATUM_ACCOUNT_ORIGIN` as the place people
 * land; local and incomplete deployments fall back to Atum's owned site.
 */
export function publicSiteOrigin(env: Env = process.env): string {
  const configured = env.ATUM_ACCOUNT_ORIGIN?.trim().replace(/\/+$/u, "") ?? "";
  if (!configured) return DEFAULT_PUBLIC_SITE_ORIGIN;
  try {
    const parsed = new URL(configured);
    if (parsed.protocol !== "https:" || parsed.pathname !== "/" || parsed.search || parsed.hash)
      return DEFAULT_PUBLIC_SITE_ORIGIN;
    return parsed.origin;
  } catch {
    return DEFAULT_PUBLIC_SITE_ORIGIN;
  }
}

export function hostnamePolicy(env: Env = process.env) {
  const apiHostname = env.ATUM_API_HOSTNAME?.trim().toLowerCase() ?? "";
  const accountOrigin = env.ATUM_ACCOUNT_ORIGIN?.trim().replace(/\/+$/u, "") ?? "";
  if (!apiHostname || !accountOrigin) return null;
  try {
    const parsed = new URL(accountOrigin);
    if (parsed.protocol !== "https:" || parsed.pathname !== "/" || parsed.search || parsed.hash) return null;
    if (parsed.hostname === apiHostname) return null;
    return { apiHostname, accountOrigin: parsed.origin };
  } catch {
    return null;
  }
}

/** Fetch Metadata first; the Accept header is the fallback for clients without it. */
export function isBrowserNavigation(request: Request) {
  const dest = request.headers.get("sec-fetch-dest");
  if (dest) return dest === "document";
  const mode = request.headers.get("sec-fetch-mode");
  if (mode) return mode === "navigate";
  const accept = request.headers.get("accept") ?? "";
  return request.method === "GET" && accept.split(",").some((part) => part.trim().split(";")[0] === "text/html");
}

function requestHostname(request: Request) {
  const forwarded = request.headers.get("x-forwarded-host")?.split(",", 1)[0]?.trim();
  const host = forwarded || request.headers.get("host") || new URL(request.url).host;
  return (host.split(":", 1)[0] ?? "").toLowerCase();
}

/**
 * The account-origin URL a browser navigation on the API host must be sent
 * to, or `null` when the request stays where it is.
 */
export function accountRedirectTarget(request: Request, env: Env = process.env): URL | null {
  const policy = hostnamePolicy(env);
  if (!policy) return null;
  if (requestHostname(request) !== policy.apiHostname) return null;
  const url = new URL(request.url);
  if (url.pathname.startsWith("/api/")) return null;
  // The API host is the iPhone's association and callback host
  // (spec/mobile-native-api/v1.3): Apple reads the file there and callback proof
  // stays there, even in a browser.
  if (bypassesBrowserSession(url.pathname)) return null;
  if (!isBrowserNavigation(request)) return null;
  return new URL(`${url.pathname}${url.search}`, policy.accountOrigin);
}
