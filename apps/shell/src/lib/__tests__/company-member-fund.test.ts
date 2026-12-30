import assert from "node:assert/strict";
import { test, vi } from "vitest";

vi.mock("server-only", () => ({}));

import { domainRpcError } from "../domain-rpc-error.ts";
import { MatrixAuthorityError, type Rpc } from "../matrix-authority.ts";
import { companyAIFundingHandlers, companyAIFundingRoute } from "../company-ai-funding.ts";

const actor = "76000000-0000-4000-8000-000000000099";
const companyId = "76000000-0000-4000-8000-000000000001";
const requestId = "76000000-0000-4000-8000-0000000000f1";
const wallet = {
  schemaVersion: 2 as const,
  companyId,
  unit: "micro_proton" as const,
  balances: { paid: 10_000_000, earned: 0, promo: 30_000_000, held: 0, available: 40_000_000 },
  checkoutOpen: true,
  canTopUp: true,
  aiEnabled: true,
  policyRevision: 1,
};
const transfer = {
  schemaVersion: 2 as const,
  companyId,
  requestId,
  protons: 40,
  amountMicroProtons: 40_000_000,
  fromPromoMicroProtons: 30_000_000,
  fromPaidMicroProtons: 10_000_000,
  wallet,
};
const body = { schemaVersion: 2, requestId, protons: 40 };

/** The RPC as the Shell's PostgREST adapter throws it: through the real error mapping. */
function sqlRefusing(message: string, code = "P0001"): Rpc {
  return async (name) => {
    throw domainRpcError(name, { code, message, details: null });
  };
}
function fundRequest(payload: unknown, headers: Record<string, string> = {}) {
  return new Request(`https://api.test/companies/${companyId}/wallet/fund`, {
    method: "POST",
    headers: { "content-type": "application/json", "X-Atum-Company-Funding": "2", ...headers },
    body: typeof payload === "string" ? payload : JSON.stringify(payload),
  });
}
const route = (rpc: Rpc, request = fundRequest(body)) =>
  companyAIFundingRoute(request, { action: "fund", companyId }, () =>
    companyAIFundingHandlers({ actorPrincipal: actor, checkoutOrigin: null, topUpAdapter: null, rpc }));

test("the transfer sends only the MAS actor, the path company and the parsed body to SQL", async () => {
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const handlers = companyAIFundingHandlers({
    actorPrincipal: actor, checkoutOrigin: null, topUpAdapter: null,
    rpc: async (name, args) => { calls.push({ name, args }); return transfer; },
  });
  const result = await handlers.fundFromMember(companyId, body as never);
  assert.deepEqual(calls, [{
    name: "company_wallet_fund_from_member",
    args: { p_actor: actor, p_company: companyId, p_input: body },
  }]);
  assert.deepEqual(result, { ...transfer, wallet: { ...wallet, checkoutOpen: false, canTopUp: false } },
    "the embedded wallet is provider-gated like GET /wallet");
});

test("a malformed body is refused before SQL is called", async () => {
  let called = false;
  const handlers = companyAIFundingHandlers({
    actorPrincipal: actor, checkoutOrigin: null, topUpAdapter: null,
    rpc: async () => { called = true; return transfer; },
  });
  for (const input of [
    { ...body, protons: 0 }, { ...body, protons: 1.5 }, { ...body, protons: 1_000_001 },
    { ...body, from: "paid" }, { ...body, companyId }, { schemaVersion: 2, protons: 40 },
  ]) {
    await assert.rejects(handlers.fundFromMember(companyId, input as never),
      (error: unknown) => error instanceof MatrixAuthorityError && error.status === 400, JSON.stringify(input));
  }
  await assert.rejects(handlers.fundFromMember("not-a-uuid", body as never),
    (error: unknown) => error instanceof MatrixAuthorityError && error.status === 400);
  assert.equal(called, false);
});

test("an answer for another company, request or amount is treated as a store failure", async () => {
  for (const wrong of [
    { ...transfer, companyId: requestId, wallet: { ...wallet, companyId: requestId } },
    { ...transfer, requestId: companyId },
    { ...transfer, protons: 41, amountMicroProtons: 41_000_000, fromPaidMicroProtons: 11_000_000 },
    { ...transfer, fromPaidMicroProtons: 11_000_000 },
  ]) {
    const response = await route(async () => wrong);
    assert.equal(response.status, 503, JSON.stringify(wrong));
    assert.deepEqual(await response.json(), { schemaVersion: 2, error: { code: "unavailable" } });
  }
});

test("POST /wallet/fund answers 200 with the transfer", async () => {
  const response = await route(async () => transfer);
  assert.equal(response.status, 200);
  assert.equal(response.headers.get("Cache-Control"), "no-store");
  assert.equal(response.headers.get("Vary"), "X-Atum-Company-Funding");
  assert.deepEqual(await response.json(), { ...transfer, wallet: { ...wallet, checkoutOpen: false, canTopUp: false } });
});

test("SQL refusals become the closed 2.1 error codes", async () => {
  const cases: Array<[string, string, number, unknown]> = [
    ["ledger_insufficient_protons", "P0001", 409, { schemaVersion: 2, error: { code: "insufficient_protons" } }],
    ["matrix_denied", "P0001", 403, { schemaVersion: 2, error: { code: "denied" } }],
    ["matrix_request_conflict", "PT409", 409, { schemaVersion: 2, error: { code: "conflict" } }],
    ["matrix_invalid", "P0001", 400, { error: "matrix_400" }],
    ["canceling statement due to statement timeout", "57014", 503, { schemaVersion: 2, error: { code: "unavailable" } }],
  ];
  for (const [message, code, status, json] of cases) {
    const response = await route(sqlRefusing(message, code));
    assert.equal(response.status, status, message);
    assert.deepEqual(await response.json(), json, message);
  }
});

test("insufficient Protons is named only for the member transfer", () => {
  const fund = domainRpcError("company_wallet_fund_from_member", { code: "P0001", message: "ledger_insufficient_protons" });
  assert.ok(fund instanceof MatrixAuthorityError && fund.status === 409 && fund.reason === "insufficient_protons");
  const other = domainRpcError("company_wallet_v2", { code: "P0001", message: "ledger_insufficient_protons" });
  assert.ok(other instanceof MatrixAuthorityError && other.reason !== "insufficient_protons");
});

test("the route takes only POST, JSON, the negotiated header and no query", async () => {
  const ok = async () => transfer;
  for (const request of [
    new Request(`https://api.test/companies/${companyId}/wallet/fund`, { headers: { "X-Atum-Company-Funding": "2" } }),
    fundRequest(body, { "X-Atum-Company-Funding": "1" }),
    fundRequest(body, { "content-type": "text/plain" }),
    fundRequest("{not json"),
    fundRequest("x".repeat(5000)),
    new Request(`https://api.test/companies/${companyId}/wallet/fund?protons=1`, {
      method: "POST", headers: { "content-type": "application/json", "X-Atum-Company-Funding": "2" },
      body: JSON.stringify(body),
    }),
  ]) {
    const response = await route(ok, request);
    assert.equal(response.status, 400, `${request.method} ${request.url}`);
  }
});
