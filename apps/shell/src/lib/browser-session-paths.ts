import { isMobileSignInDocument } from "./mobile-sign-in.ts";

export function bypassesBrowserSession(pathname: string) {
  const usesBotApiAuthentication = pathname.startsWith("/botatum_")
    || pathname.startsWith("/file/botatum_")
    || pathname.startsWith("/file/media/")
    || pathname.startsWith("/api/bot-api/")
    || pathname.startsWith("/api/bot-api-file/")
    || pathname.startsWith("/api/bot-api-capability/");
  const usesDesktopAuthentication = pathname === "/api/desktop/v1/apps"
    || pathname.startsWith("/api/desktop/v1/apps/");
  const usesManagedModelAuthentication = pathname.startsWith("/api/managed-model/");
  // The subscription edge authenticates a turn-scoped opaque grant token, never a browser session.
  const usesSubscriptionEdgeAuthentication = pathname.startsWith("/api/provider-connections/");
  // Every /api/matrix/** route authenticates its own MAS bearer, host/controller
  // credential, or public content-addressed Look Pack check; none uses a GoTrue
  // browser session. Reject dot-segment traversal defensively on raw path inputs.
  const usesMatrixAuthentication = pathname.startsWith("/api/matrix/")
    && !pathname.includes("\\")
    && !/(?:^|\/)(?:\.\.|%2e%2e|%2e\.|\.%2e)(?:\/|$)/i.test(pathname)
    && !/%2f|%5c/i.test(pathname);
  // Provider recall owns its app bearer and linked-account checks. It has no
  // browser cookie, so let this exact route reach those checks directly.
  const usesAdvisoryAppAuthentication = /^\/api\/apps\/[a-z][a-z0-9-]{0,62}\/advisory-context$/.test(pathname);
  // Self-serve app intake (0653) authenticates a developer bearer token in the route; these
  // exact shapes only, so no other /api/apps path skips the browser gates.
  const usesAppIntakeAuthentication = /^\/api\/apps\/v1\/submissions(?:\/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}(?:\/(?:complete|verify-domain|withdraw|files\/[0-9a-f]{64}))?)?$/u.test(pathname);
  return (
    pathname === "/manifest.webmanifest"
    || pathname === "/sw.js"
    || pathname === "/offline"
    // Apple's association file, the OAuth callback shared by the phone's
    // Matrix/account/Drive grants, and the exact app-link callback
    // (spec/mobile-native-api/v1.3; spec/mobile-drive/v1): public, exact,
    // and no session or cookie.
    || isMobileSignInDocument(pathname)
    || pathname === "/api/public/v1/sign-in"
    // Native MCP authenticates the agent Matrix bearer at its exact endpoint.
    || pathname === "/api/mcp/owner-chats"
    || pathname === "/api/mcp/google"
    || pathname === "/api/mcp/audience"
    || pathname === "/api/mcp/agent-learning"
    // These exact payment surfaces use signed provider evidence or render a
    // public return instruction. Neither browser cookies nor redirects pay.
    || pathname === "/api/payments/payos/webhook"
    || pathname === "/api/payments/apple/notifications"
    // Signed-out deletion progress owns token admission on this exact receipt path.
    || /^\/api\/public\/v1\/account-deletion\/[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/u.test(pathname)
    // Amazon SNS posts SES bounce/complaint feedback here; authenticity is the SNS signature on the
    // one configured topic (lib/sns-message-verifier.ts), not a session.
    || pathname === "/api/mail-feedback/ses"
    || pathname === "/api/identity/claims/matrix-handoff"
    || pathname === "/link/start"
    || pathname === "/payments/return"
    || pathname === "/payments/protons"
    || pathname.startsWith("/api/cron/")
    || pathname.startsWith("/api/platform/")
    || usesBotApiAuthentication
    || usesDesktopAuthentication
    || usesManagedModelAuthentication
    || usesSubscriptionEdgeAuthentication
    || usesMatrixAuthentication
    || usesAdvisoryAppAuthentication
    || usesAppIntakeAuthentication
  );
}
