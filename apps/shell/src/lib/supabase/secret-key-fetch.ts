type Fetch = typeof fetch;

/**
 * Supabase opaque secret keys belong in `apikey`, not bearer authorization.
 * Preserve real user/session bearer tokens and legacy service-role JWTs.
 */
export function secretKeyCompatibleFetch(secretKey: string, baseFetch: Fetch = fetch): Fetch {
  return async (input, init) => {
    const headers = new Headers(init?.headers);
    if (
      secretKey.startsWith("sb_secret_")
      && headers.get("authorization") === `Bearer ${secretKey}`
    ) {
      headers.delete("authorization");
    }
    return baseFetch(input, { ...init, headers });
  };
}
