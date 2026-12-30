import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import { MatrixAuthorityError } from "./matrix-authority.ts";
import { matrixCompanyWorkspace, type MatrixCompanyResource } from "./matrix-company-workspace.ts";

/**
 * spec/company-workspace/v1.1 fixtures through the real 1.1 handler. Accepted request
 * fixtures reach the 1.1 RPC unchanged; rejected ones never do; accepted answer fixtures
 * are served byte for byte; every rejected answer shape is refused. It reads fixtures,
 * never source.
 */
const pack = new URL("../../../../spec/company-workspace/v1.1/", import.meta.url);
const read = (file: string): unknown => JSON.parse(readFileSync(new URL(file, pack), "utf8"));
const contract = read("contract.json") as { fixtures: Array<{ file: string; message?: string; expect: string }> };
const fixtures = (message: string, expect: string) =>
  contract.fixtures.filter(item => item.message === message && item.expect === expect)
    .map(item => ({ file: item.file, body: read(item.file) as Record<string, unknown> }));

const actor = { issuer: "https://mas.example/", subject: "admin", principal: "1b190000-0000-4000-8000-0000000000a1" };
const companyId = "1b190000-0000-4000-8000-000000000001";
const channelId = "1b190000-0000-4000-8000-000000000004";
const headers = { authorization: "Bearer test", "Atum-Company-Wire": "1.1" };

async function run(result: unknown, request: Request, resource: MatrixCompanyResource) {
  const calls: Array<Record<string, unknown>> = [];
  const workspace = matrixCompanyWorkspace(async (name, args) => {
    calls.push({ name, ...args });
    if (result instanceof Error) throw result;
    return result;
  }, true);
  const response = await workspace(actor, request, resource);
  return { status: response.status, body: await response.json() as unknown,
    vary: response.headers.get("Vary"), cache: response.headers.get("Cache-Control"), calls };
}
const get = (path: string) => new Request(`https://api.example/api/matrix/v1${path}`, { headers });
const getV1 = (path: string) => new Request(`https://api.example/api/matrix/v1${path}`,
  { headers: { authorization: "Bearer test" } });
const post = (path: string, body: unknown) => new Request(`https://api.example/api/matrix/v1${path}`, {
  method: "POST", headers: { ...headers, "content-type": "application/json" }, body: JSON.stringify(body),
});
const postV1 = (path: string, body: unknown) => new Request(`https://api.example/api/matrix/v1${path}`, {
  method: "POST", headers: { authorization: "Bearer test", "content-type": "application/json" }, body: JSON.stringify(body),
});
const snap = () => fixtures("snapshot.response", "accept")[0]!.body;
const answer = (message: string) => fixtures(message, "accept")[0]!.body;

test("accepted 1.1 request fixtures reach company_workspace_command_v11 unchanged", async () => {
  const routes: Array<[string, string, MatrixCompanyResource, unknown]> = [
    ["invite.request", `/companies/${companyId}/invite`, { kind: "company", action: "invite", id: companyId }, snap()],
    ["project-member.request", `/companies/${companyId}/project-member`,
      { kind: "company", action: "project-member", id: companyId }, snap()],
    ["remove-member.request", `/companies/${companyId}/remove-member`,
      { kind: "company", action: "remove-member", id: companyId }, answer("removal.response")],
    ["leave.request", `/companies/${companyId}/leave`, { kind: "company", action: "leave", id: companyId },
      answer("leave.response")],
  ];
  for (const [message, path, resource, result] of routes) {
    for (const { file, body } of fixtures(message, "accept")) {
      const runResult = await run(result, post(path, body), resource);
      assert.equal(runResult.status, 200, file);
      assert.equal(runResult.calls[0]!.name, "company_workspace_command_v11", file);
      assert.deepEqual(runResult.calls[0]!.p_input, body, file);
      assert.equal(runResult.vary, "Atum-Company-Wire", file);
      assert.equal(runResult.cache, "no-store", file);
    }
  }
  // create and accept keep their v1 bodies under the header.
  const created = await run(answer("snapshot.response"), post("/companies",
    fixtures("v1.create.request", "accept")[0]!.body), { kind: "company", action: "create" });
  assert.equal(created.status, 200);
  assert.deepEqual(created.calls[0]!.p_input, fixtures("v1.create.request", "accept")[0]!.body);
  const accepted = await run(answer("snapshot.response"), post(`/companies/${companyId}/accept`,
    fixtures("v1.accept.request", "accept")[0]!.body), { kind: "company", action: "accept", id: companyId });
  assert.equal(accepted.status, 200);
});

test("every rejected 1.1 request fixture is refused before any RPC", async () => {
  const routes: Array<[string, string, MatrixCompanyResource]> = [
    ["invite.request", `/companies/${companyId}/invite`, { kind: "company", action: "invite", id: companyId }],
    ["project-member.request", `/companies/${companyId}/project-member`,
      { kind: "company", action: "project-member", id: companyId }],
    ["remove-member.request", `/companies/${companyId}/remove-member`,
      { kind: "company", action: "remove-member", id: companyId }],
    ["leave.request", `/companies/${companyId}/leave`, { kind: "company", action: "leave", id: companyId }],
  ];
  for (const [message, path, resource] of routes) {
    for (const { file, body } of fixtures(message, "reject")) {
      const runResult = await run(snap(), post(path, body), resource);
      assert.equal(runResult.status, 400, file);
      assert.deepEqual(runResult.calls, [], file);
    }
  }
});

test("accepted 1.1 answer fixtures are served exactly; rejected shapes are refused", async () => {
  const cases: Array<[string, () => Request, MatrixCompanyResource]> = [
    ["list.response", () => get("/companies"), { kind: "company", action: "list" }],
    ["snapshot.response", () => get(`/companies/${companyId}`), { kind: "company", action: "read", id: companyId }],
    ["channel.snapshot", () => get(`/companies/${companyId}/channels/${channelId}`),
      { kind: "company", action: "read-channel", id: companyId, channelId }],
    ["channel-directory.response", () => get(`/companies/${companyId}/channels`),
      { kind: "company", action: "list-channels", id: companyId }],
  ];
  for (const [message, request, resource] of cases) {
    for (const { file, body } of fixtures(message, "accept")) {
      const runResult = await run(body, request(), resource);
      assert.equal(runResult.status, 200, file);
      assert.deepEqual(runResult.body, body, file);
      assert.equal(runResult.vary, "Atum-Company-Wire", file);
    }
    for (const { file, body } of fixtures(message, "reject")) {
      const runResult = await run(body, request(), resource);
      assert.equal(runResult.status, 503, file);
    }
  }
  const removalCases = fixtures("removal.response", "accept");
  for (const { file, body } of removalCases) {
    const request = fixtures("remove-member.request", "accept")[0]!.body;
    const runResult = await run(body, post(`/companies/${companyId}/remove-member`, request),
      { kind: "company", action: "remove-member", id: companyId });
    assert.equal(runResult.status, 200, file);
    assert.deepEqual(runResult.body, body, file);
  }
  for (const { file, body } of fixtures("removal.response", "reject")) {
    const request = fixtures("remove-member.request", "accept")[0]!.body;
    const runResult = await run(body, post(`/companies/${companyId}/remove-member`, request),
      { kind: "company", action: "remove-member", id: companyId });
    assert.equal(runResult.status, 503, file);
  }
  const leaveCases = fixtures("leave.response", "accept");
  for (const { file, body } of leaveCases) {
    const request = fixtures("leave.request", "accept")[0]!.body;
    const runResult = await run(body, post(`/companies/${companyId}/leave`, request),
      { kind: "company", action: "leave", id: companyId });
    assert.equal(runResult.status, 200, file);
    assert.deepEqual(runResult.body, body, file);
  }
  for (const { file, body } of fixtures("leave.response", "reject")) {
    const request = fixtures("leave.request", "accept")[0]!.body;
    const runResult = await run(body, post(`/companies/${companyId}/leave`, request),
      { kind: "company", action: "leave", id: companyId });
    assert.equal(runResult.status, 503, file);
  }
});

test("the four owned refusals carry only their reason, and the invite sentinel becomes 404", async () => {
  const invite = fixtures("invite.request", "accept")[0]!.body;
  const sentinel = await run({ schemaVersion: 2, error: "invite_target_unavailable" },
    post(`/companies/${companyId}/invite`, invite), { kind: "company", action: "invite", id: companyId });
  assert.equal(sentinel.status, 404);
  assert.deepEqual(sentinel.body, read("fixtures/error-invite-unavailable.response.json"));

  const limited = await run(new MatrixAuthorityError(429, undefined, 600, undefined, "invite_lookup_limited"),
    post(`/companies/${companyId}/invite`, invite), { kind: "company", action: "invite", id: companyId });
  assert.equal(limited.status, 429);
  assert.deepEqual(limited.body, read("fixtures/error-invite-limited.response.json"));

  const closed = await run(new MatrixAuthorityError(403, undefined, undefined, undefined, "company_creation_closed"),
    post("/companies", fixtures("v1.create.request", "accept")[0]!.body), { kind: "company", action: "create" });
  assert.equal(closed.status, 403);
  assert.deepEqual(closed.body, read("fixtures/error-creation-closed.response.json"));

  const lastAdmin = await run(new MatrixAuthorityError(409, undefined, undefined, undefined, "last_admin"),
    post(`/companies/${companyId}/leave`, fixtures("leave.request", "accept")[0]!.body),
    { kind: "company", action: "leave", id: companyId });
  assert.equal(lastAdmin.status, 409);
  assert.deepEqual(lastAdmin.body, read("fixtures/error-last-admin.response.json"));

  for (const result of [sentinel, limited, closed, lastAdmin])
    assert.equal(result.vary, "Atum-Company-Wire");
});

test("the selector is exact, and a v1 caller never receives a 1.1 answer", async () => {
  const other = await run(snap(), new Request(`https://api.example/api/matrix/v1/companies`,
    { headers: { authorization: "Bearer test", "Atum-Company-Wire": "2" } }), { kind: "company", action: "list" });
  assert.equal(other.status, 400);
  assert.deepEqual(other.calls, []);
  const patch = await run(snap(), new Request(`https://api.example/api/matrix/v1/companies`,
    { headers: { authorization: "Bearer test", "Atum-Company-Wire": "1.1.0" } }), { kind: "company", action: "list" });
  assert.equal(patch.status, 400);
  const absent = await run(answer("snapshot.response"), getV1(`/companies/${companyId}`),
    { kind: "company", action: "read", id: companyId });
  assert.equal(absent.status, 503);
  assert.equal(absent.calls[0]!.name, "company_workspace_command");
  const leaveV1 = await run(answer("leave.response"), postV1(`/companies/${companyId}/leave`,
    fixtures("leave.request", "accept")[0]!.body), { kind: "company", action: "leave", id: companyId });
  assert.equal(leaveV1.status, 404);
  assert.deepEqual(leaveV1.calls, []);
  const otherHeader = { authorization: "Bearer test", "Atum-Company-Wire": "2" };
  const channel = await run(answer("channel.snapshot"), new Request(
    `https://api.example/api/matrix/v1/companies/${companyId}/channels/${channelId}`, { headers: otherHeader }),
  { kind: "company", action: "read-channel", id: companyId, channelId });
  assert.equal(channel.status, 400);
});
