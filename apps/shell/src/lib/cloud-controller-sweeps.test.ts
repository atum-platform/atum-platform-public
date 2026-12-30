import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import { credentialDigest } from "./cloud-execution-authority.ts";
import { matrixCloudController } from "./matrix-cloud-controller.ts";
import { unavailable, type MasAuthority, type MatrixDiagnostics, type Rpc } from "./matrix-authority.ts";

const controller = "31600000-0000-4000-8000-000000000030";
const executor = "31600000-0000-4000-8000-000000000031";
const owner = "31600000-0000-4000-8000-000000000032";
const agent = "31600000-0000-4000-8000-000000000033";
const token = "s".repeat(43);
const issuer = "https://mas.test/";
const root = new URL("../../../../spec/agent-sweep/v1/fixtures/", import.meta.url);
const fixture = (name: string): any => JSON.parse(readFileSync(new URL(`${name}.json`, root), "utf8"));
const rootV11 = new URL("../../../../spec/agent-sweep/v1.1/fixtures/", import.meta.url);
const fixtureV11 = (name: string): any => JSON.parse(readFileSync(new URL(`${name}.json`, rootV11), "utf8"));
const rootV2 = new URL("../../../../spec/agent-sweep/v2/fixtures/", import.meta.url);
const fixtureV2 = (name: string): any => JSON.parse(readFileSync(new URL(`${name}.json`, rootV2), "utf8"));

function request(body: unknown, query = "") {
  return new Request(`https://api.test/api/matrix/v1/cloud/controller/executors/${executor}/sweeps${query}`, {
    method: "POST",
    headers: { authorization: `Bearer ${token}`, "x-atum-controller": controller, "content-type": "application/json" },
    body: JSON.stringify(body),
  });
}

function setup(result: unknown) {
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const diagnostics: Array<{ event: string; fields: Readonly<Record<string, string | boolean | number>> }> = [];
  const state = { result, status: "active" as "active" | "locked", allowed: true,
    failStatus: null as "OWNER" | "AGENT" | null };
  const rpc: Rpc = async (name, args) => {
    calls.push({ name, args });
    if (name === "cloud_controller_mas_binding") return {
      kind: "cloud", issuer, ownerPrincipal: owner, agentPrincipal: agent,
      masUser: "AGENT", ownerMasUser: "OWNER", deviceId: "CLOUD",
    };
    if (name === "cloud_controller_agent_sweep" || name === "cloud_controller_agent_sweep_v2") return state.result;
    if (name === "matrix_suspend_mas_participant") return true;
    throw new Error(name);
  };
  const mas: MasAuthority = {
    introspect: async () => { throw new Error("unused"); },
    session: async () => { throw new Error("unused"); },
    agentUser: async () => { throw new Error("unused"); },
    userStatus: async ({ masUser }) => {
      calls.push({ name: `status:${masUser}`, args: {} });
      if (state.failStatus === masUser) throw unavailable("mas_unavailable");
      return state.status;
    },
  };
  const report: MatrixDiagnostics = (event, fields) => { diagnostics.push({ event, fields }); };
  const sources = async () => ({ access: {} as any, admission: fixtureV2("claim.normal").admittedSources,
    gateRevision: 7 });
  return { calls, diagnostics, state, handle: matrixCloudController({ issuer }, mas, rpc, () => true,
    () => state.allowed, {}, undefined, undefined, undefined, report,
    undefined, undefined, undefined, undefined, undefined, sources) };
}

test("controller sweep claim is participant-checked and forwarded byte-for-byte", async () => {
  const body = fixture("claim.request"), f = setup(fixture("claim.claimed"));
  const response = await f.handle(request(body), ["executors", executor, "sweeps"]);
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), fixture("claim.claimed"));
  assert.deepEqual(f.calls, [
    { name: "cloud_controller_mas_binding", args: { p_controller: controller, p_executor: executor,
      p_credential_digest: credentialDigest(token) } },
    { name: "status:OWNER", args: {} },
    { name: "status:AGENT", args: {} },
    { name: "cloud_controller_agent_sweep", args: { p_controller: controller,
      p_credential_digest: credentialDigest(token), p_executor: executor, p_input: body } },
  ]);
});

test("controller sweep negotiates v1.1 and forwards server-derived warm-up identity", async () => {
  const body = fixtureV11("claim.request"), expected = fixtureV11("claim.warmup"), f = setup(expected);
  const response = await f.handle(request(body), ["executors", executor, "sweeps"]);
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), expected);
  assert.deepEqual(f.calls.at(-1), { name: "cloud_controller_agent_sweep", args: {
    p_controller: controller, p_credential_digest: credentialDigest(token), p_executor: executor, p_input: body,
  } });
});

test("controller sweep negotiates v2 only with a server-derived admitted source snapshot", async () => {
  const body = fixtureV2("claim.request"), expected = fixtureV2("claim.normal"), f = setup(expected);
  const response = await f.handle(request(body), ["executors", executor, "sweeps"]);
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), expected);
  assert.deepEqual(f.calls.at(-1), { name: "cloud_controller_agent_sweep_v2", args: {
    p_controller: controller,
    p_credential_digest: credentialDigest(token),
    p_executor: executor,
    p_input: body,
    p_admitted_sources: expected.admittedSources,
    p_gate_revision: 7,
  } });
  assert.equal(f.calls.filter(call => call.name === "cloud_controller_mas_binding").length, 2,
    "the controller binding is re-read after source projection");
});

test("controller sweep validates strict cloud dispatch and settlement unions", async () => {
  for (const [requestName, resultName] of [
    ["dispatch.request", "dispatch.cloud-managed"],
    ["settle.silent", "settlement.silent"],
    ["settle.offer", "settlement.offer"],
  ] as const) {
    const body = fixture(requestName), expected = fixture(resultName), f = setup(expected);
    const response = await f.handle(request(body), ["executors", executor, "sweeps"]);
    assert.equal(response.status, 200, requestName);
    assert.deepEqual(await response.json(), expected);
    assert.deepEqual(f.calls.at(-1), { name: "cloud_controller_agent_sweep", args: {
      p_controller: controller, p_credential_digest: credentialDigest(token), p_executor: executor, p_input: body,
    } });
  }
});

test("controller sweep forwards nudge release and both durable decisions", async () => {
  for (const resultName of ["release.released", "release.retired"] as const) {
    const body = fixtureV11("release.request"), expected = fixtureV11(resultName), f = setup(expected);
    const response = await f.handle(request(body), ["executors", executor, "sweeps"]);
    assert.equal(response.status, 200, resultName);
    assert.deepEqual(await response.json(), expected);
    assert.deepEqual(f.calls.at(-1), { name: "cloud_controller_agent_sweep", args: {
      p_controller: controller, p_credential_digest: credentialDigest(token), p_executor: executor, p_input: body,
    } });
  }
  const wrong = setup({ ...fixtureV11("release.released"), releaseCount: 3 });
  const rejected = await wrong.handle(request(fixtureV11("release.request")), ["executors", executor, "sweeps"]);
  assert.equal(rejected.status, 503, "an over-bound release receipt is not forwarded");
  const normal = setup(fixtureV11("release.released"));
  const forged = { ...fixtureV11("release.request"), occurrenceKind: "followup_sweep" };
  assert.equal((await normal.handle(request(forged), ["executors", executor, "sweeps"])).status, 400,
    "release cannot name an occurrence kind");
  assert.deepEqual(normal.calls, []);
});

test("controller route rejects identity, prompt, native commit and query injection before authority", async () => {
  const invalid = [
    { ...fixture("claim.request"), owner },
    { ...fixture("claim.request"), agentPrincipal: agent },
    { ...fixture("claim.request"), roomId: "!forged:test" },
    { ...fixture("claim.request"), prompt: "do more" },
    { ...fixture("settle.silent"), commit: { kind: "native", homeId: owner, homeEpoch: 1, executorTerm: 1, leaseId: agent } },
  ];
  for (const body of invalid) {
    const f = setup(fixture("claim.defer"));
    const response = await f.handle(request(body), ["executors", executor, "sweeps"]);
    assert.equal(response.status, 400);
    assert.deepEqual(f.calls, []);
  }
  const query = setup(fixture("claim.defer"));
  assert.equal((await query.handle(request(fixture("claim.request"), "?owner=forged"),
    ["executors", executor, "sweeps"])).status, 400);
  assert.deepEqual(query.calls, []);
});

test("controller route refuses native authorization output and inactive principals", async () => {
  const wrongLane = setup(fixture("dispatch.native"));
  const response = await wrongLane.handle(request(fixture("dispatch.request")), ["executors", executor, "sweeps"]);
  assert.equal(response.status, 503);
  assert.deepEqual(await response.json(), { error: "matrix_503", details: { reason: "store_unavailable" } });
  const locked = setup(fixture("claim.defer")); locked.state.status = "locked";
  assert.equal((await locked.handle(request(fixture("claim.request")), ["executors", executor, "sweeps"])).status, 403);
  assert.ok(!locked.calls.some(call => call.name === "cloud_controller_agent_sweep"));
  const denied = setup(fixture("claim.defer")); denied.state.allowed = false;
  assert.equal((await denied.handle(request(fixture("claim.request")), ["executors", executor, "sweeps"])).status, 403);
});

test("controller sweep diagnostics distinguish the failing MAS participant without exposing identity", async () => {
  for (const [masUser, participant] of [["OWNER", "owner"], ["AGENT", "agent"]] as const) {
    const f = setup(fixture("claim.defer"));
    f.state.failStatus = masUser;
    const response = await f.handle(request(fixture("claim.request")), ["executors", executor, "sweeps"]);
    assert.equal(response.status, 503);
    assert.deepEqual(await response.json(), { error: "matrix_503", details: { reason: "mas_unavailable" } });
    assert.deepEqual(f.diagnostics.find(entry => entry.event === "atum_cloud_participant_status"), {
      event: "atum_cloud_participant_status",
      fields: { route: "sweeps", participant, outcome: "failed", reason: "mas_unavailable" },
    });
    assert.ok(!f.calls.some(call => call.name === "cloud_controller_agent_sweep"));
    assert.doesNotMatch(JSON.stringify(f.diagnostics), new RegExp(`${owner}|${agent}|${masUser}`));
  }
});

test("recovery uses the authenticated sweep route without projecting new sources", async () => {
  const result = { profile: "atum.agent-sweep-recovery/1", agentPrincipal: agent, recovery: null };
  const f = setup(result);
  const body = { profile: result.profile, operation: "recover", armId: null,
    leaseToken: "31600000-0000-4000-8000-000000000034" };
  const response = await f.handle(request(body), ["executors", executor, "sweeps"]);
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), result);
  assert.equal(f.calls.at(-1)?.name, "cloud_controller_agent_sweep");
  assert.deepEqual(f.calls.at(-1)?.args.p_input, body);
  f.state.status = "locked";
  assert.equal((await f.handle(request(body), ["executors", executor, "sweeps"])).status, 403);
});

test("controller sweep v2 emits closed-enum phase diagnostics on every 503 phase without leaking secrets or removing authority checks", async () => {
  const secretMsg = `secret_bearer_${token}_owner_${owner}_agent_${agent}_mas_OWNER`;
  const runCase = async (scenario:
    | "not_configured" | "binding_verify_pre" | "participant_verify_pre" | "source_project"
    | "binding_verify_post" | "participant_verify_post" | "rpc_call" | "response_validate"
    | "stale_403") => {
    const diagnostics: Array<{ event: string; fields: Readonly<Record<string, string | boolean | number>> }> = [];
    let bindingReads = 0;
    let statusReads = 0;
    const binding = { kind: "cloud", issuer, ownerPrincipal: owner, agentPrincipal: agent,
      masUser: "AGENT", ownerMasUser: "OWNER", deviceId: "CLOUD" };
    const rpc: Rpc = async (name) => {
      if (name === "cloud_controller_mas_binding") {
        bindingReads += 1;
        if (scenario === "binding_verify_pre" && bindingReads === 1) return { ...binding, issuer: "https://wrong.test/" };
        if (scenario === "binding_verify_post" && bindingReads === 2) return { ...binding, issuer: "https://wrong.test/" };
        if (scenario === "stale_403" && bindingReads === 2) return { ...binding, agentPrincipal: "31600000-0000-4000-8000-000000000099" };
        return binding;
      }
      if (name === "cloud_controller_agent_sweep_v2") {
        if (scenario === "rpc_call") throw new Error(secretMsg);
        if (scenario === "response_validate") return { invalid: true };
        return fixtureV2("claim.normal");
      }
      throw new Error(name);
    };
    const mas: MasAuthority = {
      introspect: async () => { throw new Error("unused"); },
      session: async () => { throw new Error("unused"); },
      agentUser: async () => { throw new Error("unused"); },
      userStatus: async () => {
        statusReads += 1;
        if (scenario === "participant_verify_pre" && statusReads === 1) throw unavailable("mas_unavailable");
        if (scenario === "participant_verify_post" && statusReads === 3) throw unavailable("mas_unavailable");
        return "active";
      },
    };
    const sources = scenario === "not_configured" ? undefined : async () => {
      if (scenario === "source_project") throw new Error(secretMsg);
      return { access: {} as any, admission: fixtureV2("claim.normal").admittedSources, gateRevision: 7 };
    };
    const handle = matrixCloudController({ issuer }, mas, rpc, () => true, () => true, {},
      undefined, undefined, undefined, (event, fields) => { diagnostics.push({ event, fields }); },
      undefined, undefined, undefined, undefined, undefined, sources);
    const response = await handle(request(fixtureV2("claim.request")), ["executors", executor, "sweeps"]);
    return { response, body: await response.json(), diagnostics, bindingReads, statusReads };
  };

  for (const [scenario, expectedReason] of [
    ["not_configured", "not_configured"],
    ["binding_verify_pre", "binding_invalid"],
    ["participant_verify_pre", "mas_unavailable"],
    ["source_project", "internal"],
    ["binding_verify_post", "binding_invalid"],
    ["participant_verify_post", "mas_unavailable"],
    ["rpc_call", "internal"],
    ["response_validate", "store_unavailable"],
  ] as const) {
    const out = await runCase(scenario);
    assert.equal(out.response.status, 503, scenario);
    assert.deepEqual(out.body, { error: "matrix_503", details: { reason: expectedReason } }, scenario);
    assert.deepEqual(out.diagnostics.find(entry => entry.event === "atum_cloud_sweep_failure"), {
      event: "atum_cloud_sweep_failure",
      fields: {
        route: "sweeps",
        operation: "claim",
        profile: "v2",
        phase: scenario,
        status: 503,
        reason: expectedReason,
      },
    }, scenario);
    const serialized = JSON.stringify(out.diagnostics);
    assert.doesNotMatch(serialized, new RegExp(`${token}|${owner}|${agent}|${executor}|${controller}|OWNER|AGENT|secret_bearer`));
    if (scenario === "participant_verify_post") {
      assert.equal(out.bindingReads, 2);
      // Pre-check and post-check each query owner + agent MAS status concurrently (2 + 2 = 4).
      assert.equal(out.statusReads, 4);
      assert.ok(out.diagnostics.some(entry => entry.event === "atum_cloud_participant_status"));
    }
  }

  // 403 stale_authority does not emit a 503 diagnostic and proves post-projection recheck stays intact.
  const stale = await runCase("stale_403");
  assert.equal(stale.response.status, 403);
  assert.equal(stale.bindingReads, 2);
  assert.equal(stale.diagnostics.filter(entry => entry.event === "atum_cloud_sweep_failure").length, 0);
});
