import { boundedBody } from "./connection-device-flow";
import { matrixBrowserHeaders, matrixBrowserOrigins } from "./matrix-browser-policy";

const PROVIDERS = [
  { id: "apple", provider: "01J0000000000000000000000A", issuer: "https://appleid.apple.com" },
  { id: "google", provider: "01J00000000000000000000005", issuer: "https://accounts.google.com" },
] as const;
const PROVIDER_QUERY = "/api/admin/v1/upstream-oauth-providers?filter%5Benabled%5D=true&page%5Bfirst%5D=32&count=false";
const STATE_MARKER = /<span hidden data-atum-signup="(open|paused)" data-atum-email-login="(on|off)" data-atum-email-signup="(on|off)"><\/span>/gu;

type MasReader = { issuer: string; read: (path: string) => Promise<unknown> };

function record(value: unknown): value is Record<string, unknown> {
  return !!value && typeof value === "object" && !Array.isArray(value);
}

function upstreamMethods(value: unknown) {
  if (!record(value) || !Array.isArray(value.data) || value.data.length > 32 ||
      !record(value.links) || value.links.next != null) throw new Error("invalid MAS provider page");

  const data = value.data;
  // The Atum overlay orders Apple before Google. The admin collection is
  // paginated by ULID, so its order differs from the hosted chooser.
  return PROVIDERS.flatMap(({ id, provider, issuer }) => {
    const rows = data.filter((item: unknown) => record(item) && item.id === provider);
    if (rows.length === 0) return [];
    if (rows.length !== 1 || rows[0].type !== "upstream-oauth-provider" || !record(rows[0].attributes) ||
        rows[0].attributes.issuer !== issuer || rows[0].attributes.disabled_at !== null ||
        typeof rows[0].attributes.registration_token_required !== "boolean") {
      throw new Error("invalid MAS provider");
    }
    return [{ id, provider, registrationTokenRequired: rows[0].attributes.registration_token_required }];
  });
}

async function readSite(issuer: string, fetchMas: typeof fetch) {
  const response = await fetchMas(issuer, {
    headers: { Accept: "text/html" },
    cache: "no-store",
    credentials: "omit",
    redirect: "error",
    signal: AbortSignal.timeout(3000),
  });
  if (!response.ok || !/^text\/html(?:;|$)/iu.test(response.headers.get("content-type") ?? "")) {
    await response.body?.cancel();
    throw new Error("MAS site unavailable");
  }
  const markers = [...(await boundedBody(response, 128 * 1024)).matchAll(STATE_MARKER)];
  if (markers.length !== 1) throw new Error("MAS signup state unavailable");
  const [, signup, email, emailSignup] = markers[0]!;
  return { signup, email: email === "on", emailSignup: emailSignup === "on" };
}

export function publicSignInHandlers(
  getMas: () => MasReader | null,
  env: Record<string, string | undefined> = process.env,
  fetchMas: typeof fetch = fetch,
) {
  function headers(request: Request) {
    let cors: Headers | null = null;
    try {
      cors = matrixBrowserHeaders(request, { origins: matrixBrowserOrigins(env.ATUM_MATRIX_BROWSER_ORIGINS) });
    } catch {
      // Bad browser allowlist configuration grants no cross-origin access.
    }
    return cors ?? new Headers({
      "Vary": "Origin",
      "Cache-Control": "no-store",
      "Content-Type": "application/json",
      "X-Content-Type-Options": "nosniff",
    });
  }

  return {
    async GET(request: Request) {
      const responseHeaders = headers(request);
      try {
        const mas = getMas();
        if (!mas) throw new Error("MAS not configured");
        const issuer = new URL(mas.issuer);
        if (issuer.protocol !== "https:" || issuer.href !== mas.issuer || issuer.pathname !== "/" ||
            issuer.username || issuer.password || issuer.search || issuer.hash) {
          throw new Error("invalid MAS issuer");
        }
        const [site, providers] = await Promise.all([
          readSite(issuer.href, fetchMas),
          mas.read(PROVIDER_QUERY).then(upstreamMethods),
        ]);
        const methods: Array<{ id: string; provider?: string }> = providers.map(({ id, provider }) => ({ id, provider }));
        if (site.email) methods.push({ id: "email" });
        if (!methods.length) throw new Error("no supported sign-in methods");
        const signup = site.signup === "open" &&
          (site.emailSignup || providers.some((item) => !item.registrationTokenRequired)) ? "open" : "paused";
        responseHeaders.set("Cache-Control", "public, max-age=60, s-maxage=60");
        return Response.json({ version: 1, issuer: issuer.href, signup, methods }, { headers: responseHeaders });
      } catch {
        return Response.json({ error: "sign_in_methods_unavailable" }, { status: 503, headers: responseHeaders });
      }
    },
    OPTIONS(request: Request) {
      const responseHeaders = headers(request);
      if (!responseHeaders.has("Access-Control-Allow-Origin") ||
          request.headers.get("Access-Control-Request-Method") !== "GET" ||
          request.headers.get("Access-Control-Request-Headers")) {
        return new Response(null, { status: 403, headers: responseHeaders });
      }
      responseHeaders.set("Access-Control-Allow-Methods", "GET");
      responseHeaders.append("Vary", "Access-Control-Request-Method, Access-Control-Request-Headers");
      return new Response(null, { status: 204, headers: responseHeaders });
    },
  };
}
