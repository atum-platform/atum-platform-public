import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import { credentialDigest } from "./cloud-execution-authority.ts";
import { matrixCloudController } from "./matrix-cloud-controller.ts";
import type { MasAuthority, Rpc } from "./matrix-authority.ts";

const controller = "22800000-0000-4000-8000-000000000001";
const executor = "22800000-0000-4000-8000-000000000002";
const owner = "22800000-0000-4000-8000-000000000003";
const agent = "22800000-0000-4000-8000-000000000004";
const issuer = "https://mas.test/";
const token = "j".repeat(43);
const pack = new URL("../../../../spec/scheduled-jobs/v1/fixtures/", import.meta.url);
const read = (name: string) => JSON.parse(readFileSync(new URL(name, pack), "utf8"));
const snapshot = read("controller-jobs.snapshot.json");
const resolveRequest = read("controller-job-resolve.request.json");
const definition = read("controller-job-definition.response.json");
const { profile: _definitionProfile, agentPrincipal: _definitionAgent, ...definitionBody } = definition;
const leaseToken = "22800000-0000-4000-8000-000000000006";
const armId = "22800000-0000-4000-8000-000000000007";
const managedSnapshot = {
  ...snapshot,
  profile: "atum.controller-jobs/2",
  jobs: snapshot.jobs.map((job: Record<string, unknown>) => ({ ...job,
    executionGeneration: 1, clockState: "external",
    arm: { armId, executionGeneration: 1, occurrenceAt: 1_799_999_000_000,
      nextTrigger: "manual", catchupWindowMs: 7_200_000, state: "armed", claimExpiresAt: null } })),
};
const claimedFire = {
  profile: "atum.controller-job-fire/1", operation: "claimed", agentPrincipal: agent,
  fire: { ...definitionBody, arm: { armId, executionGeneration: 1, occurrenceAt: 1_799_999_000_000,
    nextTrigger: "manual", catchupWindowMs: 7_200_000, state: "claimed", claimExpiresAt: 1_800_000_000_000 } },
};

function request(path: "jobs" | "jobs/resolve" | "jobs/reconcile" | "jobs/fire", value?: unknown, query = "") {
  const method = value === undefined ? "GET" : "POST";
  return new Request(`https://api.test/api/matrix/v1/cloud/controller/executors/${executor}/${path}${query}`, {
    method,
    headers: {
      authorization: `Bearer ${token}`,
      "x-atum-controller": controller,
      ...(method === "POST" ? { "content-type": "application/json" } : {}),
    },
    ...(value === undefined ? {} : { body: JSON.stringify(value) }),
  });
}

function fixture() {
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const state: { snapshot: unknown; definition: unknown; fire: unknown; status: "active" | "locked" | "deactivated"; allowed: boolean } = {
    snapshot,
    definition,
    fire: claimedFire,
    status: "active",
    allowed: true,
  };
  const rpc: Rpc = async (name, args) => {
    calls.push({ name, args });
    if (name === "cloud_controller_mas_binding") return {
      kind: "cloud", issuer, ownerPrincipal: owner, agentPrincipal: agent,
      masUser: "AGENT", ownerMasUser: "OWNER", deviceId: "CLOUD",
    };
    if (name === "cloud_controller_agent_jobs") return state.snapshot;
    if (name === "cloud_controller_agent_job_definition") return state.definition;
    if (name === "cloud_controller_agent_job_reconcile") return state.snapshot;
    if (name === "cloud_controller_agent_job_fire") return state.fire;
    throw new Error(`unexpected RPC ${name}`);
  };
  const mas: MasAuthority = {
    introspect: async () => { throw new Error("unused"); },
    agentUser: async () => { throw new Error("unused"); },
    session: async () => { throw new Error("unused"); },
    userStatus: async ({ masUser }) => {
      calls.push({ name: `status:${masUser}`, args: {} });
      return state.status;
    },
  };
  return { state, calls, handle: matrixCloudController({ issuer }, mas, rpc, () => true, () => state.allowed) };
}

test("controller reads the projection-only native job feed after live participant checks", async () => {
  const f = fixture();
  const response = await f.handle(request("jobs"), ["executors", executor, "jobs"]);
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), snapshot);
  assert.deepEqual(f.calls, [
    { name: "cloud_controller_mas_binding", args: {
      p_controller: controller, p_executor: executor, p_credential_digest: credentialDigest(token),
    } },
    { name: "status:OWNER", args: {} },
    { name: "status:AGENT", args: {} },
    { name: "cloud_controller_agent_jobs", args: {
      p_controller: controller, p_executor: executor, p_credential_digest: credentialDigest(token),
    } },
  ]);
});

test("controller resolves one exact immutable definition revision", async () => {
  const f = fixture();
  const response = await f.handle(request("jobs/resolve", resolveRequest), ["executors", executor, "jobs", "resolve"]);
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), definition);
  assert.deepEqual(f.calls.at(-1), { name: "cloud_controller_agent_job_definition", args: {
    p_controller: controller,
    p_executor: executor,
    p_credential_digest: credentialDigest(token),
    p_input: resolveRequest,
  } });
});

test("controller reconciles durable arms and claims one fire under the current lease", async () => {
  const reconcile = fixture();
  reconcile.state.snapshot = managedSnapshot;
  const reconcileRequest = { profile: "atum.controller-job-reconcile/1", operation: "reconcile", leaseToken };
  const reconciled = await reconcile.handle(request("jobs/reconcile", reconcileRequest),
    ["executors", executor, "jobs", "reconcile"]);
  assert.equal(reconciled.status, 200);
  assert.deepEqual(await reconciled.json(), managedSnapshot);
  assert.deepEqual(reconcile.calls.at(-1), { name: "cloud_controller_agent_job_reconcile", args: {
    p_controller: controller, p_executor: executor, p_credential_digest: credentialDigest(token), p_input: reconcileRequest,
  } });

  const fire = fixture();
  const fireRequest = { profile: "atum.controller-job-fire/1", operation: "claim", leaseToken };
  const claimed = await fire.handle(request("jobs/fire", fireRequest), ["executors", executor, "jobs", "fire"]);
  assert.equal(claimed.status, 200);
  assert.deepEqual(await claimed.json(), claimedFire);
  assert.deepEqual(fire.calls.at(-1), { name: "cloud_controller_agent_job_fire", args: {
    p_controller: controller, p_executor: executor, p_credential_digest: credentialDigest(token), p_input: fireRequest,
  } });
});

test("job provider writes reject forged arm and lease fields before authority lookup", async () => {
  const malformed = [
    ["jobs/reconcile", { profile: "atum.controller-job-reconcile/1", operation: "reconcile", leaseToken, agentPrincipal: agent }],
    ["jobs/fire", { profile: "atum.controller-job-fire/1", operation: "claim", leaseToken: "bad" }],
    ["jobs/fire", { profile: "atum.controller-job-fire/1", operation: "complete", leaseToken,
      armId, occurrenceId: null, outcome: "queued" }],
  ] as const;
  for (const [path, body] of malformed) {
    const f = fixture();
    const response = await f.handle(request(path, body), ["executors", executor, "jobs", path.split("/")[1]!]);
    assert.equal(response.status, 400);
    assert.deepEqual(f.calls, []);
  }
});

test("job routes reject malformed input before authority lookup", async () => {
  for (const input of [
    { ...resolveRequest, ownerPrincipal: owner },
    { ...resolveRequest, jobId: "../escape" },
    { ...resolveRequest, definitionRevision: 0 },
    { ...resolveRequest, definitionDigest: "a".repeat(63) },
  ]) {
    const f = fixture();
    const response = await f.handle(request("jobs/resolve", input), ["executors", executor, "jobs", "resolve"]);
    assert.equal(response.status, 400);
    assert.deepEqual(f.calls, []);
  }
  const query = fixture();
  assert.equal((await query.handle(request("jobs", undefined, "?owner=forged"), ["executors", executor, "jobs"])).status, 400);
  assert.deepEqual(query.calls, []);
});

test("job output is closed, bound to the authenticated agent and cannot activate a clock", async () => {
  const invalidSnapshots = [
    { ...snapshot, agentPrincipal: owner },
    { ...snapshot, ownerPrincipal: owner },
    { ...snapshot, jobs: [snapshot.jobs[0], snapshot.jobs[0]] },
    { ...snapshot, jobs: [{ ...snapshot.jobs[0], executionGeneration: 1 }] },
    { ...snapshot, jobs: [{ ...snapshot.jobs[0], clockState: "armed" }] },
    { ...snapshot, jobs: [{ ...snapshot.jobs[0], runtime: { ...snapshot.jobs[0].runtime, nextOccurrenceAt: 1 } }] },
  ];
  for (const value of invalidSnapshots) {
    const f = fixture();
    f.state.snapshot = value;
    const response = await f.handle(request("jobs"), ["executors", executor, "jobs"]);
    assert.equal(response.status, 503, JSON.stringify(value).slice(0, 120));
  }
  for (const value of [{ ...definition, agentPrincipal: owner }, { ...definition, state: "running" }]) {
    const f = fixture();
    f.state.definition = value;
    const response = await f.handle(request("jobs/resolve", resolveRequest), ["executors", executor, "jobs", "resolve"]);
    assert.equal(response.status, 503);
  }
});

test("inactive participants and withdrawn controller policy fail before job reads", async () => {
  const locked = fixture();
  locked.state.status = "locked";
  assert.equal((await locked.handle(request("jobs"), ["executors", executor, "jobs"])).status, 403);
  assert.ok(!locked.calls.some((call) => call.name === "cloud_controller_agent_jobs"));

  const denied = fixture();
  denied.state.allowed = false;
  assert.equal((await denied.handle(request("jobs/resolve", resolveRequest), ["executors", executor, "jobs", "resolve"])).status, 403);
  assert.ok(!denied.calls.some((call) => call.name === "cloud_controller_agent_job_definition"));
});

test("explicit sweep activation passes through the strict jobs route", async () => {
  const f=fixture();
  const sweep=JSON.parse(readFileSync(new URL("../../../../spec/scheduled-jobs/v3/fixtures/sweep.snapshot.json",import.meta.url),"utf8"));
  f.state.snapshot=sweep;
  const value={profile:"atum.controller-job-reconcile/2",operation:"reconcile",leaseToken};
  const response=await f.handle(request("jobs/reconcile",value),["executors",executor,"jobs","reconcile"]);
  assert.equal(response.status,200);
  assert.deepEqual(await response.json(),sweep);
  assert.deepEqual(f.calls.at(-1)?.args.p_input,value);
  const invalid=await f.handle(request("jobs/reconcile",{...value,enabled:true}),["executors",executor,"jobs","reconcile"]);
  assert.equal(invalid.status,400);
});
