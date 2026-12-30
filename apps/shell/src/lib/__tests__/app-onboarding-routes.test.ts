// @vitest-environment node
import { expect, it, vi } from "vitest";

const state = vi.hoisted(() => ({ handle: vi.fn(async () => new Response("{}", { status: 200 })) }));
vi.mock("@/lib/matrix-domain-server", () => ({ handleMatrixDomain: state.handle }));

import { matrixV1RouteModule } from "@/lib/matrix-v1-test-helper";
const bot = matrixV1RouteModule("apps/[slug]/bot");
const start = matrixV1RouteModule("apps/[slug]/bot/start");
const consent = matrixV1RouteModule("apps/[slug]/bot/consent");
const intake = matrixV1RouteModule("apps/[slug]/bot/intake");
const connect = matrixV1RouteModule("apps/[slug]/connect");
import * as confirm from "@/app/api/matrix/v1/apps/[slug]/connect/confirm/route";
const connection = matrixV1RouteModule("apps/[slug]/connection");
const launch = matrixV1RouteModule("apps/[slug]/launch");

const context = { params: Promise.resolve({ slug: "moon" }) };

it("the real route modules preserve the frozen iOS onboarding resource map", async () => {
  vi.stubEnv("ATUM_MATRIX_ROOM_VERIFIER_ACCESS_TOKEN", "configured");
  const cases = [
    [bot.GET, "GET", { kind: "app-bot", slug: "moon", action: "status" }],
    [start.POST, "POST", { kind: "app-bot", slug: "acme", action: "start" }],
    [consent.POST, "POST", { kind: "app-bot", slug: "moon", action: "consent" }],
    [consent.DELETE, "DELETE", { kind: "app-bot", slug: "moon", action: "consent" }],
    [intake.GET, "GET", { kind: "app-bot", slug: "moon", action: "intake" }],
    [intake.POST, "POST", { kind: "app-bot", slug: "moon", action: "intake" }],
    [connection.GET, "GET", { kind: "app", slug: "moon", action: "connection" }],
    [connect.POST, "POST", { kind: "app", slug: "moon", action: "connect" }],
    [confirm.POST, "POST", { kind: "app", slug: "moon", action: "confirm" }],
    [launch.POST, "POST", { kind: "app", slug: "moon", action: "launch" }],
  ] as const;

  for (const [handler, method, resource] of cases) {
    state.handle.mockClear();
    const routeContext = resource.slug === "acme" ? { params: Promise.resolve({ slug: "acme" }) } : context;
    const request = new Request(`https://api.atum.test/api/matrix/v1/apps/${resource.slug}/${resource.action}`, { method });
    expect((await handler(request, routeContext)).status).toBe(200);
    expect(state.handle).toHaveBeenCalledWith(request, resource);
  }
  vi.unstubAllEnvs();
});

it("start chat answers as an absent route until the room verifier is provisioned", async () => {
  vi.stubEnv("ATUM_MATRIX_ROOM_VERIFIER_ACCESS_TOKEN", "");
  state.handle.mockClear();
  const request = new Request("https://api.atum.test/api/matrix/v1/apps/acme/bot/start", { method: "POST", headers: { authorization: "Bearer test" } });
  const response = await start.POST(request, { params: Promise.resolve({ slug: "acme" }) });
  expect(response.status).toBe(404);
  expect(await response.json()).toEqual({ error: "matrix_404", details: { reason: "not_found" } });
  expect(state.handle).not.toHaveBeenCalled();
  vi.unstubAllEnvs();
});
