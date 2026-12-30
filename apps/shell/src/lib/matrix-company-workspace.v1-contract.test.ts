import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import { matrixCompanyWorkspace, type MatrixCompanyResource } from "./matrix-company-workspace.ts";

/**
 * spec/company-workspace/v1.1 restates the v1 wire as fixtures and says a v1 caller must
 * keep receiving it byte for byte, while old parsers reject any extra key. This runs those
 * fixtures through the real v1 handler: the v1 ones are served as written, the 1.1 ones are
 * refused. It reads fixtures, never source.
 */
const pack = new URL("../../../../spec/company-workspace/v1.1/", import.meta.url);
const read = (file: string): unknown => JSON.parse(readFileSync(new URL(file, pack), "utf8"));
const contract = read("contract.json") as { fixtures: Array<{ file: string; message?: string; expect: string }> };
const fixtures = (message: string, expect: string) =>
  contract.fixtures.filter(item => item.message === message && item.expect === expect).map(item => ({ file: item.file, body: read(item.file) as Record<string, unknown> }));

const actor = { issuer: "https://mas.example/", subject: "admin", principal: "1b190000-0000-4000-8000-0000000000a1" };
const companyId = "1b190000-0000-4000-8000-000000000001";

async function run(result: unknown, request: Request, resource: MatrixCompanyResource) {
  const calls: Array<Record<string, unknown>> = [];
  const workspace = matrixCompanyWorkspace(async (_name, args) => { calls.push(args); return result; }, true);
  const response = await workspace(actor, request, resource);
  return { status: response.status, body: await response.json() as unknown, calls };
}
const get = (path: string) => new Request(`https://api.example/api/matrix/v1${path}`, { headers: { authorization: "Bearer test" } });
const post = (path: string, body: unknown) => new Request(`https://api.example/api/matrix/v1${path}`, {
  method: "POST", headers: { authorization: "Bearer test", "content-type": "application/json" }, body: JSON.stringify(body),
});

const requestRoutes: Record<string, { path: string; resource: MatrixCompanyResource; answer: unknown }> = {
  "v1.create.request": { path: "/companies", resource: { kind: "company", action: "create" }, answer: "snapshot" },
  "v1.invite.request": { path: `/companies/${companyId}/invite`, resource: { kind: "company", action: "invite", id: companyId }, answer: "snapshot" },
  "v1.accept.request": { path: `/companies/${companyId}/accept`, resource: { kind: "company", action: "accept", id: companyId }, answer: "snapshot" },
  "v1.remove-member.request": { path: `/companies/${companyId}/remove-member`, resource: { kind: "company", action: "remove-member", id: companyId }, answer: "removal" },
};

test("every v1 request fixture reaches the frozen operation unchanged, and 1.1 additions are refused before any effect", async () => {
  const snapshot = fixtures("v1.snapshot.response", "accept")[0]!.body;
  const removal = fixtures("v1.removal.response", "accept")[0]!.body;
  for (const [message, route] of Object.entries(requestRoutes)) {
    for (const { file, body } of fixtures(message, "accept")) {
      const result = await run(route.answer === "removal" ? removal : snapshot, post(route.path, body), route.resource);
      assert.equal(result.status, 200, file);
      assert.deepEqual(result.calls[0]!.p_input, body, file);
    }
    for (const { file, body } of fixtures(message, "reject")) {
      const result = await run(snapshot, post(route.path, body), route.resource);
      assert.equal(result.status, 400, file);
      assert.deepEqual(result.calls, [], file);
    }
  }
});

test("every v1 response fixture is served as written and every 1.1 addition is rejected by the v1 parser", async () => {
  const reads: Array<[string, () => Request, MatrixCompanyResource]> = [
    ["v1.list.response", () => get("/companies"), { kind: "company", action: "list" }],
    ["v1.snapshot.response", () => get(`/companies/${companyId}`), { kind: "company", action: "read", id: companyId }],
    ["v1.removal.response", () => post(`/companies/${companyId}/remove-member`, { requestId: companyId, memberPrincipal: companyId }),
      { kind: "company", action: "remove-member", id: companyId }],
  ];
  for (const [message, request, resource] of reads) {
    for (const { file, body } of fixtures(message, "accept")) {
      if (message === "v1.removal.response") {
        const result = await run(body, post(`/companies/${companyId}/remove-member`, { requestId: companyId, memberPrincipal: body.memberPrincipal }), resource);
        assert.equal(result.status, 200, file);
        assert.deepEqual(result.body, body, file);
      } else {
        const result = await run(body, request(), resource);
        assert.equal(result.status, 200, file);
        assert.deepEqual(result.body, body, file);
      }
    }
    for (const { file, body } of fixtures(message, "reject")) {
      const result = await run(body, request(), resource);
      assert.equal(result.status, 503, file);
    }
  }
});

test("a v1 handler refuses the 1.1 answer shapes, so a header-less caller can never be sent one", async () => {
  const shapes: Array<[string, () => Request, MatrixCompanyResource]> = [
    ["list.response", () => get("/companies"), { kind: "company", action: "list" }],
    ["snapshot.response", () => get(`/companies/${companyId}`), { kind: "company", action: "read", id: companyId }],
  ];
  for (const [message, request, resource] of shapes) {
    const accepted = fixtures(message, "accept");
    assert.ok(accepted.length > 0, message);
    for (const { file, body } of accepted) {
      const result = await run(body, request(), resource);
      assert.equal(result.status, 503, file);
    }
  }
  const ack = fixtures("removal.response", "accept")[0]!.body;
  const result = await run(ack, post(`/companies/${companyId}/remove-member`, { requestId: companyId, memberPrincipal: companyId }),
    { kind: "company", action: "remove-member", id: companyId });
  assert.equal(result.status, 503);
});

test("1.1 request bodies are not v1 bodies", async () => {
  const snapshot = fixtures("v1.snapshot.response", "accept")[0]!.body;
  const invite = fixtures("invite.request", "accept")[0]!.body;
  const removeMember = fixtures("remove-member.request", "accept")[0]!.body;
  const first = await run(snapshot, post(`/companies/${companyId}/invite`, invite), { kind: "company", action: "invite", id: companyId });
  const second = await run(snapshot, post(`/companies/${companyId}/remove-member`, removeMember), { kind: "company", action: "remove-member", id: companyId });
  assert.equal(first.status, 400);
  assert.equal(second.status, 400);
  assert.deepEqual([...first.calls, ...second.calls], []);
});
