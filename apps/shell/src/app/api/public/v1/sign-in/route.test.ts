// @vitest-environment node
import { NextRequest } from "next/server";
import { describe, expect, it, vi } from "vitest";

const state = vi.hoisted(() => ({ getMas: vi.fn(), browserSession: vi.fn() }));
vi.mock("@/lib/admin-mas-auth", () => ({ adminMasReader: state.getMas }));
vi.mock("@supabase/ssr", () => ({ createServerClient: state.browserSession }));

import { middleware, requiresBetaAccess } from "@/middleware";
import { publicSignInHandlers } from "@/lib/public-sign-in";
import { GET } from "./route";

const url = "https://api.atumplatform.com/api/public/v1/sign-in";
const issuer = "https://auth.atumplatform.com/";
const origin = "https://web.atum.test";
const google = { id: "google", provider: "01J00000000000000000000005" };
const apple = { id: "apple", provider: "01J0000000000000000000000A" };
const email = { id: "email" };

function provider(method: typeof google, tokenRequired = false) {
  return { type: "upstream-oauth-provider", id: method.provider, attributes: {
    issuer: method.id === "apple" ? "https://appleid.apple.com" : "https://accounts.google.com",
    disabled_at: null, registration_token_required: tokenRequired,
  } };
}

function fixture(open: boolean, emailLogin: boolean, emailSignup: boolean, rows: unknown[]) {
  const fetchMas = vi.fn<typeof fetch>(async () => new Response(
    `<span hidden data-atum-signup="${open ? "open" : "paused"}" data-atum-email-login="${emailLogin ? "on" : "off"}" data-atum-email-signup="${emailSignup ? "on" : "off"}"></span>`,
    { headers: { "Content-Type": "text/html; charset=utf-8" } },
  ));
  const read = vi.fn(async () => ({ data: rows, links: { self: "/api/admin/v1/upstream-oauth-providers" } }));
  const getMas = () => ({ issuer, read });
  const handlers = publicSignInHandlers(getMas, { ATUM_MATRIX_BROWSER_ORIGINS: JSON.stringify([origin]) }, fetchMas);
  return { ...handlers, getMas, read, fetchMas };
}

describe("advertised sign-in methods", () => {
  it.each([
    ["Google only", true, false, false, [provider(google)], "open", [google]],
    ["dual", true, false, false, [provider(google), provider(apple)], "open", [apple, google]],
    ["public", true, true, true, [provider(google), provider(apple)], "open", [apple, google, email]],
    ["closed", false, false, false, [provider(google, true), provider(apple, true)], "paused", [apple, google]],
    ["all providers require tokens", true, false, false, [provider(google, true)], "paused", [google]],
    ["restriction holds new registration", false, true, true, [provider(google)], "paused", [google, email]],
    ["restricted without passwords", false, false, false, [provider(google)], "paused", [google]],
    ["unknown provider", true, false, false, [provider(google), { ...provider(apple), id: "01J0000000000000000000000B" }], "open", [google]],
  ] as const)("%s reports what the hosted MAS offers", async (_mode, open, emailLogin, emailSignup, rows, signup, methods) => {
    const { GET, fetchMas, read } = fixture(open, emailLogin, emailSignup, [...rows]);
    const response = await GET(new Request(url, { headers: { Origin: origin, Cookie: "irrelevant=test" } }));
    expect(response.status).toBe(200);
    expect(await response.json()).toEqual({ version: 1, issuer, signup, methods });
    expect(response.headers.get("cache-control")).toBe("public, max-age=60, s-maxage=60");
    expect(response.headers.get("vary")).toBe("Origin");
    expect(response.headers.get("access-control-allow-origin")).toBe(origin);
    expect(response.headers.has("access-control-allow-credentials")).toBe(false);
    expect(response.headers.has("set-cookie")).toBe(false);
    expect(fetchMas).toHaveBeenCalledWith(issuer, expect.objectContaining({
      credentials: "omit", redirect: "error", cache: "no-store", headers: { Accept: "text/html" },
    }));
    expect(read).toHaveBeenCalledWith(
      "/api/admin/v1/upstream-oauth-providers?filter%5Benabled%5D=true&page%5Bfirst%5D=32&count=false");
  });

  it("returns an uncached error when MAS state is unavailable or inconsistent", async () => {
    const wrong = provider(apple);
    wrong.attributes.issuer = "https://wrong.example";
    for (const rows of [[], [wrong], [provider(google), provider(google)]]) {
      const { GET } = fixture(true, false, false, rows);
      const response = await GET(new Request(url));
      expect(response.status).toBe(503);
      expect(response.headers.get("cache-control")).toBe("no-store");
      expect(await response.json()).toEqual({ error: "sign_in_methods_unavailable" });
    }

    const { GET, fetchMas, read } = fixture(true, false, false, [provider(google)]);
    fetchMas.mockResolvedValueOnce(new Response("<html>stock MAS</html>", { headers: { "Content-Type": "text/html" } }));
    expect((await GET(new Request(url))).status).toBe(503);
    read.mockRejectedValueOnce(new Error("unavailable"));
    expect((await GET(new Request(url))).status).toBe(503);
  });

  it("rejects an invalid MAS issuer before any fetch and varies CORS by origin", async () => {
    const { getMas, fetchMas, OPTIONS, GET } = fixture(true, false, false, [provider(google)]);
    const badIssuer = publicSignInHandlers(() => ({ ...getMas(), issuer: "https://auth.atumplatform.com/wrong" }), {}, fetchMas);
    expect((await badIssuer.GET(new Request(url))).status).toBe(503);
    expect(fetchMas).not.toHaveBeenCalled();
    expect((await GET(new Request(url, { headers: { Origin: "https://wrong.example" } }))).headers
      .has("Access-Control-Allow-Origin")).toBe(false);
    const preflight = (requestOrigin: string, method: string, requestHeaders?: string) => OPTIONS(new Request(url, {
      method: "OPTIONS", headers: { Origin: requestOrigin, "Access-Control-Request-Method": method,
        ...(requestHeaders ? { "Access-Control-Request-Headers": requestHeaders } : {}) },
    }));
    expect(preflight(origin, "GET").status).toBe(204);
    expect(preflight(origin, "POST").status).toBe(403);
    expect(preflight(origin, "GET", "authorization").status).toBe(403);
    expect(preflight("https://wrong.example", "GET").status).toBe(403);
  });

  it("bypasses the browser session only on the exact discovery path", async () => {
    state.getMas.mockReturnValue(null);
    const edge = await middleware(new NextRequest(url));
    expect(edge.headers.get("x-middleware-next")).toBe("1");
    expect(edge.headers.has("set-cookie")).toBe(false);
    expect(state.browserSession).not.toHaveBeenCalled();
    expect(await GET(new Request(url))).toMatchObject({ status: 503 });
    expect(requiresBetaAccess("/api/public/v1/sign-in")).toBe(false);
    for (const sibling of ["/api/public/v1/sign-in/extra", "/api/public/v1/account/deletion", "/api/wallet"]) {
      expect(requiresBetaAccess(sibling)).toBe(true);
    }
  });
});
