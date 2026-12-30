// @vitest-environment node
import { describe, expect, it, vi } from "vitest";

const state = vi.hoisted(() => ({ calls: [] as unknown[][] }));

vi.mock("server-only", () => ({}));
vi.mock("@/lib/supabase/service", () => ({ createServiceRoleClient: () => ({ marker: "service" }) }));
vi.mock("@/lib/app-submissions/developer", () => ({
  uploadSubmissionFile: async (...args: unknown[]) => {
    state.calls.push(args);
    return new Response(null, { status: 204 });
  },
}));

import * as route from "./route";

describe("PUT /api/apps/v1/submissions/{id}/files/{sha256}", () => {
  it("passes both path parameters and the service client, on the Node runtime", async () => {
    const request = new Request("https://atum.test/api/apps/v1/submissions/a/files/b", { method: "PUT", body: "x" });
    const response = await route.PUT(request, { params: Promise.resolve({ id: "a", sha256: "b" }) });
    expect(response.status).toBe(204);
    expect(state.calls[0]).toEqual([request, "a", "b", { service: { marker: "service" } }]);
    expect(route.runtime).toBe("nodejs");
    expect(route.dynamic).toBe("force-dynamic");
    expect(Object.keys(route).sort()).toEqual(["PUT", "dynamic", "runtime"]);
  });
});
