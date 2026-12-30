/**
 * The documents the iPhone needs from the API host: Apple's association file,
 * the OAuth callback shared by its Matrix, account and Drive grants, and the
 * associated-domain app-link fallback.
 *
 * Framework-free so it runs under `node --test`; the route handlers under
 * `src/app` only return these responses. Neither response reads the request,
 * so a callback's `code` and `state` never reach application code or its logs.
 */

export const APPLE_APP_SITE_ASSOCIATION_PATH = "/.well-known/apple-app-site-association";
export const IOS_OAUTH_CALLBACK_PATH = "/oauth/ios/callback";
export const IOS_APP_LINK_CALLBACK_PREFIX = "/atum/app-link/";
const OPAQUE_NONCE = /^[A-Za-z0-9_-]{43}$/u;

/** Team ID and App ID (atum-mobile docs/evidence/2026-10-05-apple-setup.md). */
const IOS_APP_ID = "7D5FC62RXD.com.atum.mobile";

/** These paths answer on the API host itself, for Apple and for the app, never as a login or account redirect. */
export function isMobileSignInDocument(pathname: string): boolean {
  return pathname === APPLE_APP_SITE_ASSOCIATION_PATH || pathname === IOS_OAUTH_CALLBACK_PATH
    || pathname.startsWith(IOS_APP_LINK_CALLBACK_PREFIX)
      && OPAQUE_NONCE.test(pathname.slice(IOS_APP_LINK_CALLBACK_PREFIX.length));
}

// `applinks` covers exactly the callback path; `webcredentials` is what
// ASWebAuthenticationSession's HTTPS callback requires.
const ASSOCIATION = JSON.stringify({
  applinks: { details: [{ appIDs: [IOS_APP_ID], components: [
    { "/": IOS_OAUTH_CALLBACK_PATH },
    { "/": `${IOS_APP_LINK_CALLBACK_PREFIX}*` },
  ] }] },
  webcredentials: { apps: [IOS_APP_ID] },
});

/** `GET /.well-known/apple-app-site-association`: 200, JSON, never a redirect. */
export function appleAppSiteAssociation(): Response {
  return new Response(ASSOCIATION, {
    status: 200,
    headers: { "Content-Type": "application/json", "X-Content-Type-Options": "nosniff" },
  });
}

// Static, with no script, image, font or link to load: nothing on the page can
// carry the callback URL anywhere, and the referrer policy covers what remains.
const CALLBACK_PAGE = `<!doctype html>
<html lang="vi">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="referrer" content="no-referrer">
<meta name="robots" content="noindex">
<title>Quay lại Atum</title>
<style>
body{margin:0;min-height:100vh;display:flex;align-items:center;justify-content:center;font-family:-apple-system,system-ui,sans-serif;background:#fff;color:#111;text-align:center}
@media (prefers-color-scheme:dark){body{background:#000;color:#f5f5f5}}
main{padding:24px}
h1{font-size:1.5rem;margin:0 0 8px}
p{margin:0;opacity:.7}
</style>
</head>
<body>
<main>
<h1>Quay lại Atum</h1>
<p lang="en">Return to Atum</p>
</main>
</body>
</html>
`;

/** `GET /oauth/ios/callback`: the page a browser shows if it lands here instead of the app. */
export function iosOAuthCallbackPage(): Response {
  return new Response(CALLBACK_PAGE, {
    status: 200,
    headers: {
      "Content-Type": "text/html; charset=utf-8",
      "Cache-Control": "no-store",
      "Referrer-Policy": "no-referrer",
      "X-Content-Type-Options": "nosniff",
      "Content-Security-Policy": "default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'",
    },
  });
}

/** Browser fallback for the associated-domain app-link return. The native app
 * normally intercepts this path; if it does not, the static response still
 * exposes no code, initiation id, destination, or account state. */
export function iosAppLinkCallbackPage(): Response {
  return iosOAuthCallbackPage();
}
