import assert from "node:assert/strict";
import { test } from "node:test";
import { MatrixAuthorityError } from "./matrix-authority.ts";
import { matrixAliasDirectory, matrixAliasRpcError } from "./matrix-alias-directory.ts";

test('maps invalid input only in alias RPCs and retains redacted denial, replay and outage statuses', () => {
  for (const [code, status] of [['22023', 400], ['42501', 403], ['PT409', 409], ['XX000', 503]] as const) {
    const error = matrixAliasRpcError({ code, message: 'private SQL and parameter detail' });
    assert.equal(error.status, status);
    assert.equal(error.message, `matrix_${status}`);
  }
});

const owner = {
  issuer: "https://mas.example/",
  subject: "owner-subject",
  principal: "15400000-0000-4000-8000-000000000001",
};
const assistant = "15400000-0000-4000-8000-000000000002";
const agentPrincipal = "15400000-0000-4000-8000-000000000003";
const foreignAssistant = "15400000-0000-4000-8000-000000000004";
const requestId = "15400000-0000-4000-8000-000000000005";
const check = { handle: "hello", available: true, code: null };
const lookup = { handle: "hello", state: "assigned", principal: owner.principal, kind: "human", generation: 1, matrixUser: null };
const claim = { handle: "hello", state: "assigned", principal: owner.principal, generation: 1 };
const current = { handle: "hello", generation: 1 };
const rename = { handle: "hello_there", state: "assigned", principal: owner.principal, generation: 1, previous: "hello" };

function fixture(options: {
  projection?: unknown;
  check?: unknown;
  lookup?: unknown;
  claim?: unknown;
  current?: unknown;
  rename?: unknown;
  error?: MatrixAuthorityError;
} = {}) {
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const handle = matrixAliasDirectory(async (name, args) => {
    calls.push({ name, args });
    if (options.error && name !== "matrix_agents_projection") throw options.error;
    if (name === "matrix_agents_projection") return Object.hasOwn(options, "projection")
      ? options.projection
      : [{ id: assistant, principal: agentPrincipal, status: "active" }];
    if (name === "alias_directory_check") return options.check ?? check;
    if (name === "alias_directory_lookup") return options.lookup ?? lookup;
    if (name === "alias_claim") return options.claim ?? claim;
    if (name === "alias_of") return Object.hasOwn(options, "current") ? options.current : current;
    if (name === "alias_rename") return options.rename ?? rename;
    throw new Error(`unexpected ${name}`);
  });
  return { calls, handle };
}

async function status(promise: Promise<unknown>): Promise<number> {
  try {
    await promise;
    return 200;
  } catch (error) {
    assert.ok(error instanceof MatrixAuthorityError, String(error));
    return error.status;
  }
}

test("a human alias check, lookup, and claim name only the MAS-resolved owner", async () => {
  const f = fixture();
  assert.deepEqual(await f.handle(owner, { kind: "alias", action: "check" }, { handle: "hello" }), check);
  assert.deepEqual(await f.handle(owner, { kind: "alias", action: "lookup" }, { handle: "hello" }), lookup);
  assert.deepEqual(await f.handle(owner, { kind: "alias", action: "claim" }, { handle: "hello", requestId }), claim);
  assert.deepEqual(f.calls, [
    { name: "alias_directory_check", args: { p_owner: owner.principal, p_handle: "hello", p_kind: "human" } },
    { name: "alias_directory_lookup", args: { p_owner: owner.principal, p_handle: "hello" } },
    { name: "alias_claim", args: { p_owner: owner.principal, p_target: owner.principal, p_handle: "hello", p_request: requestId } },
  ]);
});

test("an owned active assistant selects only its projection principal and derives agent kind", async () => {
  const f = fixture({ check: { ...check, handle: "hello_bot" }, claim: { ...claim, handle: "hello_bot", principal: agentPrincipal } });
  assert.deepEqual(await f.handle(owner, { kind: "alias", action: "check" }, { handle: "hello_bot", assistantId: assistant }), { ...check, handle: "hello_bot" });
  assert.deepEqual(await f.handle(owner, { kind: "alias", action: "claim" }, { handle: "hello_bot", requestId, assistantId: assistant }),
    { ...claim, handle: "hello_bot", principal: agentPrincipal });
  assert.deepEqual(f.calls, [
    { name: "matrix_agents_projection", args: { p_owner: owner.principal } },
    { name: "alias_directory_check", args: { p_owner: owner.principal, p_handle: "hello_bot", p_kind: "agent" } },
    { name: "matrix_agents_projection", args: { p_owner: owner.principal } },
    { name: "alias_claim", args: { p_owner: owner.principal, p_target: agentPrincipal, p_handle: "hello_bot", p_request: requestId } },
  ]);
});

test("current derives the human or owned active assistant target before its alias projection", async () => {
  const human = fixture();
  assert.deepEqual(await human.handle(owner, { kind: "alias", action: "current" }, {}), current);
  assert.deepEqual(human.calls, [
    { name: "alias_of", args: { p_principal: owner.principal } },
  ]);
  const agent = fixture({ current: { handle: "hello_bot", generation: 2 } });
  assert.deepEqual(await agent.handle(owner, { kind: "alias", action: "current" }, { assistantId: assistant }), { handle: "hello_bot", generation: 2 });
  assert.deepEqual(agent.calls, [
    { name: "matrix_agents_projection", args: { p_owner: owner.principal } },
    { name: "alias_of", args: { p_principal: agentPrincipal } },
  ]);
  const absent = fixture({ current: null });
  assert.equal(await absent.handle(owner, { kind: "alias", action: "current" }, {}), null);
  assert.deepEqual(absent.calls, [{ name: "alias_of", args: { p_principal: owner.principal } }]);
});

test("lookup has no assistant selector, and authority-shaped input is refused before every RPC", async () => {
  const wrongBodies: Array<["check" | "lookup" | "claim", unknown]> = [
    ["check", { handle: "hello", owner: owner.principal }],
    ["check", { handle: "hello", target: agentPrincipal }],
    ["check", { handle: "hello", principal: owner.principal }],
    ["check", { handle: "hello", kind: "agent" }],
    ["lookup", { handle: "hello", assistantId: assistant }],
    ["lookup", { handle: "hello", operator: "admin" }],
    ["claim", { handle: "hello", requestId, owner: owner.principal }],
    ["claim", { handle: "hello", requestId, target: agentPrincipal }],
    ["claim", { handle: "hello", requestId, principal: owner.principal }],
    ["claim", { handle: "hello", requestId, kind: "agent" }],
    ["claim", { handle: "hello", requestId, operator: "admin" }],
  ];
  for (const [action, body] of wrongBodies) {
    const f = fixture();
    assert.equal(await status(f.handle(owner, { kind: "alias", action }, body)), 400, action);
    assert.equal(f.calls.length, 0, `${action} does not reach the directory`);
  }
});

test("only exact bounded request records and UUIDs are accepted", async () => {
  const bodies: Array<["check" | "lookup" | "claim", unknown]> = [
    ["check", null], ["check", {}], ["check", { handle: "" }], ["check", { handle: "x".repeat(34) }],
    ["check", { handle: "hello", assistantId: "not-a-uuid" }],
    ["lookup", {}], ["lookup", { handle: 1 }], ["lookup", { handle: "x".repeat(34) }],
    ["claim", { handle: "hello" }], ["claim", { requestId }], ["claim", { handle: "hello", requestId: "not-a-uuid" }],
    ["claim", { handle: "hello", requestId, assistantId: "not-a-uuid" }],
  ];
  for (const [action, body] of bodies) {
    const f = fixture();
    assert.equal(await status(f.handle(owner, { kind: "alias", action }, body)), 400);
    assert.equal(f.calls.length, 0);
  }
  for (const input of [null, { assistantId: "not-a-uuid" }, { owner: owner.principal }, { target: agentPrincipal }, { assistantId: assistant, extra: true }]) {
    const f = fixture();
    assert.equal(await status(f.handle(owner, { kind: "alias", action: "current" }, input)), 400);
    assert.equal(f.calls.length, 0);
  }
});

test("unknown, retired, and foreign assistants all resolve as not found", async () => {
  const projections: unknown[] = [
    [],
    [{ id: assistant, principal: agentPrincipal, status: "retired" }],
    [{ id: foreignAssistant, principal: agentPrincipal, status: "active" }],
  ];
  for (const projection of projections) {
    const f = fixture({ projection });
    assert.equal(await status(f.handle(owner, { kind: "alias", action: "claim" }, { handle: "hello_bot", requestId, assistantId: assistant })), 404);
    assert.deepEqual(f.calls, [{ name: "matrix_agents_projection", args: { p_owner: owner.principal } }]);
  }
  for (const projection of projections) {
    const f = fixture({ projection });
    assert.equal(await status(f.handle(owner, { kind: "alias", action: "current" }, { assistantId: assistant })), 404);
    assert.deepEqual(f.calls, [{ name: "matrix_agents_projection", args: { p_owner: owner.principal } }]);
  }
});

test("a malformed assistant projection fails closed rather than selecting a target", async () => {
  for (const projection of [null, {}, [{ id: assistant, principal: agentPrincipal }], [{ id: "bad", principal: agentPrincipal, status: "active" }],
    [{ id: assistant, principal: "bad", status: "active" }], [{ id: assistant, principal: agentPrincipal, status: "lost" }]]) {
    const f = fixture({ projection });
    assert.equal(await status(f.handle(owner, { kind: "alias", action: "check" }, { handle: "hello_bot", assistantId: assistant })), 503);
    assert.deepEqual(f.calls, [{ name: "matrix_agents_projection", args: { p_owner: owner.principal } }]);
  }
});

test("the caller's request UUID is passed unchanged and the registry replay response is preserved", async () => {
  const stable = "15400000-0000-4000-8000-0000000000AA";
  const f = fixture({ claim: { ...claim, replayed: true } });
  const input = { handle: "hello", requestId: stable };
  assert.deepEqual(await f.handle(owner, { kind: "alias", action: "claim" }, input), { ...claim, replayed: true });
  assert.deepEqual(await f.handle(owner, { kind: "alias", action: "claim" }, input), { ...claim, replayed: true });
  assert.deepEqual(f.calls.map((call) => call.args.p_request), [stable, stable]);
});

test("closed policy, conflict, and registry unavailable errors are preserved", async () => {
  for (const code of [403, 409, 503] as const) {
    const f = fixture({ error: new MatrixAuthorityError(code) });
    assert.equal(await status(f.handle(owner, { kind: "alias", action: "claim" }, { handle: "hello", requestId })), code);
  }
  const broken = fixture({ check: { ...check, internal_reason: "do not return this" } });
  assert.equal(await status(broken.handle(owner, { kind: "alias", action: "check" }, { handle: "hello" })), 503);
});

test("only the documented public directory result shapes can succeed", async () => {
  const malformed: Array<["check" | "lookup" | "claim", unknown, unknown]> = [
    ["check", { handle: "hello" }, { handle: "hello", available: true, code: "alias_unavailable" }],
    ["lookup", { handle: "hello" }, { handle: "hello", state: "assigned", principal: owner.principal, kind: "human", generation: 1 }],
    ["lookup", { handle: "hello" }, { handle: "hello", state: "available", principal: owner.principal }],
    ["claim", { handle: "hello", requestId }, { handle: "hello", state: "assigned", principal: owner.principal, generation: 0 }],
  ];
  for (const [action, input, output] of malformed) {
    const f = fixture({ [action]: output });
    assert.equal(await status(f.handle(owner, { kind: "alias", action }, input)), 503);
  }
  for (const output of [{}, { handle: "HELLO", generation: 1 }, { handle: "hello", generation: 0 },
    { handle: "hello", generation: 1, principal: owner.principal }]) {
    const f = fixture({ current: output });
    assert.equal(await status(f.handle(owner, { kind: "alias", action: "current" }, {})), 503);
  }
});

test("current preserves RPC failure rather than mistaking it for an absent alias", async () => {
  const f = fixture({ error: new MatrixAuthorityError(503) });
  assert.equal(await status(f.handle(owner, { kind: "alias", action: "current" }, {})), 503);
  assert.deepEqual(f.calls, [{ name: "alias_of", args: { p_principal: owner.principal } }]);
});

test("checks and lookups count against the signed-in owner: a spent budget keeps its 429 and seconds", async () => {
  for (const [action, input] of [["check", { handle: "hello" }], ["lookup", { handle: "hello" }]] as const) {
    const f = fixture({ error: new MatrixAuthorityError(429, undefined, 42) });
    const refusal = await f.handle(owner, { kind: "alias", action }, input).then(() => null, (error: unknown) => error);
    assert.ok(refusal instanceof MatrixAuthorityError, action);
    assert.equal(refusal.status, 429, action);
    assert.equal(refusal.retryAfterSeconds, 42, `${action} keeps the database's seconds to wait`);
    assert.deepEqual(f.calls.map((call) => call.args.p_owner), [owner.principal], `${action} names only the MAS-resolved owner`);
  }
});

test("a request is accepted once its input is valid, before any directory RPC, and never when it is malformed", async () => {
  for (const [action, input] of [["check", { handle: "hello" }], ["check", { handle: "hello_bot", assistantId: assistant }],
    ["lookup", { handle: "hello" }], ["current", {}], ["claim", { handle: "hello", requestId }]] as const) {
    const f = fixture();
    const seen: number[] = [];
    await f.handle(owner, { kind: "alias", action }, input, () => { seen.push(f.calls.length); });
    assert.deepEqual(seen, [0], `${action} is accepted exactly once, before its first RPC`);
  }
  for (const [action, input] of [["check", { handle: "" }], ["lookup", { handle: "hello", assistantId: assistant }],
    ["current", { owner: owner.principal }], ["claim", { handle: "hello" }]] as const) {
    const f = fixture();
    let accepted = 0;
    assert.equal(await status(f.handle(owner, { kind: "alias", action }, input, () => { accepted += 1; })), 400);
    assert.equal(accepted, 0, `a malformed ${action} is never accepted`);
  }
});

test("the directory's own refusals keep their reason: a closed policy, and a rename's wait of up to 30 days", () => {
  const closed = matrixAliasRpcError({ code: "42501", message: "alias_claims_closed" });
  assert.equal(closed.status, 403);
  assert.equal(closed.reason, "alias_claims_closed");
  assert.equal(matrixAliasRpcError({ code: "42501", message: "alias_denied" }).reason, undefined, "a denial stays a bare 403");
  const soon = matrixAliasRpcError({ code: "PT429", message: "alias_rename_too_soon", details: String(30 * 86400) });
  assert.equal(soon.status, 429);
  assert.equal(soon.reason, "alias_rename_too_soon");
  assert.equal(soon.retryAfterSeconds, 30 * 86400, "longer than a day, unlike a budget's wait");
  for (const error of [{}, { details: "0" }, { details: "soon" }, { details: String(40 * 86400) }]) {
    assert.equal(matrixAliasRpcError({ code: "PT429", message: "alias_rename_too_soon", ...error }).retryAfterSeconds, 31 * 86400,
      `an unreadable wait (${JSON.stringify(error)}) is the longest one, never a shorter promise`);
  }
  const budget = matrixAliasRpcError({ code: "PT429", message: "alias_rate_limited", details: "42" });
  assert.equal(budget.retryAfterSeconds, 42);
  assert.equal(budget.reason, undefined, "a spent check budget is not a rename wait");
});

test("a rename names the MAS-resolved owner, the selected target, the handle shown and the new one", async () => {
  const human = fixture();
  assert.deepEqual(await human.handle(owner, { kind: "alias", action: "rename" }, { handle: "hello_there", from: "hello", requestId }), rename);
  assert.deepEqual(human.calls, [
    { name: "alias_rename", args: { p_owner: owner.principal, p_target: owner.principal, p_from: "hello", p_handle: "hello_there", p_request: requestId } },
  ]);
  const renamed = { ...rename, handle: "hello_there_bot", principal: agentPrincipal, previous: "hello_bot" };
  const agent = fixture({ rename: renamed });
  assert.deepEqual(await agent.handle(owner, { kind: "alias", action: "rename" },
    { handle: "hello_there_bot", from: "hello_bot", requestId, assistantId: assistant }), renamed);
  assert.deepEqual(agent.calls, [
    { name: "matrix_agents_projection", args: { p_owner: owner.principal } },
    { name: "alias_rename", args: { p_owner: owner.principal, p_target: agentPrincipal, p_from: "hello_bot", p_handle: "hello_there_bot", p_request: requestId } },
  ]);
  const replay = fixture({ rename: { ...rename, replayed: true } });
  assert.deepEqual(await replay.handle(owner, { kind: "alias", action: "rename" }, { handle: "hello_there", from: "hello", requestId }),
    { ...rename, replayed: true });
});

test("a rename accepts only its exact record, before any RPC", async () => {
  for (const body of [null, {}, { handle: "hello_there", requestId }, { from: "hello", requestId }, { handle: "hello_there", from: "hello" },
    { handle: "hello_there", from: "hello", requestId: "not-a-uuid" }, { handle: "hello_there", from: "", requestId },
    { handle: "hello_there", from: "x".repeat(34), requestId }, { handle: "hello_there", from: "hello", requestId, assistantId: "bad" },
    { handle: "hello_there", from: "hello", requestId, owner: owner.principal }, { handle: "hello_there", from: "hello", requestId, target: agentPrincipal },
    { handle: "hello_there", from: "hello", requestId, kind: "agent" }]) {
    const f = fixture();
    let accepted = 0;
    assert.equal(await status(f.handle(owner, { kind: "alias", action: "rename" }, body, () => { accepted += 1; })), 400, JSON.stringify(body));
    assert.deepEqual([f.calls.length, accepted], [0, 0]);
  }
  const unknown = fixture({ projection: [] });
  assert.equal(await status(unknown.handle(owner, { kind: "alias", action: "rename" },
    { handle: "hello_there_bot", from: "hello_bot", requestId, assistantId: assistant })), 404, "only an owned, active assistant");
  assert.deepEqual(unknown.calls.map(call => call.name), ["matrix_agents_projection"]);
});

test("only a whole rename result succeeds: the new handle, the one it replaced, and nothing private", async () => {
  for (const output of [{ ...rename, previous: undefined }, { ...rename, previous: "hello_there" }, { ...rename, previous: "Hello" },
    { ...rename, generation: 0 }, { ...rename, state: "held_unassigned" }, { ...rename, replayed: false }, { ...rename, holder: owner.principal },
    { handle: "hello_there", state: "assigned", principal: owner.principal, generation: 1 }]) {
    const f = fixture({ rename: output });
    assert.equal(await status(f.handle(owner, { kind: "alias", action: "rename" }, { handle: "hello_there", from: "hello", requestId })), 503,
      JSON.stringify(output));
  }
});
