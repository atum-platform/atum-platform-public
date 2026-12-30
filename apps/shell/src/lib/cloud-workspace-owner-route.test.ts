import { test } from "node:test";
import assert from "node:assert/strict";
import { cloudWorkspaces } from "./cloud-workspace-input.ts";
import { matrixCloudDomain } from "./matrix-cloud-domain.ts";

const owner = { principal: "17800000-0000-4000-8000-000000000001", issuer: "https://realm.test/", subject: "OWNER" };
const agent = "17800000-0000-4000-8000-000000000002";
const grant = { grantId: "17800000-0000-4000-8000-000000000003", agentPrincipal: agent, label: "/Agents/Cedar", createdAt: 1 };
const request = (input: unknown) => new Request("https://api.test/api/matrix/v1/cloud/workspaces", { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(input) });
test("the owner workspace route reaches the grant capability with only the resolved owner", async () => {
  const calls: unknown[] = [];
  const rpc = async (name: string, args: Record<string, unknown>) => { calls.push([name, args]); return grant; };
  const route = matrixCloudDomain(rpc, { enabled: () => true, ownerAllowed: p => p === owner.principal, workspaces: cloudWorkspaces(rpc) });
  const response = await route(owner, request({ agentPrincipal: agent }), "cloud-workspaces");
  assert.equal(response.status, 200); assert.deepEqual(await response.json(), grant);
  assert.deepEqual(calls, [["cloud_workspace_grant_request", { p_owner: owner.principal, p_input: { agentPrincipal: agent } }]]);
  calls.length = 0;
  assert.equal((await route(owner, request({ agentPrincipal: agent, ownerPrincipal: owner.principal }), "cloud-workspaces")).status, 400);
  assert.deepEqual(calls, []);
});
test("workspace admission fails closed for an unlisted owner or malformed authority answer", async () => {
  let calls = 0; const rpc = async () => { calls++; return { ...grant, token: "unexpected" }; };
  const route = matrixCloudDomain(rpc, { enabled: () => true, ownerAllowed: p => p === owner.principal, workspaces: cloudWorkspaces(rpc) });
  assert.equal((await route({ ...owner, principal: agent }, request({ agentPrincipal: agent }), "cloud-workspaces")).status, 503);
  assert.equal(calls, 0);
  assert.equal((await route(owner, request({ agentPrincipal: agent }), "cloud-workspaces")).status, 503);
});
