import { describe, expect, it, vi } from "vitest";

const actions = vi.hoisted(() => ({
  delivery: vi.fn(async () => new Response("delivery")),
  endpoint: vi.fn(async () => new Response("endpoint")),
  health: vi.fn(async () => new Response("health")),
  tokens: vi.fn(async () => new Response("tokens")),
}));
vi.mock("@/lib/bot-api/handlers", () => ({
  handleAdminDeliveryAction: actions.delivery,
  handleAdminEndpointAction: actions.endpoint,
  handleAdminHealth: actions.health,
  handleAdminTokens: actions.tokens,
}));

import { POST as drop } from "./deliveries/drop/route";
import { POST as replay } from "./deliveries/replay/route";
import { POST as pause } from "./endpoint/pause/route";
import { POST as resume } from "./endpoint/resume/route";
import { GET as health } from "./health/route";
import { DELETE as revokeToken, PATCH as rotateToken, POST as issueToken } from "./tokens/route";

describe("Bot API operator routes", () => {
  it.each([
    [pause, "pause", actions.endpoint],
    [resume, "resume", actions.endpoint],
    [drop, "drop", actions.delivery],
    [replay, "replay", actions.delivery],
  ] as const)("forwards the operator action", async (route, action, handler) => {
    const request = new Request("https://api.atumplatform.com/internal", { method: "POST" });
    const response = await route(request);
    expect(await response.text()).toBe(handler === actions.endpoint ? "endpoint" : "delivery");
    expect(handler).toHaveBeenLastCalledWith(request, action);
  });

  it.each([
    [issueToken, "POST"],
    [rotateToken, "PATCH"],
    [revokeToken, "DELETE"],
  ] as const)("forwards the token mutation", async (route, method) => {
    const request = new Request("https://api.atumplatform.com/internal", { method });
    expect(await (await route(request)).text()).toBe("tokens");
    expect(actions.tokens).toHaveBeenLastCalledWith(request);
  });

  it("forwards the health read", async () => {
    const request = new Request("https://api.atumplatform.com/internal");
    expect(await (await health(request)).text()).toBe("health");
    expect(actions.health).toHaveBeenCalledWith(request);
  });
});
