import { createServerClient } from "@supabase/ssr";
import { NextResponse, type NextRequest } from "next/server";
import { accountMembershipAccess } from "@/lib/account-membership-access";
import { betaAccess, closedBetaEnabled } from "@/lib/beta-access";
import { postAuthContinuation } from "@/lib/claims/auth-continuation";
import { getSupabaseConfig } from "@/lib/supabase/config";
import { accountRedirectTarget } from "@/lib/hostnames";
import { MATRIX_LINK_HINT_COOKIE } from "@/lib/link-initiation-constants";
import { bypassesBrowserSession } from "./lib/browser-session-paths";
export { bypassesBrowserSession } from "./lib/browser-session-paths";

/** The public join page: `/j#<token>` (token in the fragment), legacy `/j/<token>`, and `/j/lookup`. */
export function isJoinPath(pathname: string) {
  return pathname === "/j" || pathname.startsWith("/j/");
}


/**
 * The claim page, token inspection, and post-redemption completion route must
 * answer directly rather than becoming login redirects. The app hands the
 * browser a fragment token, so the page has to load and strip it synchronously;
 * completion must expose its own 401 so the page can restore sign-in. These
 * paths grant nothing: redemption still requires a session, active membership,
 * CSRF, and possession-bound state, while completion rechecks its authenticated
 * user and sealed redeemed-user handoff inside the route.
 */
export function isClaimRedemptionEntryPoint(pathname: string) {
  return (
    pathname === "/link/start"
    || pathname === "/link/claim"
    || pathname === "/api/identity/claims/inspect"
    || pathname === "/api/identity/claims/matrix-handoff"
    || pathname === "/api/identity/claims/complete"
  );
}

/**
 * These exact documents own their MAS/session guard. They remain public to the
 * legacy middleware only so a visitor without a Supabase cookie can reach the
 * dedicated sign-in and its content-free callback/dashboard denial.
 */
export function isMasAdminRoute(pathname: string) {
  return pathname === "/admin"
    || pathname === "/admin/sign-in"
    || pathname === "/admin/auth/callback"
    || pathname === "/admin/mission-control"
    || pathname === "/admin/dashboard"
    || pathname === "/admin/releases"
    || pathname === "/admin/money"
    || pathname === "/admin/system"
    || /^\/admin\/mission-control\/api\/(snapshot|people|activity)$/.test(pathname)
    || pathname === "/admin/reports"
    || pathname === "/admin/people"
    || /^\/admin\/people\/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/u.test(pathname);
}

function protectPrivateDocument(pathname: string, response: NextResponse) {
  if (pathname === "/link/claim") {
    response.headers.set("cache-control", "private, no-store");
    response.headers.set("referrer-policy", "no-referrer");
    response.headers.set("content-security-policy", "frame-ancestors 'none'");
    response.headers.set("x-frame-options", "DENY");
  }
  if (pathname === "/admin/reports" || pathname === "/admin/people") {
    response.headers.set("cache-control", "private, no-store");
  }
  return response;
}

export function requiresActiveBrowserMembership(pathname: string) {
  return (
    !bypassesBrowserSession(pathname)
    && !isClaimRedemptionEntryPoint(pathname)
    && !isMasAdminRoute(pathname)
    && pathname !== "/"
    && pathname !== "/login"
    && !pathname.startsWith("/auth/")
    && pathname !== "/api/identity/ensure"
    // Company invite-link landing page: public, offers only "Open in Atum" / download.
    && !isJoinPath(pathname)
  );
}

/**
 * The closed-beta gate sits inside the membership gate's scope, minus the two
 * paths an invited account must reach *before* it holds any grant. Excluding
 * them is not a hole: `/invite/<token>` and the redeem route are how a friend
 * converts a link into access, so gating them would deadlock every invitation.
 */
export function requiresBetaAccess(pathname: string) {
  return (
    requiresActiveBrowserMembership(pathname)
    && !pathname.startsWith("/invite/")
    && pathname !== "/api/invites/redeem"
  );
}

/** Set on the login redirect so the signed-in bounce below does not loop. */
const BETA_REQUIRED = "required";

function betaFailure(
  pathname: string,
  request: NextRequest,
  response: NextResponse,
  unavailable: boolean,
) {
  if (pathname.startsWith("/api/")) {
    return copyResponseCookies(response, NextResponse.json(
      { error: unavailable ? "beta_access_check_failed" : "beta_access_required" },
      { status: unavailable ? 503 : 403, headers: { "cache-control": "no-store" } },
    ));
  }
  const url = request.nextUrl.clone();
  url.pathname = "/login";
  url.search = "";
  url.searchParams.set("beta", unavailable ? "unavailable" : BETA_REQUIRED);
  return copyResponseCookies(response, NextResponse.redirect(url));
}

function copyResponseCookies(source: NextResponse, target: NextResponse) {
  source.cookies.getAll().forEach((cookie) => target.cookies.set(cookie));
  return target;
}

function membershipFailure(
  pathname: string,
  request: NextRequest,
  response: NextResponse,
  unavailable: boolean,
) {
  if (pathname.startsWith("/api/")) {
    return copyResponseCookies(response, NextResponse.json(
      { error: unavailable ? "membership_check_failed" : "membership_inactive" },
      { status: unavailable ? 503 : 403, headers: { "cache-control": "no-store" } },
    ));
  }
  const url = request.nextUrl.clone();
  const next = `${url.pathname}${url.search}`;
  url.pathname = "/";
  url.search = "";
  if (unavailable) url.searchParams.set("membership_check", "unavailable");
  url.searchParams.set("next", next);
  return copyResponseCookies(response, NextResponse.redirect(url));
}

export async function middleware(request: NextRequest) {
  const pathname = request.nextUrl.pathname;
  // People belong on the account hostname; machines on the API hostname. A
  // browser navigation that reaches the API host (a link minted from a Desktop
  // request's origin, a typed URL) is moved before any session logic runs.
  const accountTarget = accountRedirectTarget(request);
  if (accountTarget) return NextResponse.redirect(accountTarget, 308);
  // These shared routes validate Desktop tokens themselves. A Desktop caller
  // has no browser cookie; redirecting it would prevent account withdrawal.
  // Cookie-based calls retain browser membership, beta and route CSRF checks.
  const usesDesktopIdentityAppsAuthentication = request.headers.has("authorization")
    && ((request.method === "GET" && pathname === "/api/identity/apps")
      || (request.method === "POST" && /^\/api\/identity\/apps\/[a-z][a-z0-9_-]{0,63}\/disconnect$/u.test(pathname)));
  // Stop and Desk verify native owner grants; mint verifies host supervisor credentials.
  // Only these header-qualified POSTs skip browser gates, never cookie callers.
  // Bearer issuer calls reach route auth; cookie calls retain the browser gates.
  const usesConnectAuthentication = (request.headers.has("authorization") && request.method === "POST" && pathname === "/api/work/connect/assertion")
    || (request.method === "GET" && pathname === "/api/work/connect/jwks");
  const usesDesktopPeerPublicJwks = request.method === "GET" && pathname === "/api/work/desktop-peer/jwks";
  const usesWorkPhonePublicJwks = request.method === "GET" && pathname === "/api/work/phone/jwks";
  const usesCompanyWorkPublicJwks = request.method === "GET" && pathname === "/api/work/company/jwks";
  const usesHostBearerAuthentication = request.headers.has("authorization")
    && request.method === "POST"
    && (pathname === "/api/host/stop" || pathname === "/api/host/desk" || pathname === "/api/host/agent-control" || pathname === "/api/connections/openai-codex/mint" || pathname === "/api/connections/openai-codex/carry" || pathname === "/api/connections/openai-codex/uncarry" || pathname === "/api/connections/opencode-go/mint" || pathname === "/api/connections/openrouter-free/mint");
  const usesTrainingConfirmationBearer = request.headers.has("authorization")
    && ["GET","POST","DELETE"].includes(request.method)
    && ["/api/connections/openai-codex/training-confirmation", "/api/media/video-generation/consent"].includes(pathname);
  // Native proposal cards reuse the human bearer verifier at the route boundary.
  const usesGoogleProposalBearer = request.headers.has("authorization")
    && ((request.method === "GET" && pathname === "/api/connections/google/proposals")
      || (request.method === "POST"
        && /^\/api\/connections\/google\/proposals\/[0-9a-f-]{36}\/(delivered|approve|decline)$/i.test(pathname)));
  // The hint selects presentation only. The route still needs the sealed
  // possession cookie; legacy claim visits retain their browser session refresh.
  const matrixClaimReturn = pathname === "/link/claim"
    && process.env.ATUM_MATRIX_DOMAIN_ENABLED === "true"
    && process.env.ATUM_MATRIX_APP_LINKS_ENABLED === "true"
    && request.cookies.get(MATRIX_LINK_HINT_COOKIE)?.value === "1";
  if (bypassesBrowserSession(pathname) || usesConnectAuthentication || usesDesktopPeerPublicJwks || usesWorkPhonePublicJwks || usesCompanyWorkPublicJwks || usesDesktopIdentityAppsAuthentication || usesHostBearerAuthentication || usesTrainingConfirmationBearer || usesGoogleProposalBearer || matrixClaimReturn) {
    return protectPrivateDocument(pathname, NextResponse.next());
  }

  const config = getSupabaseConfig();
  if (!config) return protectPrivateDocument(pathname, NextResponse.next());

  let response = NextResponse.next({ request });
  const supabase = createServerClient(config.url, config.anonKey, {
    cookies: {
      getAll: () => request.cookies.getAll(),
      setAll(cookiesToSet) {
        cookiesToSet.forEach(({ name, value }) => request.cookies.set(name, value));
        response = NextResponse.next({ request });
        cookiesToSet.forEach(({ name, value, options }) => response.cookies.set(name, value, options));
      },
    },
  });

  const { data: { user } } = await supabase.auth.getUser();
  const isInvitePage = pathname.startsWith("/invite/");
  // The company invite-link landing page is public: it only offers "Open in Atum" / download, and
  // redeeming the token still requires a signed-in desktop session.
  const isJoinPage = isJoinPath(pathname);
  const isPublicRoute = pathname === "/login" || pathname.startsWith("/auth/") || isInvitePage || isJoinPage
    || isMasAdminRoute(pathname)
    || isClaimRedemptionEntryPoint(pathname);

  if (!user && !isPublicRoute) {
    const url = request.nextUrl.clone();
    const continuation = postAuthContinuation(pathname);
    url.pathname = "/login";
    url.search = "";
    if (continuation !== "/") url.searchParams.set("next", continuation);
    return NextResponse.redirect(url);
  }
  // A signed-in visitor is normally bounced off /login. Skip that bounce when
  // the beta gate sent them here, or the bounce and the gate redirect each
  // other forever.
  const betaNotice = request.nextUrl.searchParams.get("beta");
  if (user && pathname === "/login" && !betaNotice) {
    const invite = request.nextUrl.searchParams.get("invite");
    const continuation = postAuthContinuation(request.nextUrl.searchParams.get("next"));
    const url = request.nextUrl.clone();
    url.pathname = invite ? `/invite/${encodeURIComponent(invite)}` : continuation;
    url.search = "";
    return NextResponse.redirect(url);
  }
  if (user && process.env.ATUM_ACCOUNT_MEMBERSHIP_ENABLED === "true"
      && requiresActiveBrowserMembership(pathname)) {
    const access = await accountMembershipAccess(supabase);
    if (access !== "active") {
      return membershipFailure(pathname, request, response, access === "unavailable");
    }
  }
  if (user && closedBetaEnabled() && requiresBetaAccess(pathname)) {
    const access = await betaAccess(supabase);
    if (access !== "granted") {
      return betaFailure(pathname, request, response, access === "unavailable");
    }
  }

  return protectPrivateDocument(pathname, response);
}

export const config = {
  // Machine-only API prefixes and the four exact native MCP endpoints authenticate their own
  // bearer/token inside each route handler, never redirect on the API host (accountRedirectTarget
  // skips `/api/` and bypass paths), and receive no browser-document headers. Excluding them from
  // the matcher avoids invoking the middleware function on every high-volume machine/API request.
  matcher: [
    "/((?!_next/static|_next/image|favicon.ico|api/matrix/|api/bot-api/|api/bot-api-file/|api/bot-api-capability/|api/cron/|api/desktop/v1/apps(?:$|/)|api/managed-model/|api/provider-connections/|api/platform/|api/mcp/(?:owner-chats|google|audience|agent-learning)$|botatum_|file/botatum_|file/media/|.*\\.(?:svg|png|jpg|jpeg|gif|webp)$).*)",
  ],
};
