/**
 * Browser CSRF boundary for claim exchange and redemption.
 *
 * Next can expose an internal request URL (for example `localhost`) while the
 * browser-facing Host is different (`127.0.0.1` locally, or a proxy host in
 * production). Fetch Metadata is browser-controlled and survives that proxy
 * boundary. The effective-host comparison is the fallback for older clients
 * that do not send Sec-Fetch-Site. This fallback requires the deployment edge
 * to overwrite, rather than pass through, inbound X-Forwarded-Host and
 * X-Forwarded-Proto values.
 */
export function isSameOriginBrowserRequest(request: Request) {
  const fetchSite = request.headers.get("sec-fetch-site");
  if (fetchSite) return fetchSite === "same-origin";

  const origin = request.headers.get("origin");
  if (!origin) return false;
  try {
    const forwardedHost = request.headers.get("x-forwarded-host")?.split(",", 1)[0]?.trim();
    const host = forwardedHost || request.headers.get("host");
    const forwardedProto = request.headers.get("x-forwarded-proto")?.split(",", 1)[0]?.trim();
    const protocol = forwardedProto || new URL(request.url).protocol.slice(0, -1);
    const effectiveOrigin = host ? new URL(`${protocol}://${host}`).origin : new URL(request.url).origin;
    return new URL(origin).origin === effectiveOrigin;
  } catch {
    return false;
  }
}
