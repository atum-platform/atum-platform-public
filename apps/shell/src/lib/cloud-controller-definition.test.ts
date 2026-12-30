import assert from "node:assert/strict";
import { test } from "node:test";
import { matrixCloudController } from "./matrix-cloud-controller.ts";
import { credentialDigest } from "./cloud-execution-authority.ts";
import { domainRpcError } from "./domain-rpc-error.ts";
import { cloudDefinitionLogLine } from "./cloud-controller-definition.ts";
import type { MasAuthority, Rpc } from "./matrix-authority.ts";

const controller = "21300000-0000-4000-8000-000000000001";
const executor = "21300000-0000-4000-8000-000000000002";
const owner = "21300000-0000-4000-8000-000000000003";
const agent = "21300000-0000-4000-8000-000000000004";
const issuer = "https://mas.test/", token = "d".repeat(43);
const SECRET_TEXT = "You are Alfred. Keep the owner's diary private.";
const definition = (soul: string) => ({ schema_version: 1, soul, model_alias: "nhat-thuc",
  reasoning: { enabled: true, effort: "high" }, skills: [] });

function request(method: string, suffix: string[], body?: unknown, headers: Record<string, string> = {}, query = "") {
  return new Request("https://api.test/api/matrix/v1/cloud/controller/" + ["executors", executor, ...suffix].join("/") + query, {
    method, headers: { authorization: "Bearer " + token, "x-atum-controller": controller,
      ...(body === undefined ? {} : { "content-type": "application/json" }), ...headers },
    ...(body === undefined ? {} : { body: typeof body === "string" ? body : JSON.stringify(body) }),
  });
}

// A stand-in for 0213 behind the Shell's real PostgREST error mapping (domainRpcError).
function fixture() {
  const calls: string[] = [], writes: Array<Record<string, unknown>> = [], lines: string[] = [];
  const state = { enabled: true, allowed: true, status: "active", binding: { kind: "cloud", issuer, ownerPrincipal: owner,
    agentPrincipal: agent, masUser: "AGENT", ownerMasUser: "OWNER", deviceId: "CLOUD" } as Record<string, unknown>,
    revision: 2, body: definition("Owner text.") as ReturnType<typeof definition> | null,
    sqlError: undefined as { code?: string; message: string } | undefined, envelope: undefined as unknown };
  const rpc: Rpc = async (name, args) => {
    calls.push(name);
    if (name === "cloud_controller_mas_binding") {
      assert.deepEqual(args, { p_controller: controller, p_executor: executor, p_credential_digest: credentialDigest(token) });
      return state.binding;
    }
    if (state.sqlError) throw domainRpcError(name, state.sqlError);
    const current = () => state.envelope ?? { executorId: executor, agentPrincipal: agent, definitionRevision: state.revision, definition: state.body };
    if (name === "cloud_controller_definition") {
      assert.deepEqual(args, { p_controller: controller, p_executor: executor, p_credential_digest: credentialDigest(token) });
      return current();
    }
    if (name === "cloud_controller_definition_soul") {
      writes.push(args);
      const expected = args.p_expected_definition_revision as number, soul = args.p_soul as string;
      if (state.body?.soul === soul && [state.revision, state.revision - 1].includes(expected)) return current();
      if (expected !== state.revision) return { error: "revision_conflict", definitionRevision: state.revision };
      state.body = { ...(state.body ?? definition("")), soul }; state.revision += 1;
      return current();
    }
    throw new Error("unexpected call " + name);
  };
  const mas: MasAuthority = { introspect: async () => { throw Error("no owner token"); },
    agentUser: async () => { throw Error("no user creation"); }, session: async () => { throw Error("no session creation"); },
    userStatus: async input => { assert.equal(input.issuer, issuer); calls.push("status:" + input.masUser); return state.status as "active"; } };
  const handler = matrixCloudController({ issuer }, mas, rpc, () => state.enabled, () => state.allowed);
  const info = console.info;
  const handle = async (req: Request, path: string[]) => {
    console.info = (line: unknown) => { lines.push(String(line)); };
    try { return await handler(req, path); } finally { console.info = info; }
  };
  return { state, calls, writes, lines, handle };
}
const READ = ["executors", executor, "definition"], WRITE = ["executors", executor, "definition", "instructions"];

test("the controller reads its agent's one definition as the closed envelope", async () => {
  const f = fixture();
  const response = await f.handle(request("GET", ["definition"]), READ);
  assert.equal(response.status, 200);
  assert.equal(response.headers.get("cache-control"), "no-store");
  assert.deepEqual(await response.json(), { executorId: executor, agentPrincipal: agent, definitionRevision: 2, definition: definition("Owner text.") });
  assert.deepEqual(f.calls, ["cloud_controller_mas_binding", "status:OWNER", "status:AGENT", "cloud_controller_definition"]);
  assert.equal(f.lines.length, 1);
  assert.match(f.lines[0]!, /^cloud_definition op=read outcome=ok revision=2 soul=[0-9a-f]{12}$/);

  f.state.body = null; f.state.revision = 0;
  const empty = await f.handle(request("GET", ["definition"]), READ);
  assert.deepEqual(await empty.json(), { executorId: executor, agentPrincipal: agent, definitionRevision: 0, definition: null });
  assert.equal(f.lines.at(-1), "cloud_definition op=read outcome=ok revision=0 soul=none");
});

test("the agent saves its own instructions: only the soul changes, and the result is the new envelope", async () => {
  const f = fixture();
  const response = await f.handle(request("PUT", ["definition", "instructions"], { expectedDefinitionRevision: 2, soul: SECRET_TEXT }), WRITE);
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), { executorId: executor, agentPrincipal: agent, definitionRevision: 3,
    definition: { ...definition("Owner text."), soul: SECRET_TEXT } });
  assert.deepEqual(f.writes, [{ p_controller: controller, p_executor: executor, p_credential_digest: credentialDigest(token),
    p_expected_definition_revision: 2, p_soul: SECRET_TEXT }]);
  assert.deepEqual(f.calls, ["cloud_controller_mas_binding", "status:OWNER", "status:AGENT", "cloud_controller_definition_soul"]);
  assert.match(f.lines[0]!, /^cloud_definition op=write outcome=saved expected=2 revision=3 soul=[0-9a-f]{12}$/);

  // Replaying the same text at the current revision changes nothing and says so.
  const replay = await f.handle(request("PUT", ["definition", "instructions"], { expectedDefinitionRevision: 3, soul: SECRET_TEXT }), WRITE);
  assert.equal(replay.status, 200);
  assert.equal((await replay.json()).definitionRevision, 3);
  assert.match(f.lines[1]!, /^cloud_definition op=write outcome=unchanged expected=3 revision=3 /);
  // The text never reaches a log line, nor do IDs.
  for (const line of f.lines) for (const secret of ["Alfred", "diary", executor, agent, owner]) assert.ok(!line.includes(secret), line);
});

test("a card edit during the turn wins: the agent's write gets the conflict and the current revision", async () => {
  const f = fixture();
  f.state.revision = 5;
  const response = await f.handle(request("PUT", ["definition", "instructions"], { expectedDefinitionRevision: 4, soul: "Agent text." }), WRITE);
  assert.equal(response.status, 409);
  assert.deepEqual(await response.json(), { error: "revision_conflict", definitionRevision: 5 });
  assert.equal(f.state.body?.soul, "Owner text.");
  assert.match(f.lines[0]!, /^cloud_definition op=write outcome=conflict expected=4 revision=5 soul=[0-9a-f]{12}$/);
});

test("a bad request is 400 invalid before any authority or SQL call", async () => {
  const bodies: unknown[] = [
    { expectedDefinitionRevision: 2 }, { soul: "x" }, { expectedDefinitionRevision: 2, soul: "x", extra: 1 },
    { expectedDefinitionRevision: -1, soul: "x" }, { expectedDefinitionRevision: 1.5, soul: "x" }, { expectedDefinitionRevision: "2", soul: "x" },
    { expectedDefinitionRevision: 2, soul: "" }, { expectedDefinitionRevision: 2, soul: " \n\t " },
    { expectedDefinitionRevision: 2, soul: " 　﻿ " }, { expectedDefinitionRevision: 2, soul: 7 },
    { expectedDefinitionRevision: 2, soul: "é".repeat(32_769) }, { expectedDefinitionRevision: 2, soul: "a\u0000b" },
    { expectedDefinitionRevision: 2, soul: "a\ud800b" }, [], "not json",
  ];
  for (const body of bodies) {
    const f = fixture();
    const response = await f.handle(request("PUT", ["definition", "instructions"], body), WRITE);
    assert.equal(response.status, 400, JSON.stringify(body)?.slice(0, 80));
    assert.deepEqual(await response.json(), { error: "invalid" });
    assert.deepEqual(f.calls, []);
    assert.match(f.lines[0]!, /^cloud_definition op=write outcome=invalid /);
  }
  for (const [req, path] of [
    [request("GET", ["definition"], undefined, {}, "?revision=1"), READ],
    [request("PUT", ["definition", "instructions"], { expectedDefinitionRevision: 2, soul: "x" }, {}, "?x=1"), WRITE],
    [request("PUT", ["definition", "instructions"], JSON.stringify({ expectedDefinitionRevision: 2, soul: "x" }), { "content-type": "text/plain" }), WRITE],
    [request("GET", ["definition"]), ["executors", "not-a-uuid", "definition"]],
  ] as const) {
    const f = fixture();
    const response = await f.handle(req, [...path]);
    assert.equal(response.status, 400);
    assert.deepEqual(await response.json(), { error: "invalid" });
    assert.deepEqual(f.calls, []);
  }
});

test("exactly 65536 UTF-8 bytes is accepted", async () => {
  const f = fixture();
  const soul = "é".repeat(32_768);
  const response = await f.handle(request("PUT", ["definition", "instructions"], { expectedDefinitionRevision: 2, soul }), WRITE);
  assert.equal(response.status, 200);
  assert.equal(f.writes[0]!.p_soul, soul);
});

test("authority: a credential that does not hold a live cloud executor is 403, a retired agent 404", async () => {
  const cases: Array<[string, (f: ReturnType<typeof fixture>) => void, number, unknown]> = [
    ["owner reader executor", f => { f.state.binding = { ...f.state.binding, kind: "owner_reader", agentPrincipal: null }; }, 403, { error: "matrix_403" }],
    ["owner not allowlisted", f => { f.state.allowed = false; }, 403, { error: "matrix_403" }],
    ["participant locked", f => { f.state.status = "locked"; }, 403, { error: "matrix_403" }],
    ["participant unknown", f => { f.state.status = "unknown"; }, 503, { error: "matrix_503", details: { reason: "binding_invalid" } }],
    ["SQL denies (expired or other controller)", f => { f.state.sqlError = { message: "matrix_denied" }; }, 403, { error: "matrix_403" }],
    ["retired or missing assistant", f => { f.state.sqlError = { message: "matrix_not_found" }; }, 404, { error: "missing" }],
    ["malformed SQL body", f => { f.state.sqlError = { message: "matrix_invalid" }; }, 400, { error: "invalid" }],
    ["unbound card write refusal", f => { f.state.sqlError = { code: "PT409", message: "content_unavailable" }; }, 503, { error: "matrix_503", details: { reason: "internal" } }],
    ["provider text", f => { f.state.sqlError = { code: "XX000", message: "relation secret_table does not exist" }; }, 503, { error: "matrix_503", details: { reason: "store_unavailable" } }],
    ["envelope for another agent", f => { f.state.envelope = { executorId: executor, agentPrincipal: owner, definitionRevision: 1, definition: null }; }, 503, { error: "matrix_503", details: { reason: "internal" } }],
    ["envelope with an extra key", f => { f.state.envelope = { executorId: executor, agentPrincipal: agent, definitionRevision: 1, definition: null, owner }; }, 503, { error: "matrix_503", details: { reason: "internal" } }],
    ["envelope with an invalid definition", f => { f.state.envelope = { executorId: executor, agentPrincipal: agent, definitionRevision: 1, definition: { soul: "x" } }; }, 503, { error: "matrix_503", details: { reason: "internal" } }],
    ["cloud off", f => { f.state.enabled = false; }, 503, { error: "matrix_503", details: { reason: "not_configured" } }],
  ];
  for (const [name, setup, status, body] of cases) {
    for (const [req, path] of [[request("GET", ["definition"]), READ],
      [request("PUT", ["definition", "instructions"], { expectedDefinitionRevision: 2, soul: "New text." }), WRITE]] as const) {
      const f = fixture();
      setup(f);
      const response = await f.handle(req, [...path]);
      assert.equal(response.status, status, name);
      assert.deepEqual(await response.json(), body, name);
    }
  }
});

test("other methods on the definition paths are not the contract's routes", async () => {
  for (const [method, path] of [["PUT", READ], ["POST", READ], ["GET", WRITE], ["POST", WRITE], ["DELETE", WRITE]] as const) {
    const f = fixture();
    const response = await f.handle(request(method, path.slice(2), method === "GET" ? undefined : { expectedDefinitionRevision: 2, soul: "x" }), [...path]);
    assert.equal(response.status, 400, method + " " + path.join("/"));
    assert.ok(!f.calls.includes("cloud_controller_definition") && !f.calls.includes("cloud_controller_definition_soul"));
  }
});

test("the log line is closed: unknown revisions print as none", () => {
  assert.equal(cloudDefinitionLogLine({ op: "write", outcome: "denied" }), "cloud_definition op=write outcome=denied expected=none revision=none soul=none");
});
