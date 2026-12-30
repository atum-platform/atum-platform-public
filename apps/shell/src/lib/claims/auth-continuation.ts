const ALLOWED_CONTINUATIONS = new Set(["/link/claim", "/link/apps"]);

/**
 * Post-authentication destinations are a closed allowlist, never a general
 * redirect. This keeps login continuation useful without creating an open
 * redirect or allowing a query/fragment to carry a claim token.
 */
export function postAuthContinuation(candidate: string | null | undefined) {
  return candidate && ALLOWED_CONTINUATIONS.has(candidate) ? candidate : "/";
}

export function authCallbackUrl(origin: string, invite: string | null, continuation: string) {
  const callback = new URL("/auth/callback", origin);
  if (invite) callback.searchParams.set("invite", invite);
  const next = postAuthContinuation(continuation);
  if (next !== "/") callback.searchParams.set("next", next);
  return callback;
}

export function postAuthDestination(invite: string | null, continuation: string | null | undefined) {
  return invite ? `/invite/${encodeURIComponent(invite)}` : postAuthContinuation(continuation);
}
