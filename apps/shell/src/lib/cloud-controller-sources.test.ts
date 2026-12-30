import assert from "node:assert/strict";
import { test } from "node:test";
import { credentialDigest } from "./cloud-execution-authority.ts";
import { controllerSources } from "./cloud-controller-sources.ts";
import { unavailable, type MasAuthority, type MatrixDiagnostics, type Rpc } from "./matrix-authority.ts";

const controller = "34200000-0000-4000-8000-000000000010";
const executor = "34200000-0000-4000-8000-000000000011";
const owner = "34200000-0000-4000-8000-000000000012";
const agent = "34200000-0000-4000-8000-000000000013";
const token = "s".repeat(43);
const issuer = "https://mas.test/";

function setup(move = false) {
  let reads = 0;
  const calls: string[] = [];
  const hosts: unknown[] = [];
  const binding = { kind: "cloud" as const, issuer, ownerPrincipal: owner, agentPrincipal: agent,
    masUser: "AGENT", ownerMasUser: "OWNER", deviceId: "CLOUD" };
  const rpc: Rpc = async (name) => {
    calls.push(name);
    if (name === "cloud_controller_mas_binding") {
      reads += 1;
      return move && reads > 1 ? { ...binding, agentPrincipal: "34200000-0000-4000-8000-000000000099" } : binding;
    }
    throw new Error(name);
  };
  const mas: MasAuthority = {
    introspect: async () => { throw new Error("unused"); },
    session: async () => { throw new Error("unused"); },
    agentUser: async () => { throw new Error("unused"); },
    userStatus: async () => "active",
  };
  const access = { profile: "atum.agent-sources/1", snapshotRevision: 1,
    snapshotDigest: "a".repeat(64), generatedAt: 1, sources: [] } as any;
  const admission = { profile: "atum.agent-sources/1", snapshotRevision: 1,
    snapshotDigest: "b".repeat(64), sources: [] } as any;
  return { calls, hosts, rpc, mas, sources: async (_owner: unknown, _agent: string, host: unknown) => {
    hosts.push(host);
    return { access, admission, gateRevision: 3 };
  } };
}

function request(query = "") {
  return new Request(`https://api.test/api/matrix/v1/cloud/controller/executors/${executor}/sources${query}`, {
    headers: { authorization: `Bearer ${token}`, "x-atum-controller": controller },
  });
}

test("executor source discovery derives identity from the live controller binding and rechecks it", async () => {
  const fixture = setup();
  const response = await controllerSources({ controller, digest: credentialDigest(token), executor, issuer,
    rpc: fixture.rpc, mas: fixture.mas, ownerAllowed: () => true, request: request(), sources: fixture.sources });
  assert.equal(response.status, 200);
  assert.equal((await response.json() as { profile: string }).profile, "atum.agent-sources/1");
  assert.deepEqual(fixture.calls, ["cloud_controller_mas_binding", "cloud_controller_mas_binding"]);
  assert.deepEqual(fixture.hosts, [{ kind: "cloud" }]);
});

test("a binding move or request-supplied query is refused", async () => {
  const moved = setup(true);
  await assert.rejects(() => controllerSources({ controller, digest: credentialDigest(token), executor, issuer,
    rpc: moved.rpc, mas: moved.mas, ownerAllowed: () => true, request: request(), sources: moved.sources }));
  const invalid = setup();
  await assert.rejects(() => controllerSources({ controller, digest: credentialDigest(token), executor, issuer,
    rpc: invalid.rpc, mas: invalid.mas, ownerAllowed: () => true,
    request: request("?owner=forged"), sources: invalid.sources }));
  assert.deepEqual(invalid.calls, []);
});

test("executor sources emits closed-enum phase diagnostics on 503 failures without leaking identities", async () => {
  const cases = [
    ["binding_verify_pre", "binding_invalid"],
    ["participant_verify_pre", "mas_unavailable"],
    ["source_project", "internal"],
    ["binding_verify_post", "binding_invalid"],
    ["participant_verify_post", "mas_unavailable"],
  ] as const;
  for (const [phase, expectedReason] of cases) {
    const diagnostics: Array<{ event: string; fields: Readonly<Record<string, string | boolean | number>> }> = [];
    const report: MatrixDiagnostics = (event, fields) => { diagnostics.push({ event, fields }); };
    let bindingReads = 0;
    let statusReads = 0;
    const binding = { kind: "cloud" as const, issuer, ownerPrincipal: owner, agentPrincipal: agent,
      masUser: "AGENT", ownerMasUser: "OWNER", deviceId: "CLOUD" };
    const rpc: Rpc = async () => {
      bindingReads += 1;
      if (phase === "binding_verify_pre" && bindingReads === 1) return { ...binding, issuer: "https://other.test/" };
      if (phase === "binding_verify_post" && bindingReads === 2) return { ...binding, issuer: "https://other.test/" };
      return binding;
    };
    const mas: MasAuthority = {
      introspect: async () => { throw new Error("unused"); },
      session: async () => { throw new Error("unused"); },
      agentUser: async () => { throw new Error("unused"); },
      userStatus: async () => {
        statusReads += 1;
        if (phase === "participant_verify_pre" && statusReads === 1) throw unavailable("mas_unavailable");
        if (phase === "participant_verify_post" && statusReads === 3) throw unavailable("mas_unavailable");
        return "active";
      },
    };
    const sources = async () => {
      if (phase === "source_project") throw new Error(`raw secret ${token} ${owner} ${agent}`);
      return { access: {} as any, admission: {} as any, gateRevision: 1 };
    };
    await assert.rejects(() => controllerSources({
      controller, digest: credentialDigest(token), executor, issuer,
      rpc, mas, ownerAllowed: () => true, request: request(), sources, report,
    }));
    assert.deepEqual(diagnostics.find(entry => entry.event === "atum_cloud_sources_failure"), {
      event: "atum_cloud_sources_failure",
      fields: { route: "sources", operation: "sources", phase, status: 503, reason: expectedReason },
    }, phase);
    assert.doesNotMatch(JSON.stringify(diagnostics), new RegExp(`${token}|${owner}|${agent}|${executor}|OWNER|AGENT|raw secret`));
  }
});
