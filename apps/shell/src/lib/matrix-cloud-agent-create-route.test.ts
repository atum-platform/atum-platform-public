import assert from "node:assert/strict";
import { test } from "node:test";

import { AGENT_CREATE_OWNER_DEVICE, cloudAgentCreate } from "./cloud-agent-create.ts";
import { matrixAgentLifecycle } from "./matrix-agent-lifecycle.ts";
import { matrixDomainHandler, MatrixAuthorityError, type MatrixAgentDefinitions, type Rpc } from "./matrix-authority.ts";

// POST /agents { requestId, displayName, disclosureVersion? } and GET /agents, through the real handler, the real
// phone lifecycle and the real placement module, against a scripted database.

const native = { issuer: "https://mas.example/", nativeClientId: "native" };
const browserClient = { clientId: "browser-domain", origins: ["https://web.atum.test"] };
const owner = { issuer: native.issuer, subject: "MAS-OWNER", principal: "2c300000-0000-4000-8000-0000000000a1" };
const requestId = "2c300000-0000-4000-8000-0000000000b1";
const assistantId = "2c300000-0000-4000-8000-0000000000b2";
const agentPrincipal = "2c300000-0000-4000-8000-0000000000b3";
const enrollmentId = "2c300000-0000-4000-8000-0000000000b4";
const matrixUser = "@agent-2c300000000000000000:example";
const claims = (client: string) => ({ active: true, client_id: client, token_type: "access_token", scope: "openid",
  sub: owner.subject, nbf: Date.now() / 1000 - 10, exp: Date.now() / 1000 + 300 });

interface Options {
  capability?: { available: boolean; disclosureVersion?: number; reason?: string };
  enrollRefusal?: "capacity_unavailable";
  cloudOnly?: boolean;
  trusted?: boolean;
  browser?: boolean;
  enabled?: boolean;
  withCloud?: boolean;
  nativeHermes?: boolean;
}

function fixture(options: Options = {}) {
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  let bound = false;
  let disclosureBasis: string | undefined;
  let enrolled = false;
  let definition = false;
  let trusted = options.trusted ?? false;
  let answering: "local" | "cloud" = "local";
  const record = () => ({ requestId, displayName: "Alfred", ownerDevice: AGENT_CREATE_OWNER_DEVICE, disclosureVersion: 3,
    ...(disclosureBasis ? { disclosureBasis } : {}),
    ...(bound ? { agentPrincipal, assistantId } : {}), ...(enrolled ? { enrollmentId } : {}) });
  const agentEntry = { id: assistantId, principal: agentPrincipal, matrixUser };
  const rpc: Rpc = async (name, args) => {
    calls.push({ name, args });
    switch (name) {
      case "cloud_signup_eligible": return { eligible: false };
      case "matrix_open_agent_catalog": return [{ listingId: "test/open", visibility: "open" }];
      case "agent_home_cloud_only_status": return { enabled: options.cloudOnly === true, disclosureVersion: 3 };
      case "agent_home_owner_snapshot": return { placement: { location: { kind: "cloud" } } };
      case "agent_home_cloud_only_pending": return bound && !enrolled ? [{ requestId }] : [];
      case "matrix_resolve_principal": return owner;
      case "mobile_agent_lifecycle_capability":
        return { profile: "atum.agent-lifecycle/1", ...(options.capability ?? { available: true, disclosureVersion: 3 }) };
      case "mobile_agent_lifecycle_begin": disclosureBasis = (args.p_input as Record<string, unknown>).disclosureBasis as string | undefined; return record();
      case "mobile_agent_lifecycle_resume":
        if (!calls.some(call => call.name === "mobile_agent_lifecycle_begin")) throw new MatrixAuthorityError(404);
        return record();
      case "matrix_open_agent_hire":
      case "matrix_agent_create_begin":
        return bound ? { state: "bound", agent: agentEntry } : { state: "create", username: "agent-2c300000000000000000", displayName: "Alfred" };
      case "matrix_agent_create_finish": bound = true; return { state: "bound", agent: agentEntry };
      case "mobile_agent_lifecycle_bind_agent": bound = true; return record();
      case "matrix_read_agent_definition":
        return { assistant: { id: assistantId, principal: agentPrincipal, avatar: "", display_name: "Alfred" },
          definition: definition ? { schema_version: 1 } : null, definition_revision: definition ? 1 : 0, identity_revision: 1 };
      case "matrix_write_agent_definition": definition = true; return { definition: args.new_definition, definition_revision: 1 };
      case "cloud_enrollment_create":
        if (options.enrollRefusal) throw new MatrixAuthorityError(503, undefined, undefined, undefined, options.enrollRefusal);
        enrolled = true;
        return { enrollment: { enrollmentId, kind: "cloud", agentPrincipal } };
      case "mobile_agent_lifecycle_bind_enrollment": enrolled = true; return record();
      case "mobile_agent_lifecycle_snapshot":
        return { profile: "atum.agent-lifecycle/1", requestId, state: "creating_room",
          assistant: { id: assistantId, principal: agentPrincipal, matrixUser, answering },
          enrollment: { enrollmentId, kind: "cloud", agentPrincipal, state: trusted ? "active" : "provisioning", trust: trusted ? "trusted" : "pending" } };
      case "matrix_agent_set_answering_mode": answering = "cloud"; return { agentPrincipal, mode: "cloud" };
      case "cloud_enrollments_list":
        return { enrollments: enrolled ? [{ enrollmentId, kind: "cloud", agentPrincipal, ownerDevice: AGENT_CREATE_OWNER_DEVICE,
          state: trusted ? "active" : "provisioning", trust: trusted ? "trusted" : "pending" }] : [] };
      default: throw new Error(`unexpected RPC ${name}`);
    }
  };
  const mas = {
    async introspect() { return claims(options.browser ? browserClient.clientId : native.nativeClientId); },
    async session(): Promise<never> { throw new Error("no session"); },
    async userStatus() { return "active" as const; },
    async agentUser() { return { id: "01MASAGENT", matrixUser }; },
  };
  const lifecycle = matrixAgentLifecycle(rpc, mas, { open: () => options.enabled !== false, store: { env: { ATUM_STORE_CLOUD_DELIVERY: "true" } } });
  const cloudAgents = options.withCloud === false ? undefined
    : cloudAgentCreate(rpc, lifecycle, { enabled: () => options.enabled !== false,
      ...(options.nativeHermes ? { hermes: async () => "cloud" as const } : {}) });
  const reads: Array<Array<Record<string, unknown>>> = [];
  const agents: MatrixAgentDefinitions = async () => {
    calls.push({ name: "agents", args: {} });
    return [{ is_default: true, status: "active", principal: "2c300000-0000-4000-8000-0000000000c1", answering: "cloud" },
      { is_default: false, status: "active", principal: agentPrincipal, answering }] as never;
  };
  void reads;
  const handle = matrixDomainHandler(native, mas, rpc, undefined, undefined, undefined, agents, undefined, undefined,
    options.browser ? browserClient : undefined, undefined, undefined, undefined, undefined, undefined, undefined, undefined, undefined,
    undefined, lifecycle, undefined, cloudAgents);
  return { calls, handle, names: () => calls.map(call => call.name), trust: () => { trusted = true; } };
}

const post = (body: unknown) => new Request("https://api.example/api/matrix/v1/agents", { method: "POST",
  headers: { authorization: "Bearer test-only", "content-type": "application/json" }, body: JSON.stringify(body) });
const get = () => new Request("https://api.example/api/matrix/v1/agents", { headers: { authorization: "Bearer test-only" } });
const body = { requestId, displayName: "Alfred" };

test("{requestId, displayName} is today's request byte for byte: no lifecycle, no cloud, no new field", async () => {
  const f = fixture();
  const response = await f.handle(post(body), "agents");
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), { id: assistantId, principal: agentPrincipal, matrixUser });
  assert.ok(!f.names().some(name => name.startsWith("mobile_agent_lifecycle") || name.startsWith("cloud_")), f.names().join());
});

test("with a disclosureVersion the new agent is placed in the cloud and the answer says what a client must not set up", async () => {
  const f = fixture();
  const response = await f.handle(post({ ...body, disclosureVersion: 3 }), "agents");
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), { id: assistantId, principal: agentPrincipal, matrixUser, cloud_placement: "pending_trust" });
  const enroll = f.calls.find(call => call.name === "cloud_enrollment_create")!;
  assert.deepEqual(enroll.args.p_input, { requestId, kind: "cloud", agentPrincipal, ownerDevice: AGENT_CREATE_OWNER_DEVICE, disclosureVersion: 3 });
  assert.equal(f.names().filter(name => name === "matrix_agent_create_finish").length, 1, "one identity, whatever the path");
});

test("the controller had already trusted the enrollment: placed in the same answer", async () => {
  const f = fixture({ trusted: true });
  const response = await f.handle(post({ ...body, disclosureVersion: 3 }), "agents");
  assert.equal((await response.json() as { cloud_placement: string }).cloud_placement, "placed");
  assert.ok(f.names().includes("matrix_agent_set_answering_mode"));
});

test("a repeat of the same request returns the same agent and the same placement", async () => {
  const f = fixture();
  const first = await (await f.handle(post({ ...body, disclosureVersion: 3 }), "agents")).json();
  const second = await (await f.handle(post({ ...body, disclosureVersion: 3 }), "agents")).json();
  assert.deepEqual(second, first);
  assert.equal(f.names().filter(name => name === "cloud_enrollment_create").length, 1, "the enrollment is created once; a repeat resumes the lifecycle");
  assert.equal(f.names().filter(name => name === "matrix_agent_create_finish").length, 1);
});

test("an account without access gets today's Mac-run agent, told why, and nothing is enrolled", async () => {
  const f = fixture({ capability: { available: false, reason: "entitlement_required", disclosureVersion: 3 } });
  const response = await f.handle(post({ ...body, disclosureVersion: 3 }), "agents");
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), { id: assistantId, principal: agentPrincipal, matrixUser, cloud_placement: "no_access" });
  assert.ok(!f.names().includes("cloud_enrollment_create"));
  assert.ok(!f.names().includes("mobile_agent_lifecycle_begin"));
});

test("a full controller at the moment of enrollment never half-places: the agent exists, Mac-run, with no enrollment", async () => {
  const f = fixture({ enrollRefusal: "capacity_unavailable" });
  const response = await f.handle(post({ ...body, disclosureVersion: 3 }), "agents");
  assert.equal(response.status, 200);
  assert.equal((await response.json() as { cloud_placement: string }).cloud_placement, "capacity");
  assert.ok(!f.names().includes("mobile_agent_lifecycle_bind_enrollment"));
  assert.ok(!f.names().includes("matrix_agent_set_answering_mode"));
});

test("the cloud kill switch off: the disclosure is ignored and the request is today's", async () => {
  const f = fixture({ enabled: false });
  const response = await f.handle(post({ ...body, disclosureVersion: 3 }), "agents");
  assert.deepEqual(await response.json(), { id: assistantId, principal: agentPrincipal, matrixUser });
  assert.ok(!f.names().some(name => name.startsWith("mobile_agent_lifecycle") || name.startsWith("cloud_")));
});

test("a Shell composed without the placement module ignores the disclosure; the browser adapter cannot create agents at all", async () => {
  for (const options of [{ withCloud: false }, { browser: true }]) {
    const f = fixture(options);
    const url = options.browser ? "https://api.example/api/matrix/web/v1/agents" : "https://api.example/api/matrix/v1/agents";
    const response = await f.handle(new Request(url, { method: "POST", headers: { authorization: "Bearer test-only",
      "content-type": "application/json", ...(options.browser ? { origin: browserClient.origins[0]! } : {}) },
    body: JSON.stringify({ ...body, disclosureVersion: 3 }) }), "agents");
    assert.equal(response.status, options.browser ? 404 : 200);
    assert.ok(!f.names().includes("cloud_enrollment_create"));
  }
});

test("anything but exactly two keys, or those two plus a positive integer disclosureVersion, is 400", async () => {
  for (const extra of [{ disclosureVersion: "3" }, { disclosureVersion: 0 }, { disclosureVersion: -1 }, { disclosureVersion: 1.5 },
    { disclosureVersion: 2 ** 31 }, { disclosureVersion: null }, { cloud: true }, { disclosureVersion: 3, ownerDevice: "x" }]) {
    const f = fixture();
    assert.equal((await f.handle(post({ ...body, ...extra }), "agents")).status, 400, JSON.stringify(extra));
    assert.ok(!f.names().includes("matrix_agent_create_begin"));
  }
});

test("GET /agents finishes the switch for an agent this flow placed once the controller trusts it, at most once per interval", async () => {
  const f = fixture();
  await f.handle(post({ ...body, disclosureVersion: 3 }), "agents");
  f.trust();
  const read = await f.handle(get(), "agents");
  assert.equal(read.status, 200);
  const rows = await read.json() as Array<{ principal: string; answering: string }>;
  assert.equal(rows.find(row => row.principal === agentPrincipal)?.answering, "cloud", "the read after the switch shows it");
  assert.equal(f.names().filter(name => name === "matrix_agent_set_answering_mode").length, 1);
  await f.handle(get(), "agents");
  assert.equal(f.names().filter(name => name === "cloud_enrollments_list").length, 1, "throttled per owner; nothing is asked of an agent already in the cloud");
});

test("GET /agents asks the controller's enrollments nothing for an owner whose agents are all in the cloud or default", async () => {
  const f = fixture({ trusted: true });
  await f.handle(post({ ...body, disclosureVersion: 3 }), "agents");
  const before = f.names().filter(name => name === "cloud_enrollments_list").length;
  await f.handle(get(), "agents");
  assert.equal(f.names().filter(name => name === "cloud_enrollments_list").length, before);
});

for (const trusted of [false, true]) test(`cloud-only old-client create, trusted=${trusted}: real handler carries service policy evidence`, async () => {
  const f = fixture({ cloudOnly: true, trusted });
  const response = await f.handle(post(body), "agents");
  assert.equal(response.status, 200);
  assert.equal((await response.json()).cloud_placement, trusted ? "placed" : "pending_trust");
  const begin = f.calls.find(call => call.name === "mobile_agent_lifecycle_begin")!;
  assert.equal((begin.args.p_input as Record<string, unknown>).disclosureBasis, "service_policy");
  const enroll = f.calls.find(call => call.name === "cloud_enrollment_create")!;
  assert.equal((enroll.args.p_input as Record<string, unknown>).disclosureBasis, "service_policy");
  assert.ok(f.names().includes("agent_home_owner_snapshot"));
});

test("cloud-only no-controller creation remains placed and a roster read resumes enrollment", async () => {
  const options: Options = { cloudOnly: true, enrollRefusal: "capacity_unavailable" };
  const f = fixture(options);
  assert.equal((await f.handle(post(body), "agents")).status, 200);
  assert.ok(f.names().includes("agent_home_owner_snapshot"));
  delete options.enrollRefusal;
  assert.equal((await f.handle(get(), "agents")).status, 200);
  assert.equal(f.calls.filter(call => call.name === "cloud_enrollment_create").length, 2);
  assert.ok(f.calls.filter(call => call.name === "cloud_enrollment_create")
    .every(call => (call.args.p_input as Record<string, unknown>).disclosureBasis === "service_policy"));
});

test("phone lifecycle route without disclosure places in cloud before enrollment, with service policy evidence", async () => {
  const f = fixture({ cloudOnly: true });
  const response = await f.handle(post({ operation: "begin", ...body, ownerDevice: "PHONE" }), "agent-lifecycle");
  assert.equal(response.status, 200);
  const begin = f.calls.find(call => call.name === "mobile_agent_lifecycle_begin")!;
  assert.equal((begin.args.p_input as Record<string, unknown>).disclosureBasis, "service_policy");
  assert.ok(f.names().indexOf("agent_home_owner_snapshot") < f.names().indexOf("cloud_enrollment_create"));
});


test("an open listing reserves before the existing cloud lifecycle and uses a data id", async () => {
  const f = fixture({ trusted: true, cloudOnly: true, nativeHermes: true });
  const response = await f.handle(post({ ...body, disclosureVersion: 3, listingId: "test/open", hireConfirmed: true }), "agents");
  assert.equal(response.status, 200);
  const names = f.names();
  assert.ok(names.indexOf("matrix_open_agent_hire") < names.indexOf("matrix_agent_create_finish"));
  assert.equal(f.calls.find(c => c.name === "matrix_open_agent_hire")?.args.p_listing, "test/open");
});

test("open catalog is read through the authenticated domain", async () => {
  const f = fixture();
  const response = await f.handle(new Request("https://api.example/api/matrix/v1/agents?catalog=open", {
    headers: { authorization: "Bearer test-only" },
  }), "agents");
  assert.equal(response.status, 200);
  assert.ok(f.names().includes("matrix_open_agent_catalog"));
});

test("listing hire carries the existing short-wallet refusal", async () => {
  const { domainRpcError } = await import('./domain-rpc-error.ts');
  const error = domainRpcError('matrix_open_agent_hire', {
    code: 'P0001', message: 'ledger_insufficient_protons',
    details: JSON.stringify({ price_protons: 60000, price_micro_protons: 60000000000 }),
  });
  assert.ok(error instanceof MatrixAuthorityError);
  assert.equal(error.status, 409);
  assert.equal(error.reason, 'hire_insufficient_protons');
});


test("listing hire never creates through a disabled or legacy cloud composition", async () => {
  for (const options of [{ withCloud: false }, { enabled: false }, {}]) {
    const f = fixture(options);
    const response = await f.handle(post({ ...body, listingId: "test/open" }), "agents");
    assert.equal(response.status, 503);
    assert.ok(!f.names().includes("matrix_agent_create_finish"));
  }
});
