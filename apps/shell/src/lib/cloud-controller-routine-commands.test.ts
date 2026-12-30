import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import { credentialDigest } from "./cloud-execution-authority.ts";
import { matrixCloudController } from "./matrix-cloud-controller.ts";
import type { MasAuthority, Rpc } from "./matrix-authority.ts";

/**
 * spec/agent-routines/v1.2 fixtures through the real controller handler. Accepted request fixtures reach
 * cloud_controller_agent_routine_command unchanged; rejected ones never do; accepted result fixtures are served
 * byte for byte for their operation; every rejected result shape is a 503. It reads fixtures, never source.
 */
const pack = new URL("../../../../spec/agent-routines/v1.2/", import.meta.url);
const read = (file: string): Record<string, unknown> => JSON.parse(readFileSync(new URL(file, pack), "utf8"));
const contract = read("contract.json") as unknown as { fixtures: Array<{ file: string; message: string; expect: string }> };
const fixtures = (message: string, expect: string) => contract.fixtures
  .filter(item => item.message === message && item.expect === expect).map(item => ({ file: item.file, body: read(item.file) }));

const controller = "22800000-0000-4000-8000-000000000001";
const executor = "22800000-0000-4000-8000-000000000002";
const owner = "22800000-0000-4000-8000-000000000003";
const agent = "22800000-0000-4000-8000-000000000004";
const issuer = "https://mas.test/";
const token = "r".repeat(43);
const path = ["executors", executor, "routines", "commands"];

function request(body: unknown, init: { method?: string; query?: string; contentType?: string } = {}) {
  return new Request(`https://api.test/api/matrix/v1/cloud/controller/executors/${executor}/routines/commands${init.query ?? ""}`, {
    method: init.method ?? "POST",
    headers: { authorization: `Bearer ${token}`, "x-atum-controller": controller, "content-type": init.contentType ?? "application/json" },
    ...(init.method === "GET" ? {} : { body: typeof body === "string" ? body : JSON.stringify(body) }),
  });
}

function fixture(result: unknown) {
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const state: { result: unknown; status: "active" | "locked"; allowed: boolean } = { result, status: "active", allowed: true };
  const rpc: Rpc = async (name, args) => {
    calls.push({ name, args });
    if (name === "cloud_controller_mas_binding") return { kind: "cloud", issuer, ownerPrincipal: owner, agentPrincipal: agent,
      masUser: "AGENT", ownerMasUser: "OWNER", deviceId: "CLOUD" };
    if (name === "cloud_controller_agent_routine_command") return state.result;
    throw new Error(`unexpected RPC ${name}`);
  };
  const mas: MasAuthority = {
    introspect: async () => { throw new Error("unused"); }, agentUser: async () => { throw new Error("unused"); },
    session: async () => { throw new Error("unused"); }, userStatus: async () => state.status,
  };
  return { state, calls, handle: matrixCloudController({ issuer }, mas, rpc, () => true, () => state.allowed) };
}
const commandCalls = (calls: Array<{ name: string }>) => calls.filter(call => call.name === "cloud_controller_agent_routine_command");
const operationOf = (body: Record<string, unknown>) => body.operation as string;
const requestFor = (operation: string) => fixtures("agent-routine.command", "accept").find(item => operationOf(item.body) === operation)!.body;

test("accepted command fixtures reach the RPC unchanged with the executor path binding and the credential", async () => {
  const accepted = fixtures("agent-routine.command", "accept");
  assert.ok(accepted.length >= 7);
  for (const { file, body } of accepted) {
    const result = fixtures("agent-routine.command-result", "accept").find(item => item.body.operation === body.operation
      && (!item.body.outcome || item.body.outcome === "deleted"))!.body;
    const f = fixture(result);
    const response = await f.handle(request(body), path);
    assert.equal(response.status, 200, file);
    assert.deepEqual(await response.json(), result, file);
    assert.deepEqual(commandCalls(f.calls), [{ name: "cloud_controller_agent_routine_command", args: {
      p_controller: controller, p_executor: executor, p_credential_digest: credentialDigest(token), p_input: body } }], file);
  }
});

test("every rejected command fixture is refused before any RPC", async () => {
  const rejected = fixtures("agent-routine.command", "reject");
  assert.ok(rejected.length >= 8);
  for (const { file, body } of rejected) {
    const f = fixture(read("fixtures/agent-command-list.response.json"));
    const response = await f.handle(request(body), path);
    assert.equal(response.status, 400, file);
    assert.deepEqual(f.calls, [], file);
  }
});

test("every accepted result fixture is served for its own operation, refusals as 200 and error results with their status", async () => {
  for (const { file, body } of fixtures("agent-routine.command-result", "accept")) {
    const f = fixture(body);
    const response = await f.handle(request(requestFor(String(body.operation))), path);
    assert.equal(response.status, body.outcome === "error" ? (body.reason === "invalid" ? 400 : 503) : 200, file);
    assert.deepEqual(await response.json(), body, file);
  }
});

test("every rejected result fixture, and a result for another operation, is a 503 and never forwarded", async () => {
  for (const { file, body } of fixtures("agent-routine.command-result", "reject")) {
    const f = fixture(body);
    const response = await f.handle(request(requestFor(String(body.operation))), path);
    assert.equal(response.status, 503, file);
    assert.deepEqual(await response.json(), { error: "matrix_503", details: { reason: "store_unavailable" } }, file);
  }
  const wrongOperation = fixture(read("fixtures/agent-command-create.response.json"));
  assert.equal((await wrongOperation.handle(request(requestFor("run")), path)).status, 503);
});

test("the answer is closed beyond the fixtures: extra keys, bad enums and a duplicated list are refused", async () => {
  const create = read("fixtures/agent-command-create-daily.response.json");
  const routine = create.routine as Record<string, unknown>;
  const list = read("fixtures/agent-command-list.response.json");
  const bad: Array<[string, unknown, string]> = [
    ["owner leak", { ...create, owner }, "create"],
    ["routine extra key", { ...create, routine: { ...routine, assistantId: owner } }, "create"],
    ["routine schedule drift", { ...create, routine: { ...routine, schedule: { kind: "daily", hour: 24, minute: 0 } } }, "create"],
    ["routine revision 0", { ...create, routine: { ...routine, revision: 0 } }, "create"],
    ["lastRun state drift", { ...create, routine: { ...routine, lastRun: { occurrenceId: owner, scheduledAt: 1, state: "running" } } }, "create"],
    ["duplicate list", { ...list, routines: [...(list.routines as unknown[]), ...(list.routines as unknown[])] }, "list"],
    ["unknown refusal", { profile: "atum.agent-routine-command-result/1", operation: "create", outcome: "refused", reason: "nope" }, "create"],
    ["conflict without revision", { profile: "atum.agent-routine-command-result/1", operation: "update", outcome: "refused", reason: "revision_conflict" }, "update"],
    ["conflict on create", { profile: "atum.agent-routine-command-result/1", operation: "create", outcome: "refused", reason: "revision_conflict", revision: 2 }, "create"],
    ["deleted on update", { profile: "atum.agent-routine-command-result/1", operation: "update", outcome: "deleted", routineId: owner, revision: 1 }, "update"],
    ["null", null, "list"],
  ];
  for (const [label, result, operation] of bad) {
    const f = fixture(result);
    assert.equal((await f.handle(request(requestFor(operation)), path)).status, 503, label);
  }
});

test("the request is closed beyond the fixtures: bounds, lone surrogates and a body that is not exactly one variant", async () => {
  const create = read("fixtures/agent-command-create-daily.request.json");
  const bad: Array<[string, unknown]> = [
    ["wrong profile", { ...create, profile: "atum.agent-routine-command/2" }],
    ["unknown operation", { ...create, operation: "pause" }],
    ["title too long", { ...create, title: "x".repeat(121) }],
    ["blank title", { ...create, title: "   " }],
    ["instruction too long", { ...create, instruction: "x".repeat(20_001) }],
    ["lone surrogate", { ...create, instruction: "bad \ud800 text" }],
    ["hour 24", { ...create, schedule: { kind: "daily", hour: 24, minute: 0 } }],
    ["weekday 8", { ...create, schedule: { kind: "weekly", hour: 8, minute: 0, weekdays: [8] } }],
    ["monthly day 29", { ...create, schedule: { kind: "monthly", day: 29, hour: 8, minute: 0 } }],
    ["interval 8761", { ...create, schedule: { kind: "interval", everyHours: 8761 } }],
    ["interval 0", { ...create, schedule: { kind: "interval", everyHours: 0 } }],
    ["interval extra key", { ...create, schedule: { kind: "interval", everyHours: 2, jitterMinutes: 5 } }],
    ["raw cron schedule", { ...create, schedule: { kind: "cron", expression: "0 8 * * *" } }],
    ["enabled string", { ...create, enabled: "true" }],
    ["uppercase request id", { ...create, requestId: String(create.requestId).toUpperCase().replace("22800000", "2280000A") }],
    ["list with request id", { profile: "atum.agent-routine-command/1", operation: "list", requestId: create.requestId }],
    ["run revision 0", { ...requestFor("run"), expectedRevision: 0 }],
    ["delete without id", (({ routineId: _routineId, ...rest }) => rest)(requestFor("delete") as Record<string, unknown> & { routineId: unknown })],
  ];
  for (const [label, body] of bad) {
    const f = fixture(read("fixtures/agent-command-list.response.json"));
    assert.equal((await f.handle(request(body), path)).status, 400, label);
    assert.deepEqual(f.calls, [], label);
  }
  for (const [label, init] of [["query", { query: "?agent=forged" }], ["GET", { method: "GET" }], ["content type", { contentType: "text/plain" }]] as const) {
    const f = fixture(read("fixtures/agent-command-list.response.json"));
    assert.equal((await f.handle(request(requestFor("list"), init), path)).status, 400, label);
    assert.deepEqual(f.calls, [], label);
  }
  const garbage = fixture(read("fixtures/agent-command-list.response.json"));
  assert.equal((await garbage.handle(request("{not json"), path)).status, 400);
  assert.deepEqual(garbage.calls, []);
});

test("the instruction bounds are exact: 65,536 octets and 20,000 characters pass, one more of either is refused", async () => {
  const create = read("fixtures/agent-command-create-daily.request.json");
  const result = read("fixtures/agent-command-create-daily.response.json");
  const status = async (instruction: string) => (await fixture(result).handle(request({ ...create, instruction }), path)).status;
  assert.equal(await status("\u{1F600}".repeat(16_384)), 200, "65,536 octets");
  assert.equal(await status("\u{1F600}".repeat(16_385)), 400, "65,540 octets");
  assert.equal(await status("\u0001".repeat(20_000)), 200, "20,000 characters, heavily escaped on the wire");
  assert.equal(await status("x".repeat(20_001)), 400, "20,001 characters");
});

test("participants, owner policy and the controller credential gate the command like every controller route", async () => {
  const locked = fixture(read("fixtures/agent-command-list.response.json")); locked.state.status = "locked";
  assert.equal((await locked.handle(request(requestFor("list")), path)).status, 403);
  assert.deepEqual(commandCalls(locked.calls), []);
  const denied = fixture(read("fixtures/agent-command-list.response.json")); denied.state.allowed = false;
  assert.equal((await denied.handle(request(requestFor("list")), path)).status, 403);
  assert.deepEqual(commandCalls(denied.calls), []);
  const f = fixture(read("fixtures/agent-command-list.response.json"));
  const noAuth = new Request(request(requestFor("list")), { headers: { "x-atum-controller": controller, "content-type": "application/json" } });
  assert.equal((await f.handle(noAuth, path)).status, 401);
  assert.deepEqual(f.calls, []);
});
