// @vitest-environment node
import { afterEach, expect, it, vi } from "vitest";

const state = vi.hoisted(() => ({ handle: vi.fn() }));
vi.mock("server-only", () => ({}));
vi.mock("@/lib/matrix-domain-server", () => ({ handleMatrixDomain: state.handle }));

import { matrixV1RouteModule } from "@/lib/matrix-v1-test-helper";
const chat = matrixV1RouteModule("pets/chat");
const history = matrixV1RouteModule("pets/chat/history");

afterEach(() => { vi.clearAllMocks(); });

it("the companion chat routes are the two POST pets actions", async () => {
  state.handle.mockResolvedValue(new Response("{}", { status: 200 }));
  const request = new Request("https://api.example/api/matrix/v1/pets/chat", {
    method: "POST", headers: { authorization: "Bearer test-only" },
  });
  await chat.POST(request);
  await history.POST(request);
  expect(state.handle.mock.calls).toEqual([
    [request, { kind: "pets", action: "chat" }],
    [request, { kind: "pets", action: "chat_history" }],
  ]);
  for (const route of [chat, history]) {
    expect(Object.keys(route).filter(name => /^[A-Z]+$/.test(name))).toEqual(["POST"]);
    expect(route.dynamic).toBe("force-dynamic");
    expect(route.runtime).toBe("nodejs");
  }
});
