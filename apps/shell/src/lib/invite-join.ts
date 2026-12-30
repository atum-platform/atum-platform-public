/**
 * Pure helpers for the public /j join page. The bearer token lives in the URL fragment
 * (`/j#<token>`), which a browser never sends to a server, so it cannot reach a hosting access log.
 * The legacy `/j/<token>` path still works: the page lifts the token out of the pathname and
 * immediately rewrites the address bar to the fragment form.
 */
export const JOIN_TOKEN = /^[A-Za-z0-9_-]{43,128}$/u;

export type JoinLookup = "share" | "email" | "contact" | "unavailable" | "unknown";

export interface JoinLocation { hash: string; pathname: string }

/** The token and, for the legacy path, the fragment-form URL to replace the address bar with. */
export function readJoinToken(location: JoinLocation): { token: string | null; rewriteTo: string | null } {
  const fragment = location.hash.startsWith("#") ? location.hash.slice(1) : location.hash;
  if (fragment !== "") return { token: JOIN_TOKEN.test(fragment) ? fragment : null, rewriteTo: null };
  const legacy = /^\/j\/([^/]+)\/?$/u.exec(location.pathname)?.[1];
  if (legacy !== undefined && JOIN_TOKEN.test(legacy)) return { token: legacy, rewriteTo: `/j#${legacy}` };
  return { token: null, rewriteTo: null };
}

/**
 * Resolves what the page should show. A failed lookup is `unknown` (neutral page), never
 * `unavailable`: an error is not an answer. The token only ever travels in the POST body.
 */
export async function resolveJoin(input: {
  location: JoinLocation;
  replaceUrl(url: string): void;
  fetchImpl?: typeof fetch;
}): Promise<{ token: string | null; landing: JoinLookup }> {
  const { token, rewriteTo } = readJoinToken(input.location);
  if (rewriteTo !== null) input.replaceUrl(rewriteTo);
  if (token === null) return { token: null, landing: "unavailable" };
  try {
    const response = await (input.fetchImpl ?? fetch)("/j/lookup", {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ token }),
      cache: "no-store",
      credentials: "omit",
      referrerPolicy: "no-referrer",
    });
    if (!response.ok) return { token, landing: "unknown" };
    const kind = ((await response.json()) as { kind?: unknown } | null)?.kind;
    return { token, landing: kind === "share" || kind === "email" || kind === "contact" || kind === "unavailable" ? kind : "unknown" };
  } catch { return { token, landing: "unknown" }; }
}
