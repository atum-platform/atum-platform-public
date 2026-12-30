// @vitest-environment node
import { beforeEach, describe, expect, it, vi } from "vitest";
const appId = "00000000-0000-4000-8000-000000000002";
const launchId = "77777777-7777-4777-8777-777777777777";
const state = vi.hoisted(() => ({ app: null as Record<string, unknown> | null, data: true as unknown, error: null as unknown, args: null as unknown, scope: "" }));
vi.mock("server-only", () => ({}));
vi.mock("@/lib/app-credential-auth", () => ({ authenticateInboundApp: async (_service: unknown, _token: unknown, scope: string) => { state.scope = scope; return state.app; } }));
vi.mock("@/lib/supabase/service", () => ({ createServiceRoleClient: () => ({ schema: () => ({ rpc: async (_name: string, args: unknown) => {
  state.args = args; return { data: state.data, error: state.error };
} }) }) }));
import { POST } from "./route";
const request = (body: unknown = { profile: "atum.app-launch-session/1", launch_id: launchId }) => new Request("https://atum.example/api/platform/apps/launch/session", {
  method: "POST", headers: { authorization: "Bearer fixture", "content-type": "application/json" }, body: JSON.stringify(body),
});
beforeEach(() => { state.app = { source: "database", appUuid: appId }; state.data = true; state.error = null; state.args = null; });
describe("current launch session authority", () => {
  it("derives the app from its existing scoped credential and returns only a boolean", async () => {
    const response = await POST(request());
    expect(response.status).toBe(200);
    expect(await response.json()).toEqual({ profile: "atum.app-launch-session/1", authorized: true });
    expect(response.headers.get("cache-control")).toBe("private, no-store");
    expect(state.args).toEqual({ target_app_id: appId, target_launch_id: launchId });
    expect(state.scope).toBe("launch.redeem");
  });
  it.each([null, { source: "legacy" }, { source: "directional" }])("refuses credentials without launch database authority: %s", async app => {
    state.app = app; expect((await POST(request())).status).toBe(401); expect(state.args).toBeNull();
  });
  it("rejects caller-supplied app/user identities", async () => {
    expect((await POST(request({ profile: "atum.app-launch-session/1", launch_id: launchId, app_id: appId }))).status).toBe(400);
    expect(state.args).toBeNull();
  });
  it("preserves a revoked decision without turning outages into permission", async () => {
    state.data = false; expect(await (await POST(request())).json()).toEqual({ profile: "atum.app-launch-session/1", authorized: false });
    state.data = null; expect((await POST(request())).status).toBe(503);
    state.data = true; state.error = { message: "database unavailable" }; expect((await POST(request())).status).toBe(503);
  });
});
