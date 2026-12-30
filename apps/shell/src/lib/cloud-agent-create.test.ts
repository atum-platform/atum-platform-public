import assert from "node:assert/strict";
import { test } from "node:test";

import { AGENT_CREATE_OWNER_DEVICE, cloudAgentCreate } from "./cloud-agent-create.ts";
import { MatrixAuthorityError, type DomainIdentity, type MatrixAgentLifecycleDomain, type MatrixRefusalReason, type Rpc } from "./matrix-authority.ts";

const owner: DomainIdentity = { issuer: "https://mas.test/", subject: "OWNER", principal: "2c200000-0000-4000-8000-000000000001" };
const requestId = "2c200000-0000-4000-8000-000000000002";
const agentA = "2c200000-0000-4000-8000-0000000000a1";
const agentB = "2c200000-0000-4000-8000-0000000000a2";
const input = { requestId, displayName: "Alfred", disclosureVersion: 3 };

const refusal = (reason: MatrixRefusalReason | undefined, status: 400 | 403 | 409 | 503 = 503) =>
  new MatrixAuthorityError(status, undefined, undefined, undefined, reason);

interface Script {
  capability?: unknown | Error;
  begin?: unknown | Error;
  resume?: unknown | Error;
  prior?: boolean | Error;
}

function fixture(script: Script = {}, enabled = true) {
  const calls: string[] = [];
  const operations: unknown[] = [];
  const reports: Array<{ event: string; fields: unknown }> = [];
  let plainRuns = 0;
  const rpc: Rpc = async (name) => {
    if (name !== "agent_home_cloud_only_status") calls.push(name);
    if (name === "mobile_agent_lifecycle_resume") {
      if (script.prior instanceof Error) throw script.prior;
      if (script.prior) return { requestId };
      throw new MatrixAuthorityError(404);
    }
    if (name === "agent_home_cloud_only_status") return { enabled: false };
    throw new Error(`unexpected RPC ${name}`);
  };
  const lifecycle: MatrixAgentLifecycleDomain = {
    async capability() {
      calls.push("capability");
      if (script.capability instanceof Error) throw script.capability;
      return script.capability ?? { profile: "atum.agent-lifecycle/1", available: true, disclosureVersion: 3 };
    },
    async operation(_owner, body) {
      operations.push(body);
      const operation = (body as { operation: string }).operation;
      calls.push(operation);
      const value = operation === "resume" ? script.resume : script.begin;
      if (value instanceof Error) throw value;
      return value ?? { state: "creating_room", assistant: { answering: "local" } };
    },
  };
  const create = cloudAgentCreate(rpc, lifecycle, { enabled: () => enabled, report: (event, fields) => reports.push({ event, fields }) });
  const plain = async () => { plainRuns += 1; calls.push("plain"); return { id: "assistant", principal: agentA, matrixUser: "@a:test" }; };
  return { create, calls, operations, reports, plain, plainRuns: () => plainRuns };
}

test("cloud off: today's creation only, nothing asked of the lifecycle, no field", async () => {
  const f = fixture({}, false);
  assert.deepEqual(await f.create.create(owner, input, f.plain), { id: "assistant", principal: agentA, matrixUser: "@a:test" });
  assert.deepEqual(f.calls, ["plain"]);
});

test("an eligible account: the lifecycle begins first with the creation device, then today's creation replays the same agent", async () => {
  const f = fixture({ begin: { state: "creating_room", assistant: { answering: "local" } } });
  const result = await f.create.create(owner, input, f.plain);
  assert.deepEqual(result, { id: "assistant", principal: agentA, matrixUser: "@a:test", cloud_placement: "pending_trust" });
  assert.deepEqual(f.calls, ["mobile_agent_lifecycle_resume", "capability", "begin", "plain"]);
  assert.deepEqual(f.operations, [{ operation: "begin", requestId, displayName: "Alfred", ownerDevice: AGENT_CREATE_OWNER_DEVICE, disclosureVersion: 3 }]);
  assert.equal(f.plainRuns(), 1);
});

test("the controller already trusted the enrollment: the response says placed", async () => {
  const f = fixture({ begin: { state: "ready", assistant: { answering: "cloud" } } });
  assert.equal((await f.create.create(owner, input, f.plain)).cloud_placement, "placed");
});

test("no access: Mac-run, says why, and the lifecycle never began", async () => {
  const f = fixture({ capability: { available: false, reason: "entitlement_required", disclosureVersion: 3 } });
  const result = await f.create.create(owner, input, f.plain);
  assert.equal(result.cloud_placement, "no_access");
  assert.ok(!f.calls.includes("begin"));
  assert.equal(f.plainRuns(), 1);
});

test("no seat: Mac-run with capacity", async () => {
  const f = fixture({ capability: { available: false, reason: "capacity_unavailable" } });
  assert.equal((await f.create.create(owner, input, f.plain)).cloud_placement, "capacity");
  assert.ok(!f.calls.includes("begin"));
});

test("a seat taken between the check and the enrollment: still Mac-run, the agent is made once", async () => {
  const f = fixture({ begin: refusal("capacity_unavailable") });
  const result = await f.create.create(owner, input, f.plain);
  assert.equal(result.cloud_placement, "capacity");
  assert.equal(f.plainRuns(), 1);
  assert.deepEqual(f.reports.map(report => report.event), ["refused"]);
});

test("a disclosure other than the active one is never accepted for the person", async () => {
  const f = fixture({ capability: { available: true, disclosureVersion: 4 } });
  const result = await f.create.create(owner, input, f.plain);
  assert.equal(result.cloud_placement, "consent_mismatch");
  assert.ok(!f.calls.includes("begin"));
  assert.equal(f.plainRuns(), 1);
});

test("a retired disclosure at the enrollment is consent_mismatch too", async () => {
  const f = fixture({ begin: refusal("consent_required", 403) });
  assert.equal((await f.create.create(owner, input, f.plain)).cloud_placement, "consent_mismatch");
});

test("reasons with nothing honest to say (not offered, limit, unavailable) are plain creation without a field", async () => {
  for (const reason of ["not_offered", "limit", "unavailable"]) {
    const f = fixture({ capability: { available: false, reason } });
    const result = await f.create.create(owner, input, f.plain);
    assert.ok(!("cloud_placement" in result), reason);
    assert.equal(f.plainRuns(), 1);
  }
});

test("the lifecycle's stricter name check defers to the database's verdict (today's creation)", async () => {
  const f = fixture({ begin: refusal(undefined, 400) });
  const result = await f.create.create(owner, input, f.plain);
  assert.ok(!("cloud_placement" in result));
  assert.equal(f.plainRuns(), 1);
});

test("a failure that is not a refusal is never turned into a Mac-run agent: it throws and the same request resumes", async () => {
  const f = fixture({ begin: refusal(undefined, 503) });
  await assert.rejects(f.create.create(owner, input, f.plain), (error: unknown) => error instanceof MatrixAuthorityError && error.status === 503);
  assert.equal(f.plainRuns(), 0);
  const g = fixture({ prior: refusal(undefined, 503) });
  await assert.rejects(g.create.create(owner, input, g.plain));
  assert.equal(g.plainRuns(), 0);
  assert.ok(!g.calls.includes("capability"));
});

test("a repeat of a request that was placed resumes it whatever the account looks like now", async () => {
  const f = fixture({ prior: true, capability: { available: false, reason: "capacity_unavailable" },
    resume: { state: "ready", assistant: { answering: "cloud" } } });
  const result = await f.create.create(owner, input, f.plain);
  assert.equal(result.cloud_placement, "placed");
  assert.deepEqual(f.operations, [{ operation: "resume", requestId }]);
  assert.ok(!f.calls.includes("capability"));
});

test("a resumed request that is refused again is Mac-run and says so", async () => {
  const f = fixture({ prior: true, resume: refusal("capacity_unavailable") });
  assert.equal((await f.create.create(owner, input, f.plain)).cloud_placement, "capacity");
});

test("a failing report never changes the answer", async () => {
  const rpc: Rpc = async name => { if (name === "agent_home_cloud_only_status") return { enabled: false }; throw new MatrixAuthorityError(404); };
  const lifecycle: MatrixAgentLifecycleDomain = { capability: async () => ({ available: true, disclosureVersion: 3 }),
    operation: async () => ({ assistant: { answering: "cloud" } }) };
  const create = cloudAgentCreate(rpc, lifecycle, { enabled: () => true, report: () => { throw new Error("log down"); } });
  assert.equal((await create.create(owner, input, async () => ({ principal: agentA }))).cloud_placement, "placed");
});

// --- carry forward (GET /agents) -------------------------------------------------------------------------------

const row = (principal: string, extra: Record<string, unknown> = {}) => ({ principal, status: "active", is_default: false, answering: "local", ...extra });
const trusted = (agent: string, extra: Record<string, unknown> = {}) => ({ kind: "cloud", agentPrincipal: agent, ownerDevice: AGENT_CREATE_OWNER_DEVICE, state: "active", trust: "trusted", ...extra });

function carry(enrollments: unknown[], options: { enabled?: boolean; failSwitch?: boolean; hang?: boolean } = {}) {
  const switched: Array<Record<string, unknown>> = [];
  const rpc: Rpc = async (name, args) => {
    if (name === "cloud_enrollments_list") {
      if (options.hang) return new Promise(() => {});
      return { enrollments };
    }
    if (name === "matrix_agent_set_answering_mode") {
      switched.push(args);
      if (options.failSwitch) throw new Error("answering_conflict");
      return { mode: "cloud" };
    }
    if (name === "agent_home_cloud_only_status") return { enabled: false };
    throw new Error(`unexpected RPC ${name}`);
  };
  const create = cloudAgentCreate(rpc, { capability: async () => ({}), operation: async () => ({}) }, { enabled: () => options.enabled !== false });
  return { create, switched };
}

test("waiting(): active non-default rows can require cloud recovery", () => {
  const { create } = carry([]);
  assert.equal(create.waiting([row(agentA)]), true);
  assert.equal(create.waiting([row(agentA, { is_default: true })]), false);
  assert.equal(create.waiting([row(agentA, { answering: "cloud" })]), true);
  assert.equal(create.waiting([row(agentA, { status: "retired" })]), false);
  assert.equal(create.waiting("not a list"), false);
  assert.equal(carry([], { enabled: false }).create.waiting([row(agentA)]), false);
});

test("carryForward switches exactly the agents this flow placed once the controller trusted them", async () => {
  const { create, switched } = carry([
    trusted(agentA),
    trusted(agentB, { ownerDevice: "iPhone 15" }),
  ]);
  assert.equal(await create.carryForward(owner, [row(agentA), row(agentB)]), true);
  assert.deepEqual(switched, [{ p_owner: owner.principal, p_agent: agentA, p_mode: "cloud", p_expected: "local" }]);
});

test("carryForward leaves a pending enrollment, a revoked one, the default agent and an agent already in the cloud alone", async () => {
  for (const enrollment of [trusted(agentA, { state: "provisioning" }), trusted(agentA, { trust: "pending" }),
    trusted(agentA, { kind: "owner_reader" }), trusted(agentA, { state: "revoked" })]) {
    const { create, switched } = carry([enrollment]);
    assert.equal(await create.carryForward(owner, [row(agentA)]), false);
    assert.deepEqual(switched, []);
  }
  const { create, switched } = carry([trusted(agentA)]);
  assert.equal(await create.carryForward(owner, [row(agentA, { is_default: true }), row(agentA, { answering: "cloud" })]), false);
  assert.deepEqual(switched, []);
});

test("carryForward never fails a read: a refused switch, a dead list and a hung list all return quietly", async () => {
  const refused = carry([trusted(agentA)], { failSwitch: true });
  assert.equal(await refused.create.carryForward(owner, [row(agentA)]), true);
  const hung = carry([trusted(agentA)], { hang: true });
  assert.equal(await hung.create.carryForward(owner, [row(agentA)], { timeoutMs: 20 }), false);
  const dead = cloudAgentCreate(async () => { throw new Error("db down"); }, { capability: async () => ({}), operation: async () => ({}) }, { enabled: () => true });
  assert.equal(await dead.carryForward(owner, [row(agentA)]), false);
});

test("carryForward does nothing, and asks nothing, when the cloud is off", async () => {
  const { create, switched } = carry([trusted(agentA)], { enabled: false });
  assert.equal(await create.carryForward(owner, [row(agentA)]), false);
  assert.deepEqual(switched, []);
});
