// @vitest-environment node
import { afterEach, expect, it, vi } from "vitest";
const state = vi.hoisted(() => ({ handle: vi.fn() }));
vi.mock("@/lib/matrix-domain-server", () => ({ handleMatrixBrowserDomain: state.handle }));
import * as me from "./route";
import * as assistant from "../assistant/route";
import * as agents from "../agents/route";
import * as wallet from "../wallet/route";
import * as history from "../wallet/history/route";
afterEach(() => vi.clearAllMocks());
it("every browser route sends ordinary and unsupported verbs plus explicit OPTIONS to the bounded policy", async () => {
  state.handle.mockResolvedValue(new Response("{}"));
  for (const [route, resource] of [[me, "me"], [assistant, "assistant"], [agents, "agents"], [wallet, "wallet"], [history, "wallet-history"]] as const) {
    for (const method of ["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS"] as const) {
      const request = new Request("https://api.example/api/matrix/web/v1/me", { method, headers: { origin: "https://web.atum.test" } });
      await route[method](request); expect(state.handle).toHaveBeenLastCalledWith(request, resource);
    }
    expect(route.dynamic).toBe("force-dynamic"); expect(route.runtime).toBe("nodejs");
  }
});
