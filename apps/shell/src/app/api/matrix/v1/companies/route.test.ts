// @vitest-environment node
import { afterEach, expect, it, vi } from "vitest";

const state = vi.hoisted(() => ({ handle: vi.fn() }));
vi.mock("@/lib/matrix-domain-server", () => ({ handleMatrixDomain: state.handle }));

import { matrixV1RouteModule } from "@/lib/matrix-v1-test-helper";
const companies = matrixV1RouteModule("companies");
const companyInvitations = matrixV1RouteModule("company-invitations");
const company = matrixV1RouteModule("companies/[companyId]");
const theme = matrixV1RouteModule("companies/[companyId]/theme");
const action = matrixV1RouteModule("companies/[companyId]/[action]");
const wallet = matrixV1RouteModule("companies/[companyId]/wallet");
const walletPacks = matrixV1RouteModule("companies/[companyId]/wallet/packs");
const walletOrders = matrixV1RouteModule("companies/[companyId]/wallet/orders");
const walletOrder = matrixV1RouteModule("companies/[companyId]/wallet/orders/[orderId]");
const walletFund = matrixV1RouteModule("companies/[companyId]/wallet/fund");
const channels = matrixV1RouteModule("companies/[companyId]/channels");
const channel = matrixV1RouteModule("companies/[companyId]/channels/[channelId]");
const channelAction = matrixV1RouteModule("companies/[companyId]/channels/[channelId]/[action]");
import * as projectSources from "./[companyId]/projects/[projectId]/sources/route";
const projectReader = matrixV1RouteModule("companies/[companyId]/projects/[projectId]/reader");

const companyId = "16100000-0000-4000-8000-0000000000b1";
const channelId = "16100000-0000-4000-8000-0000000000b2";
const orderId = "16100000-0000-4000-8000-0000000000b3";
afterEach(() => { vi.clearAllMocks(); });

it("routes the closed company command set through the Matrix domain handler", async () => {
  state.handle.mockResolvedValue(new Response("{}", { status: 200 }));
  const request = new Request("https://api.example/api/matrix/v1/companies", { headers: { authorization: "Bearer test" } });
  await companies.GET(request);
  await companies.POST(request);
  await company.GET(request, { params: Promise.resolve({ companyId }) });
  await action.POST(request, { params: Promise.resolve({ companyId, action: "project-member" }) });
  await channels.GET(request, { params: Promise.resolve({ companyId }) });
  await channels.POST(request, { params: Promise.resolve({ companyId }) });
  await channel.GET(request, { params: Promise.resolve({ companyId, channelId }) });
  await channelAction.POST(request, { params: Promise.resolve({ companyId, channelId, action: "archive" }) });
  await projectSources.GET(request, { params: Promise.resolve({ companyId, projectId: channelId }) });
  await projectSources.POST(request, { params: Promise.resolve({ companyId, projectId: channelId }) });
  await projectReader.GET(request, { params: Promise.resolve({ companyId, projectId: channelId }) });
  expect(state.handle.mock.calls).toEqual([
    [request, { kind: "company", action: "list" }],
    [request, { kind: "company", action: "create" }],
    [request, { kind: "company", action: "read", id: companyId }],
    [request, { kind: "company", action: "project-member", id: companyId }],
    [request, { kind: "company", action: "list-channels", id: companyId }],
    [request, { kind: "company", action: "create-channel", id: companyId }],
    [request, { kind: "company", action: "read-channel", id: companyId, channelId }],
    [request, { kind: "company", action: "archive-channel", id: companyId, channelId }],
    [request, { kind: "company", action: "project-sources", id: companyId, projectId: channelId }],
    [request, { kind: "company", action: "project-sources", id: companyId, projectId: channelId }],
    [request, { kind: "company", action: "project-reader", id: companyId, projectId: channelId }],
  ]);
  for (const route of [companies, company, action, channels, channel, channelAction, projectSources, projectReader]) {
    expect(route.dynamic).toBe("force-dynamic");
    expect(route.runtime).toBe("nodejs");
  }
});

it("routes authenticated workspace theme reads and writes through Matrix", async () => {
  for (const method of ["GET", "PUT"] as const) {
    const request = new Request(`https://api.example/api/matrix/v1/companies/${companyId}/theme`, { method });
    await theme[method](request, { params: Promise.resolve({ companyId }) });
    expect(state.handle).toHaveBeenCalledWith(request, { kind: "company", action: "workspace-theme", id: companyId });
  }
});

it("routes set-avatar only on company-workspace 1.7", async () => {
  state.handle.mockResolvedValue(new Response("{}", { status: 200 }));
  const old = new Request(`https://api.example/api/matrix/v1/companies/${companyId}/set-avatar`, {
    method: "POST", headers: { "Atum-Company-Wire": "1.6" },
  });
  expect((await action.POST(old, { params: Promise.resolve({ companyId, action: "set-avatar" }) })).status).toBe(404);
  expect(state.handle).not.toHaveBeenCalled();

  const request = new Request(`https://api.example/api/matrix/v1/companies/${companyId}/set-avatar`, {
    method: "POST", headers: { "Atum-Company-Wire": "1.7" },
  });
  await action.POST(request, { params: Promise.resolve({ companyId, action: "set-avatar" }) });
  expect(state.handle).toHaveBeenCalledWith(request,
    { kind: "company", action: "set-avatar", id: companyId });
});

it("keeps the channel lifecycle vocabulary closed", async () => {
  const request = new Request(`https://api.example/api/matrix/v1/companies/${companyId}/channels/${channelId}/anything`);
  const result = await channelAction.POST(request, {
    params: Promise.resolve({ companyId, channelId, action: "anything" }),
  });
  expect(result.status).toBe(404);
  expect(await result.json()).toEqual({ error: "matrix_404" });
  expect(state.handle).not.toHaveBeenCalled();
});

it("routes only the 1.6 caller-scoped invitation directory", async () => {
  state.handle.mockResolvedValue(new Response("{}", { status: 200 }));
  const old = await companyInvitations.GET(new Request(
    "https://api.example/api/matrix/v1/company-invitations",
    { headers: { "Atum-Company-Wire": "1.5" } },
  ));
  expect(old.status).toBe(404);
  expect(old.headers.get("Vary")).toBe("Atum-Company-Wire");
  expect(state.handle).not.toHaveBeenCalled();

  const request = new Request("https://api.example/api/matrix/v1/company-invitations",
    { headers: { "Atum-Company-Wire": "1.6" } });
  await companyInvitations.GET(request);
  expect(state.handle).toHaveBeenCalledWith(request,
    { kind: "company", action: "invitation-self-directory" });
  expect(companyInvitations.dynamic).toBe("force-dynamic");
  expect(companyInvitations.runtime).toBe("nodejs");
});

it("does not expose unrecognized nested operations", async () => {
  const result = await action.POST(new Request("https://api.example/api/matrix/v1/companies/x/anything"), {
    params: Promise.resolve({ companyId, action: "anything" }),
  });
  expect(result.status).toBe(404);
  expect(await result.json()).toEqual({ error: "matrix_404" });
  expect(state.handle).not.toHaveBeenCalled();
});

it("routes the company balance and spending consent without exposing financial service operations", async () => {
  state.handle.mockResolvedValue(new Response("{}", { status: 200 }));
  const request = new Request(`https://api.example/api/matrix/v1/companies/${companyId}/wallet`);
  await wallet.GET(request, { params: Promise.resolve({ companyId }) });
  await action.POST(request, { params: Promise.resolve({ companyId, action: "funding" }) });
  expect(state.handle.mock.calls).toEqual([
    [request, { kind: "company", action: "wallet", id: companyId }],
    [request, { kind: "company", action: "funding", id: companyId }],
  ]);
  state.handle.mockClear();
  for (const blocked of ["credit", "reserve", "check", "settle"]) {
    expect((await action.POST(request, { params: Promise.resolve({ companyId, action: blocked }) })).status).toBe(404);
  }
  expect((await action.POST(request, { params: Promise.resolve({ companyId, action: "wallet" }) })).status).toBe(405);
  expect(state.handle).not.toHaveBeenCalled();
});

it("negotiates the frozen company-funding/2 wallet, pack and owner-order routes", async () => {
  state.handle.mockResolvedValue(new Response("{}", { status: 200 }));
  const request = new Request(`https://api.example/api/matrix/v1/companies/${companyId}/wallet`, {
    headers: { "X-Atum-Company-Funding": "2", "content-type": "application/json" },
    method: "POST",
    body: JSON.stringify({ schemaVersion: 2, requestId: orderId, packId: "protons-100k" }),
  });
  await wallet.GET(new Request(request.url, { headers: request.headers }), { params: Promise.resolve({ companyId }) });
  await walletPacks.GET(new Request(`${request.url}/packs`, { headers: request.headers }), { params: Promise.resolve({ companyId }) });
  await walletOrders.POST(new Request(`${request.url}/orders`, {
    method: "POST", headers: request.headers, body: await request.text(),
  }), { params: Promise.resolve({ companyId }) });
  await walletOrder.GET(new Request(`${request.url}/orders/${orderId}`, { headers: request.headers }), {
    params: Promise.resolve({ companyId, orderId }),
  });
  await walletFund.POST(new Request(`${request.url}/fund`, {
    method: "POST", headers: request.headers, body: JSON.stringify({ schemaVersion: 2, requestId: orderId, protons: 40 }),
  }), { params: Promise.resolve({ companyId }) });
  expect(state.handle.mock.calls).toEqual([
    [expect.any(Request), { kind: "company", action: "wallet-v2", id: companyId }],
    [expect.any(Request), { kind: "company", action: "wallet-packs-v2", id: companyId }],
    [expect.any(Request), { kind: "company", action: "wallet-order-create-v2", id: companyId }],
    [expect.any(Request), { kind: "company", action: "wallet-order-v2", id: companyId, orderId }],
    [expect.any(Request), { kind: "company", action: "wallet-fund-v2", id: companyId }],
  ]);
  for (const route of [walletPacks, walletOrders, walletOrder, walletFund]) {
    expect(route.dynamic).toBe("force-dynamic");
    expect(route.runtime).toBe("nodejs");
  }
});

it("hides funding-v2 paths before authentication when wire negotiation is absent or wrong", async () => {
  for (const request of [
    new Request(`https://api.example/api/matrix/v1/companies/${companyId}/wallet/packs`),
    new Request(`https://api.example/api/matrix/v1/companies/${companyId}/wallet/orders`, {
      headers: { "X-Atum-Company-Funding": "1" },
    }),
    new Request(`https://api.example/api/matrix/v1/companies/${companyId}/wallet/fund`, { method: "POST" }),
  ]) {
    const result = request.url.endsWith("packs")
      ? await walletPacks.GET(request, { params: Promise.resolve({ companyId }) })
      : request.url.endsWith("fund")
        ? await walletFund.POST(request, { params: Promise.resolve({ companyId }) })
        : await walletOrders.POST(request, { params: Promise.resolve({ companyId }) });
    expect(result.status).toBe(404);
    expect(result.headers.get("Vary")).toBe("X-Atum-Company-Funding");
  }
  expect(state.handle).not.toHaveBeenCalled();
});
