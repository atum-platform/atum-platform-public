import { beforeEach, describe, expect, it, vi } from "vitest";
import { GET as snapshot } from "./route";
import { GET as people } from "../people/route";
import { GET as activity } from "../activity/route";

const state = vi.hoisted(() => ({ admit: vi.fn(), client: vi.fn(), rpc: vi.fn() }));
vi.mock("@/lib/admin-gate", () => ({ admittedAdmin: state.admit }));
vi.mock("@/lib/supabase/service", () => ({ createServiceRoleClient: state.client }));
vi.mock("@/lib/admin-mas-auth", () => ({ adminMasReader: () => null }));

const request = (path: string) => new Request(`https://owner.test/admin/mission-control/api/${path}`);
const sections = { snapshot, people, activity };

beforeEach(() => {
  vi.clearAllMocks();
  state.admit.mockResolvedValue({ label: "Owner" });
  state.client.mockReturnValue({ schema: () => ({ rpc: state.rpc }) });
  state.rpc.mockResolvedValue({ data: null, error: "private diagnostics" });
});

describe("Mission Control polling routes", () => {
  for (const [path, route] of Object.entries(sections)) {
    it(`denies ${path} before obtaining a service client`, async () => {
      state.admit.mockResolvedValue(null);
      const response = await route(request(path));
      expect(response.status).toBe(404);
      expect(response.headers.get("cache-control")).toBe("private, no-store");
      expect(await response.text()).toBe("");
      expect(state.client).not.toHaveBeenCalled();
    });
  }

  it("marks a partial snapshot and returns an explicit 503 for a standalone failed read", async () => {
    const response = await snapshot(request("snapshot"));
    expect(response.status).toBe(200);
    const body = await response.json();
    expect(body.partial).toEqual(["counts", "people", "incidents", "activity", "releases"]);
    expect(body.freshness.activity).toMatchObject({ asOf: null, status: "unavailable" });
    expect((await people(request("people"))).status).toBe(503);
    expect((await activity(request("activity"))).status).toBe(503);
  });

  it("returns the bare activity array and bounds the limit", async () => {
    const data = [{ id: "signup:test", kind: "signed_up" }];
    state.rpc.mockResolvedValue({ data, error: null });
    const response = await activity(request("activity?since=2026-11-30T00:00:00Z&limit=75"));
    expect(await response.json()).toEqual(data);
    expect(state.rpc).toHaveBeenCalledWith("admin_mc_activity", { p_since: "2026-11-30T00:00:00.000Z", p_limit: 50 });
    expect((await activity(request("activity?since=invalid"))).status).toBe(400);
  });
});
