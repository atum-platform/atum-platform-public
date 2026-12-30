// @vitest-environment node
import { expect, it, vi } from "vitest";
vi.mock("server-only", () => ({}));

import { matrixCompanyWorkspace } from "../matrix-company-workspace";

const companyId = "16700000-0000-4000-8000-000000000001";
const owner = { issuer: "https://mas.invalid/", subject: "ceo", principal: "16700000-0000-4000-8000-000000000003" };

it("keeps every wallet-v2 path inside the company workspace switch", async () => {
  let calls = 0;
  const workspace = matrixCompanyWorkspace(async () => { calls += 1; return null; }, false, true,
    undefined, undefined, undefined, undefined, undefined, {
      enabled: () => true,
      options: () => ({ actorPrincipal: owner.principal, rpc: async () => null, checkoutOrigin: null }),
    });
  for (const action of ["wallet-v2", "wallet-packs-v2", "wallet-order-create-v2", "wallet-order-v2",
    "wallet-fund-v2"] as const) {
    const request = new Request(`https://api.invalid/companies/${companyId}/wallet`, {
      method: action === "wallet-v2" || action === "wallet-order-v2" ? "GET" : "POST",
      headers: { "X-Atum-Company-Funding": "2", ...(action === "wallet-order-create-v2" || action === "wallet-fund-v2"
        ? { "content-type": "application/json" } : {}) },
      ...(action === "wallet-order-create-v2" || action === "wallet-fund-v2" ? { body: "{}" } : {}),
    });
    const response = await workspace(owner, request, action === "wallet-order-v2"
      ? { kind: "company", action, id: companyId, orderId: "16700000-0000-4000-8000-000000000004" }
      : { kind: "company", action, id: companyId });
    expect(response.status, action).toBe(503);
  }
  expect(calls).toBe(0);
});
