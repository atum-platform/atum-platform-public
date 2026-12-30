import assert from "node:assert/strict";
import { test } from "node:test";
import { MatrixAuthorityError } from "./matrix-authority.ts";
import { matrixCompanyWorkspace } from "./matrix-company-workspace.ts";

const companyId = "16700000-0000-4000-8000-000000000001";
const requestId = "16700000-0000-4000-8000-000000000002";
const owner = { issuer: "https://mas.invalid/", subject: "ceo", principal: "16700000-0000-4000-8000-000000000003" };
const wallet = { schemaVersion: 1, companyId, unit: "micro_proton", checkoutOpen: false,
  balances: { paid: 10, earned: 2, promo: 3, held: 4, available: 15 },
  funding: { enabled: false, taskLimit: null, revision: 0 } };
const request = (method = "GET", body?: unknown, query = "") => new Request(`https://api.invalid/companies/${companyId}/wallet${query}`, {
  method, ...(body === undefined ? {} : { body: JSON.stringify(body), headers: { "content-type": "application/json" } }),
});
function fixture(value: unknown = wallet, companyEnabled = true, fundingEnabled = true) {
  const calls: { name: string; args: Record<string, unknown> }[] = [];
  return { calls, handle: matrixCompanyWorkspace(async (name, args) => { calls.push({ name, args }); return value; }, companyEnabled, fundingEnabled) };
}

test("company wallet carries the authenticated actor and explicit company, with no personal allowance/history", async () => {
  const f = fixture();
  const response = await f.handle(owner, request(), { kind: "company", action: "wallet", id: companyId });
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), wallet);
  assert.deepEqual(f.calls, [{ name: "company_wallet", args: { p_actor: owner.principal, p_company: companyId } }]);
  assert.equal(response.headers.get("cache-control"), "no-store");
});

test("explicit spending consent accepts only the closed policy intent", async () => {
  const value = { ...wallet, funding: { enabled: true, taskLimit: 50, revision: 1 } };
  const f = fixture(value);
  const response = await f.handle(owner, request("POST", { requestId, enabled: true, taskLimit: 50 }), { kind: "company", action: "funding", id: companyId });
  assert.equal(response.status, 200);
  assert.deepEqual(f.calls, [{ name: "company_funding_configure", args: {
    p_actor: owner.principal, p_company: companyId, p_request: requestId, p_enabled: true, p_task_limit: 50,
  } }]);
});

test("funding is independently off by default and cannot bypass the company gate", async () => {
  let calls = 0;
  const defaultOff = matrixCompanyWorkspace(async () => { calls++; return wallet; }, true);
  assert.equal((await defaultOff(owner, request(), { kind: "company", action: "wallet", id: companyId })).status, 503);
  for (const f of [fixture(wallet, false, true), fixture(wallet, true, false)]) {
    assert.equal((await f.handle(owner, request("POST", { requestId, enabled: true, taskLimit: 1 }), { kind: "company", action: "funding", id: companyId })).status, 503);
    assert.deepEqual(f.calls, []);
  }
  assert.equal(calls, 0);
});

test("funding rejects caller-owned payer, money, identity and malformed policy before RPC", async () => {
  for (const body of [
    { requestId, enabled: true, taskLimit: 50, payer: companyId },
    { requestId, enabled: true, taskLimit: 50, actor: owner.principal },
    { requestId, enabled: true, taskLimit: 50, amount: 500 },
    { requestId, enabled: true, taskLimit: 50, paymentReference: "forged" },
    { requestId, enabled: "true", taskLimit: 50 }, { requestId, enabled: true, taskLimit: 0 },
    { requestId, enabled: true, taskLimit: 1.5 }, { requestId, enabled: true, taskLimit: Number.MAX_SAFE_INTEGER + 1 },
    { requestId: "x", enabled: true, taskLimit: 50 },
  ]) {
    const f = fixture();
    assert.equal((await f.handle(owner, request("POST", body), { kind: "company", action: "funding", id: companyId })).status, 400);
    assert.deepEqual(f.calls, []);
  }
  for (const [req, action, id] of [
    [request("POST", {}), "wallet", companyId], [request(), "funding", companyId],
    [request("GET", undefined, "?payer=x"), "wallet", companyId], [request(), "wallet", "bad"],
  ] as const) {
    const f = fixture();
    assert.equal((await f.handle(owner, req, { kind: "company", action, id })).status, 400);
    assert.deepEqual(f.calls, []);
  }
});

test("invalid balances, leaked operational fields and inconsistent policy are errors, never an empty wallet", async () => {
  for (const value of [null, {}, { ...wallet, companyId: requestId }, { ...wallet, checkoutOpen: true },
    { ...wallet, balances: { ...wallet.balances, available: 0 } },
    { ...wallet, balances: { ...wallet.balances, paid: 1.1 } },
    { ...wallet, privateTurnAt: "2026-10-03" },
    { ...wallet, funding: { enabled: true, taskLimit: null, revision: 0 } },
    { ...wallet, funding: { enabled: true, taskLimit: 1, revision: 0 } },
    { ...wallet, funding: { enabled: true, taskLimit: 0, revision: 1 } },
  ]) {
    const f = fixture(value);
    const response = await f.handle(owner, request(), { kind: "company", action: "wallet", id: companyId });
    assert.equal(response.status, 503);
    assert.deepEqual(await response.json(), { error: "matrix_503" });
  }
});

test("current role denial and provider failure remain redacted failure states", async () => {
  for (const error of [new MatrixAuthorityError(403), new Error("sensitive ledger details")]) {
    const handle = matrixCompanyWorkspace(async () => { throw error; }, true, true);
    const response = await handle(owner, request(), { kind: "company", action: "wallet", id: companyId });
    assert.equal(response.status, error instanceof MatrixAuthorityError ? 403 : 503);
    assert.deepEqual(await response.json(), { error: `matrix_${response.status}` });
  }
});
