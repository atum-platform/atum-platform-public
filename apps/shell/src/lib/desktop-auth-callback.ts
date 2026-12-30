/**
 * The desktop OAuth bridge contract.
 *
 * Google -> Supabase redirects the *browser* to this app. Before this page
 * existed the redirect target was `atum://auth-callback/<state>` directly, so
 * the browser navigated to a scheme it cannot render and the tab was stranded
 * on Supabase's last paint forever, with no indication that sign-in had
 * actually succeeded.
 *
 * This module owns the one piece of logic worth testing on its own: turning a
 * received `(state, code|error)` into the exact deep link the desktop expects,
 * or refusing. It is deliberately a pure function with no Supabase client and
 * no network — the authorization code MUST NOT be exchanged here. The desktop
 * main process holds the PKCE verifier and performs
 * `exchangeCodeForSession`; a code exchanged here would be spent, and the
 * desktop's own exchange would then fail.
 *
 * The patterns below mirror `auth-deep-link.ts` in atum-app. Validating here
 * is defence in depth, not the security boundary: the desktop treats every
 * `atum://` URL as hostile input regardless. The point is that this page never
 * builds an `href` out of unvalidated URL input.
 */

/** base64url, 16-128 chars — `randomSecret(24)` in the desktop produces 32. */
const STATE_PATTERN = /^[A-Za-z0-9_-]{16,128}$/;
/** Authorization codes are RFC 3986 `unreserved` in every GoTrue build. */
const CODE_PATTERN = /^[A-Za-z0-9._~-]{1,4096}$/;
/** Upstream error identifiers are short snake_case tokens (`access_denied`). */
const ERROR_PATTERN = /^[a-z0-9_-]{1,64}$/;

export type DesktopAuthHandoff =
  | { ok: true; deepLink: string; outcome: "success" | "error" }
  | { ok: false; reason: "state_invalid" | "code_invalid" | "error_invalid" | "missing_result" | "ambiguous_result" };

/**
 * Build the `atum://auth-callback/<state>` deep link for a received callback.
 * `code` and `error` are mutually exclusive: GoTrue sends exactly one, and
 * accepting both would let a crafted URL smuggle a second meaning.
 */
export function desktopAuthHandoff(state: string | undefined, code: string | null, error: string | null): DesktopAuthHandoff {
  if (!state || !STATE_PATTERN.test(state)) return { ok: false, reason: "state_invalid" };
  if (code && error) return { ok: false, reason: "ambiguous_result" };

  if (code) {
    if (!CODE_PATTERN.test(code)) return { ok: false, reason: "code_invalid" };
    return { ok: true, deepLink: `atum://auth-callback/${state}?code=${code}`, outcome: "success" };
  }

  if (error) {
    if (!ERROR_PATTERN.test(error)) return { ok: false, reason: "error_invalid" };
    return { ok: true, deepLink: `atum://auth-callback/${state}?error=${error}`, outcome: "error" };
  }

  return { ok: false, reason: "missing_result" };
}
