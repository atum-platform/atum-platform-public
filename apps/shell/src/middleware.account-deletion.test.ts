// @vitest-environment node
import { afterEach, expect, it, vi } from "vitest";
const state = vi.hoisted(() => ({ service: vi.fn(), browserSession: vi.fn() }));
vi.mock("server-only", () => ({}));
vi.mock("@supabase/ssr", () => ({ createServerClient: state.browserSession }));
vi.mock("@/lib/supabase/config", () => ({ getSupabaseConfig: () => ({ url: "https://supabase.example", anonKey: "test-only" }) }));
vi.mock("@/lib/supabase/service", () => ({ createServiceRoleClient: state.service }));
import { NextRequest } from "next/server";
import { bypassesBrowserSession, middleware } from "./middleware";
import { matrixV1RouteModule } from "@/lib/matrix-v1-test-helper";
const account = matrixV1RouteModule("account/deletion");
import * as progress from "./app/api/public/v1/account-deletion/[requestId]/route";

const ID = "1a2b3c4d-5e6f-4a7b-8c9d-0e1f2a3b4c5d";
afterEach(() => { vi.unstubAllEnvs(); vi.resetAllMocks(); });

it("admits the native deletion route and only the exact, lowercase public progress read", async () => {
  expect(bypassesBrowserSession("/api/matrix/v1/account/deletion")).toBe(true);
  expect(bypassesBrowserSession(`/api/public/v1/account-deletion/${ID}`)).toBe(true);
  for (const path of [`/api/public/v1/account-deletion/${ID.toUpperCase()}`, `/api/public/v1/account-deletion/${ID}/`,
    `/api/public/v1/account-deletion/${ID}/x`, "/api/public/v1/account-deletion", "/api/public/v1/other",
    "/api/matrix", "/api/matrixfoo"]) expect(bypassesBrowserSession(path), path).toBe(false);
  const response = await middleware(new NextRequest(`https://api.atum.test/api/public/v1/account-deletion/${ID}`));
  expect(response.headers.get("x-middleware-next")).toBe("1");
  expect(response.headers.get("location")).toBeNull();
  expect(state.browserSession).not.toHaveBeenCalled();
});

it("the public read is GET-only, switched off by default, and costs nothing without a token", async () => {
  expect(Object.keys(progress).filter(name => /^[A-Z]+$/.test(name))).toEqual(["GET"]);
  expect(progress.dynamic).toBe("force-dynamic");
  const context = { params: Promise.resolve({ requestId: ID }) };
  const off = await progress.GET(new Request(`https://api.atum.test/api/public/v1/account-deletion/${ID}`), context);
  expect(off.status).toBe(503);
  expect(await off.json()).toEqual({ error: "matrix_503", details: { reason: "deletion_unavailable" } });
  vi.stubEnv("ATUM_ACCOUNT_DELETION_ENABLED", "true");
  const missing = await progress.GET(new Request(`https://api.atum.test/api/public/v1/account-deletion/${ID}`), context);
  expect(missing.status).toBe(404);
  expect(missing.headers.get("cache-control")).toBe("no-store");
  expect(state.service).not.toHaveBeenCalled();
});

it("native route admission runs before the disabled feature check", async () => {
  vi.stubEnv("ATUM_ACCOUNT_DELETION_ENABLED", "");
  const url = "https://api.atum.test/api/matrix/v1/account/deletion";
  expect((await account.GET(new Request(url))).status).toBe(401);
  const disabled = await account.POST(new Request(url, { method: "POST", headers: { authorization: "Bearer native-test" } }));
  expect(disabled.status).toBe(503);
  expect(await disabled.json()).toEqual({ error: "matrix_503", details: { reason: "deletion_unavailable" } });
  expect(state.service).not.toHaveBeenCalled();
});
