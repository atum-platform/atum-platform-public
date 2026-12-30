// @vitest-environment node
import { afterEach, expect, it, vi } from "vitest";

const state = vi.hoisted(() => ({ handle: vi.fn() }));
vi.mock("@/lib/matrix-domain-server", () => ({ handleMatrixDomain: state.handle }));

import * as publications from "./route";

afterEach(() => { vi.clearAllMocks(); });

it("routes the signed agent-home publication action through the Matrix domain handler", async () => {
  state.handle.mockResolvedValue(new Response("{}", { status: 200 }));
  const assistantId = "11111111-1111-4111-8111-111111111111";
  const request = new Request(`https://api.example/api/matrix/v1/agents/${assistantId}/home/publications`, {
    method: "POST",
    headers: { "Atum-Agent-Home-Wire": "2.3" },
  });
  await publications.POST(request, { params: Promise.resolve({ assistantId }) });
  expect(state.handle).toHaveBeenCalledWith(request, {
    kind: "agent", id: assistantId, action: "home-publications",
  });
  expect(Object.keys(publications).filter(name => /^[A-Z]+$/.test(name))).toEqual(["POST"]);
  expect(publications.dynamic).toBe("force-dynamic");
  expect(publications.runtime).toBe("nodejs");
});
