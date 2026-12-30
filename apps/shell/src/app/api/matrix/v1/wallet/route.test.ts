// @vitest-environment node
import { afterEach, expect, it, vi } from "vitest";
const state = vi.hoisted(() => ({ handle: vi.fn() }));
vi.mock("@/lib/matrix-domain-server", () => ({ handleMatrixDomain: state.handle }));
import { matrixV1RouteModule } from "@/lib/matrix-v1-test-helper";
const wallet = matrixV1RouteModule("wallet");
const history = matrixV1RouteModule("wallet/history");
afterEach(() => { vi.clearAllMocks(); });

it("the wallet and its history are GET-only Matrix domain resources", async () => {
  state.handle.mockResolvedValue(new Response("{}", { status: 200 }));
  const request = new Request("https://api.example/api/matrix/v1/wallet", { headers: { authorization: "Bearer test-only" } });
  await wallet.GET(request);
  await history.GET(request);
  expect(state.handle.mock.calls).toEqual([[request, "wallet"], [request, "wallet-history"]]);
  for (const route of [wallet, history]) {
    expect(Object.keys(route).filter(name => /^[A-Z]+$/.test(name))).toEqual(["GET"]);
    expect(route.dynamic).toBe("force-dynamic");
    expect(route.runtime).toBe("nodejs");
  }
});
