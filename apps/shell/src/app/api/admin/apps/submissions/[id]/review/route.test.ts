// @vitest-environment node
import { describe, expect, it, vi } from "vitest";

const state = vi.hoisted(() => ({ calls: [] as unknown[][] }));

vi.mock("server-only", () => ({}));
vi.mock("@/lib/supabase/server", () => ({ createClient: async () => ({ marker: "session" }) }));
vi.mock("@/lib/supabase/service", () => ({ createServiceRoleClient: () => ({ marker: "service" }) }));
vi.mock("@/lib/app-submissions/admin", () => ({
  adminReviewSubmission: async (...args: unknown[]) => {
    state.calls.push(args);
    return new Response(null, { status: 204 });
  },
}));

import * as route from "./route";

describe("POST /api/admin/apps/submissions/{id}/review", () => {
  it("decides with the verified session client, never a body actor", async () => {
    const request = new Request("https://atum.test/x", { method: "POST" });
    expect((await route.POST(request, { params: Promise.resolve({ id: "s1" }) })).status).toBe(204);
    expect(state.calls[0]).toEqual([request, "s1", { auth: { marker: "session" }, service: { marker: "service" } }]);
    expect(Object.keys(route).sort()).toEqual(["POST", "dynamic", "runtime"]);
  });
});
