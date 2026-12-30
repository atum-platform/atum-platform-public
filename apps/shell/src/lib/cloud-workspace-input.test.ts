import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { CloudAuthorityError } from "./cloud-execution-authority.ts";
import { cloudWorkspaces, workspaceGrantInput, workspaceGrantResult, workspacePath, wsOperationInput } from "./cloud-workspace-input.ts";
import { matrixCloudController } from "./matrix-cloud-controller.ts";
import { matrixCloudDomain } from "./matrix-cloud-domain.ts";
import type { DomainIdentity, MasAuthority } from "./matrix-authority.ts";

// Every request fixture of the frozen pack, through the route's validators.
type Fixture = { file: string; message?: string; expect: "accept" | "reject"; violation?: string; value: Record<string, unknown> };
const root = new URL("../../../../spec/workspace-transactions/v1/", import.meta.url);
const contract = JSON.parse(readFileSync(new URL("contract.json", root), "utf8")) as { fixtures: Omit<Fixture, "value">[] };
const fixtures: Fixture[] = contract.fixtures.filter(f => f.message)
  .map(f => ({ ...f, value: JSON.parse(readFileSync(new URL(f.file, root), "utf8")) as Record<string, unknown> }));
const fixture = (file: string) => structuredClone(fixtures.find(f => f.file.endsWith(file))!.value);
const refused = (run: () => unknown, status: number) => assert.throws(run, (error: unknown) => error instanceof CloudAuthorityError && error.status === status);

test("every workspace request fixture is accepted or refused exactly as the pack says", () => {
  const requests = fixtures.filter(f => /^ws_[a-z]+\.request$/.test(f.message!));
  assert.ok(requests.some(f => f.expect === "accept") && requests.some(f => f.expect === "reject"));
  for (const item of requests) {
    if (item.expect === "accept") assert.deepEqual(wsOperationInput(item.value), item.value, item.file);
    else refused(() => wsOperationInput(item.value), 400);
  }
  for (const item of fixtures.filter(f => f.message === "grant.request")) {
    if (item.expect === "accept") assert.deepEqual(workspaceGrantInput(item.value), item.value, item.file);
    else refused(() => workspaceGrantInput(item.value), 400);
  }
  for (const item of fixtures.filter(f => f.message === "grant.response")) assert.deepEqual(workspaceGrantResult(item.value), item.value, item.file);
});

test("paths stay inside the workspace and a commit names each file once", () => {
  for (const ok of ["brief.md", "notes/a.md", "reports/2026/brief (T 2026-10-04 9d0e1f2a).md", "Tài liệu/ghi chú.md"]) assert.equal(workspacePath(ok), true, ok);
  for (const bad of ["", "/abs.md", "dir/", "../escape.md", "a/../b.md", "a//b.md", "./a.md", "a\\b.md", "a\u0000b", "a\nb",
    "x".repeat(1025), Array.from({ length: 17 }, () => "d").join("/")]) assert.equal(workspacePath(bad), false, JSON.stringify(bad).slice(0, 40));
  const commit = fixture("ws-commit.request.json") as { placements: Array<Record<string, unknown>> };
  const twice = { ...commit, placements: [commit.placements[0]!, { ...commit.placements[0]!, path: "BRIEF.md" }] };
  refused(() => wsOperationInput(twice), 400);
  const escape = { ...commit, placements: [{ ...commit.placements[0]!, path: "../x.md" }] };
  refused(() => wsOperationInput(escape), 400);
  const createWithBase = { ...commit, placements: [{ ...commit.placements[0]!, baseEtag: "\"srv-1\"" }] };
  refused(() => wsOperationInput(createWithBase), 400);
  const replaceWithBase = { ...commit, placements: [{ ...commit.placements[0]!, mode: "replace", baseEtag: "\"srv-1\"" }] };
  assert.deepEqual(wsOperationInput(replaceWithBase), replaceWithBase);
});

test("the provider's own lookup and broker steps are exact", () => {
  const base = { executorId: "2f4e6d8c-0b1a-4c3e-9d5f-7a6b8c9d0e14", leaseToken: "6d5c4b3a-2f1e-4d0c-9b8a-7f6e5d4c3b2a",
    grantId: "8c9d0e1f-2a3b-4c4d-8e5f-7a8b9c0d1e2f", taskId: "9d0e1f2a-3b4c-4d5e-9f6a-8b9c0d1e2f3a", operation: "ws_place" };
  const resource = { storage: "s", space: "p", opaque: "node" };
  const outputs = [{ path: "brief.md", state: "placed", placed: { resource, etag: "\"e\"" }, siblingPath: null }];
  const accepted = [
    { executorId: base.executorId, operation: "ws_grant" },
    { ...base, step: "activate", resource },
    { ...base, step: "activate", resource, previous: resource },
    { ...base, step: "guard", admissionId: base.taskId },
    { ...base, step: "finish", admissionId: base.taskId, result: { result: "committed", dependencyCheck: { at: 1, changed: [] }, outputs } },
    { ...base, step: "record", recordSha256: "a".repeat(64), summary: { result: "committed", inputManifestHash: "b".repeat(64), outputs: [{ path: "brief.md", state: "placed" }] } },
  ];
  for (const value of accepted) assert.deepEqual(wsOperationInput(value), value, JSON.stringify(value).slice(0, 60));
  const rejected = [
    { executorId: base.executorId, operation: "ws_grant", leaseToken: base.leaseToken },
    { ...base, step: "activate" },
    { ...base, step: "unknown" },
    { ...base, step: "guard", admissionId: base.taskId, agentPrincipal: base.taskId },
    { ...base, step: "finish", admissionId: base.taskId, result: { result: "partial", dependencyCheck: { at: 1, changed: [] }, outputs } },
    { ...base, step: "finish", admissionId: base.taskId, result: { result: "committed", dependencyCheck: { at: 1, changed: [] },
      outputs: Array.from({ length: 17 }, (_, n) => ({ ...outputs[0]!, path: `out-${n}.md` })) } },
    { ...base, step: "record", recordSha256: "A".repeat(64), summary: { result: "committed", inputManifestHash: "b".repeat(64), outputs: [] } },
    { ...base, operation: "ws_manifest", leaseToken: "not-a-uuid" },
    { ...base, operation: "ws_unknown" },
    "ws_manifest",
  ];
  for (const value of rejected) refused(() => wsOperationInput(value), 400);
  refused(() => workspaceGrantResult({ grantId: base.grantId, agentPrincipal: base.taskId, label: "Agents/T", createdAt: 1 }), 503);
});

// ── The controller route reaches SQL only with an exact ws_* body ─────────────────────
const controller = "17500000-0000-4000-8000-000000000001";
const executor = "2f4e6d8c-0b1a-4c3e-9d5f-7a6b8c9d0e14";
const issuer = "https://auth.test/";
function controllerRoute(answer: unknown) {
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const mas: MasAuthority = { introspect: async () => null, agentUser: async () => ({ id: "", matrixUser: "" }), userStatus: async () => "active",
    session: async () => null };
  const rpc = async (name: string, args: Record<string, unknown>) => {
    calls.push({ name, args });
    if (name === "cloud_controller_mas_binding") return { issuer, ownerPrincipal: "3f9a1c7e-5b2d-4e8f-9a1b-2c3d4e5f6a7b",
      agentPrincipal: "7c1e2d3f-4a5b-4c6d-8e7f-9a0b1c2d3e42", masUser: "AGENT", ownerMasUser: "HUMAN", userId: "@agent:test", deviceId: "DEVICE" };
    return answer;
  };
  const handle = matrixCloudController({ issuer }, mas, rpc, () => true);
  const call = (path: string, body: unknown) => handle(new Request(`https://shell.test/api/matrix/v1/cloud/controller/${path}`, { method: "POST",
    headers: { authorization: `Bearer ${"c".repeat(43)}`, "x-atum-controller": controller, "content-type": "application/json" }, body: JSON.stringify(body) }),
    path.split("/"));
  return { calls, call };
}

test("a ws_* operation reaches the files function only through the validator", async () => {
  const answer = { state: "active", authorization: { taskId: "9d0e1f2a-3b4c-4d5e-9f6a-8b9c0d1e2f3a" } };
  const route = controllerRoute(answer);
  const manifest = fixture("ws-manifest.request.json");
  const response = await route.call(`executors/${executor}/files`, manifest);
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), answer);
  const files = route.calls.find(c => c.name === "cloud_controller_file_operation")!;
  assert.deepEqual(files.args.p_input, manifest);
  assert.equal(files.args.p_executor, executor);

  const refusedRoute = controllerRoute(answer);
  const rejected = await refusedRoute.call(`executors/${executor}/files`, fixture("ws-commit-names-agent.request.json"));
  assert.equal(rejected.status, 400);
  assert.deepEqual(await rejected.json(), { error: "matrix_400", details: { reason: "invalid" } });
  assert.deepEqual(refusedRoute.calls, [], "a refused body never reaches SQL or MAS");
});

// ── The owner route: create-or-get through SQL, never through the Drive host ──────────
test("POST /cloud/workspaces asks SQL for the agent's grant and answers the contract's shape", async () => {
  const owner: DomainIdentity = { principal: "3f9a1c7e-5b2d-4e8f-9a1b-2c3d4e5f6a7b", issuer, subject: "01JDRVCMPNXQ7R8S9T0V2W3X4Y" } as DomainIdentity;
  const grant = fixture("grant.response.json");
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const rpc = async (name: string, args: Record<string, unknown>) => { calls.push({ name, args }); return name === "cloud_workspace_grant_request" ? grant : null; };
  const domain = matrixCloudDomain(rpc, { enabled: () => true, workspaces: cloudWorkspaces(rpc) });
  const request = (body: unknown) => new Request("https://shell.test/api/matrix/v1/cloud/workspaces", { method: "POST",
    headers: { "content-type": "application/json" }, body: JSON.stringify(body) });
  const response = await domain(owner, request(fixture("grant.request.json")), "cloud-workspaces");
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), grant);
  assert.deepEqual(calls, [{ name: "cloud_workspace_grant_request", args: { p_owner: owner.principal, p_input: fixture("grant.request.json") } }]);
  const named = await domain(owner, request(fixture("grant-names-owner.request.json")), "cloud-workspaces");
  assert.equal(named.status, 400);
  assert.equal(calls.length, 1, "a request naming an owner never reaches SQL");
  const malformed = matrixCloudDomain(async () => ({ ...grant, label: "no-slash" }), { enabled: () => true,
    workspaces: cloudWorkspaces(async () => ({ ...grant, label: "no-slash" })) });
  assert.equal((await malformed(owner, request(fixture("grant.request.json")), "cloud-workspaces")).status, 503,
    "an answer that is not the contract's grant never reaches a client");
});
