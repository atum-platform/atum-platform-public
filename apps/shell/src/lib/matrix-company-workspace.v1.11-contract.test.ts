import assert from "node:assert/strict";
import { test } from "node:test";
import { matrixRpcError } from "./matrix-authority.ts";
import { matrixCompanyWorkspace, type MatrixCompanyResource } from "./matrix-company-workspace.ts";

const actor = {
  issuer: "https://mas.example/",
  subject: "owner",
  principal: "11100000-0000-4000-8000-0000000000a1",
};
const companyId = "11100000-0000-4000-8000-000000000001";
const requestId = "11100000-0000-4000-8000-000000000002";
const resource: MatrixCompanyResource = { kind: "company", action: "leave", id: companyId };
const request = (wire: "1.1" | "1.11") => new Request(
  `https://api.example/api/matrix/v1/companies/${companyId}/leave`, {
    method: "POST",
    headers: {
      authorization: "Bearer test",
      "content-type": "application/json",
      "Atum-Company-Wire": wire,
    },
    body: JSON.stringify({ requestId }),
  });

function refusingWorkspace() {
  const calls: string[] = [];
  const workspace = matrixCompanyWorkspace(async name => {
    calls.push(name);
    throw matrixRpcError({ code: "PT409", message: "company_wallet_not_empty" });
  }, true);
  return { calls, workspace };
}

test("1.11 carries the funded-wallet leave refusal by name", async () => {
  const { calls, workspace } = refusingWorkspace();
  const response = await workspace(actor, request("1.11"), resource);
  assert.equal(response.status, 409);
  assert.deepEqual(await response.json(), {
    error: "matrix_409",
    details: { reason: "company_wallet_not_empty" },
  });
  assert.equal(response.headers.get("Vary"), "Atum-Company-Wire");
  assert.deepEqual(calls, ["company_workspace_command_v11"]);
});

test("the frozen 1.1 leave wire keeps its prior plain conflict body", async () => {
  const { workspace } = refusingWorkspace();
  const response = await workspace(actor, request("1.1"), resource);
  assert.equal(response.status, 409);
  assert.deepEqual(await response.json(), { error: "matrix_409" });
});

test("1.11 is refused on non-leave company routes before any RPC", async () => {
  const calls: string[] = [];
  const workspace = matrixCompanyWorkspace(async name => {
    calls.push(name);
    return null;
  }, true);
  const response = await workspace(actor, new Request(
    `https://api.example/api/matrix/v1/companies/${companyId}`, {
      headers: { authorization: "Bearer test", "Atum-Company-Wire": "1.11" },
    }), { kind: "company", action: "read", id: companyId });
  assert.equal(response.status, 400);
  assert.deepEqual(await response.json(), { error: "matrix_400" });
  assert.deepEqual(calls, []);
});
