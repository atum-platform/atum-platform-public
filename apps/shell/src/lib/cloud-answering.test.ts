import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { matrixAnswering } from "./cloud-answering.ts";
import { cloudRpcError } from "./cloud-execution-authority.ts";
import { cloudFailure } from "./matrix-cloud-domain.ts";
import { matrixDomainHandler, matrixRpcError, type DomainIdentity, type MatrixAuthorityConfig, type MatrixS1Domain } from "./matrix-authority.ts";

type Fixture = { file: string; message?: string; expect: "accept" | "reject"; value: any };
const root = new URL("../../../../spec/cloud-answering/v1/", import.meta.url);
const contract = JSON.parse(readFileSync(new URL("contract.json", root), "utf8")) as { fixtures: Omit<Fixture, "value">[] };
const fixtures: Fixture[] = contract.fixtures.filter(f => f.message).map(f => ({ ...f, value: JSON.parse(readFileSync(new URL(f.file, root), "utf8")) }));
const file = (name: string) => fixtures.find(f => f.file.endsWith(name))!.value;

const owner: DomainIdentity = { issuer: "https://auth.test/", subject: "OWNER", principal: "3f9a1c7e-5b2d-4e8f-9a1b-2c3d4e5f6a7b" };
const agent = "7c1e2d3f-4a5b-4c6d-8e7f-9a0b1c2d3e42";
const executors = ["17900000-0000-4000-8000-00000000000a", "17900000-0000-4000-8000-00000000000b"];
function route(options: { open?: boolean; answer?: unknown; error?: { code?: string; message: string; details?: string } } = {}) {
  const calls: Array<Record<string, unknown>> = [], revoked: string[] = [];
  const handle = matrixAnswering(async (_name, args) => {
    calls.push(args);
    if (options.error) throw cloudRpcError(options.error) ?? matrixRpcError(options.error);
    return options.answer ?? { agentPrincipal: agent, mode: args.p_mode, changedAt: 1791100800000,
      _revocations: { executors, knownPending: 2 } };
  }, { open: () => options.open !== false });
  const post = (body: unknown, path = agent) => handle(owner, new Request(`https://api.test/api/matrix/v1/agents/${path}/answering`,
    { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(body) }), path, async id => { revoked.push(id); });
  return { calls, revoked, post };
}

test("every answering request fixture is accepted or refused as the pack says", async () => {
  for (const f of fixtures.filter(x => x.message === "answering.request")) {
    const r = route();
    const response = await r.post(f.value);
    if (f.expect === "accept") assert.equal(response.status, 200, f.file);
    else { assert.equal(response.status, 400, f.file); assert.deepEqual(r.calls, [], f.file); }
  }
});

test("a switch answers exactly answering.response and withdraws the Macs' sessions", async () => {
  const r = route();
  const response = await r.post(file("answering-to-cloud.request.json"));
  assert.deepEqual(await response.json(), { ...file("answering.response.json"), agentPrincipal: agent });
  assert.deepEqual(Object.keys(await (await route().post(file("answering-to-cloud.request.json"))).json()).sort(), ["agentPrincipal", "changedAt", "mode"],
    "the composition's revocation list never reaches the client");
  assert.deepEqual(r.calls, [{ p_owner: owner.principal, p_agent: agent, p_mode: "cloud", p_expected: "local" }]);
  assert.deepEqual(r.revoked, executors, "each queued Mac session goes through the executor revocation path");
});

test("SQL refusals become the pack's answering errors", async () => {
  const cases: Array<[string, { code?: string; message: string; details?: string }]> = [
    ["answering-conflict.error.json", { code: "PT409", message: "matrix_conflict", details: "answering_conflict" }],
    ["answering-needs-cloud.error.json", { code: "P0001", message: "matrix_denied", details: "cloud_enrollment_required" }],
    ["answering-queue-busy.error.json", { code: "PT409", message: "matrix_conflict", details: "queue_busy" }],
  ];
  for (const [name, error] of cases) {
    const r = route({ error });
    const response = await r.post(file("answering-to-local.request.json"));
    assert.deepEqual(await response.json(), file(name), name);
    assert.deepEqual(r.revoked, [], name);
  }
  assert.equal((await route({ error: { message: "matrix_not_found" } }).post(file("answering-to-cloud.request.json"))).status, 404);
});

test("a closed cloud or a malformed answer never reports a switch", async () => {
  const closed = route({ open: false });
  assert.equal((await closed.post(file("answering-to-cloud.request.json"))).status, 503);
  assert.deepEqual(closed.calls, []);
  const wrong = route({ answer: { agentPrincipal: agent, mode: "local", changedAt: 1, _revocations: { executors: [], knownPending: 0 } } });
  assert.equal((await wrong.post(file("answering-to-cloud.request.json"))).status, 503, "an answer for another mode is not this switch");
  assert.equal((await route().post(file("answering-to-cloud.request.json"), "not-a-principal")).status, 400);
});

test("a Mac's fenced claim answers exactly local_fence.denied through the native handler", async () => {
  const config: MatrixAuthorityConfig = { issuer: owner.issuer, nativeClientId: "native", introspectionClientId: "reader", introspectionClientSecret: "r",
    operatorClientId: "operator", operatorClientSecret: "o", adminBaseUrl: "https://admin.test/" };
  const executor = executors[0]!;
  const handle = matrixDomainHandler(config, {
    async introspect() { return { active: true, client_id: "native", sub: owner.subject, token_type: "access_token", scope: "openid",
      nbf: Date.now() / 1000 - 10, exp: Date.now() / 1000 + 60 }; },
    async userStatus() { return "active"; }, async session() { return null; }, async agentUser() { return { id: "", matrixUser: "" }; },
  }, async (name, args) => {
    if (name === "matrix_resolve_principal") return owner;
    if (name === "matrix_executor_mas_binding") return { issuer: owner.issuer, agentPrincipal: agent, masUser: "AGENT", appId: null, ...args && {} };
    if (name === "matrix_invocation") throw matrixRpcError({ code: "P0001", message: "matrix_denied", details: "cloud_answering" });
    throw new Error(`unexpected ${name}`);
  });
  const response = await handle(new Request("https://api.test/api/matrix/v1/local-hermes/invocations", { method: "POST",
    headers: { authorization: "Bearer test", "content-type": "application/json" },
    body: JSON.stringify({ operation: "claim", executorId: executor, roomId: "!r:test", eventId: "$e", requestHash: "d".repeat(64), senderDevice: "MAC",
      protocol: 2, admission: "interactive" }) }), "invocation");
  assert.equal(response.status, 403);
  assert.deepEqual(await response.json(), file("fence-claim.denied.json"));
  assert.deepEqual(await cloudFailure(cloudRpcError({ message: "matrix_denied", details: "cloud_answering" })).json(), file("fence-claim.denied.json"));
});

test("the S1 owner routes are native-only and need the composition", async () => {
  const config: MatrixAuthorityConfig = { issuer: owner.issuer, nativeClientId: "native", introspectionClientId: "reader", introspectionClientSecret: "r",
    operatorClientId: "operator", operatorClientSecret: "o", adminBaseUrl: "https://admin.test/" };
  const mas = { async introspect() { return { active: true, client_id: "native", sub: owner.subject, token_type: "access_token", scope: "openid",
    nbf: Date.now() / 1000 - 10, exp: Date.now() / 1000 + 60 }; }, async userStatus() { return "active" as const; }, async session() { return null; },
    async agentUser() { return { id: "", matrixUser: "" }; } };
  const rpc = async (name: string) => { if (name === "matrix_resolve_principal") return owner; throw new Error(name); };
  const answering: MatrixS1Domain["answering"] = async () => new Response('{"ok":true}', { status: 200 });
  const deviceServices: MatrixS1Domain["deviceServices"] = async () => new Response('{"deviceServices":[]}', { status: 200 });
  const serviceStatus: MatrixS1Domain["serviceStatus"] = async () => new Response('{"state":"working"}', { status: 200 });
  const executionPolicy: MatrixS1Domain["executionPolicy"] = async () => new Response('{"profile":"atum.execution-policy/1"}', { status: 200 });
  const modelChoice: MatrixS1Domain["modelChoice"] = async () => new Response('{"profile":"atum.model-choice/1.1"}', { status: 200 });
  const dailyCapNotice: MatrixS1Domain["dailyCapNotice"] = async () => new Response('{"profile":"atum.daily-cap-notice/1","state":"none"}', { status: 200 });
  const sweep: MatrixS1Domain["sweep"] = async () => new Response('{"profile":"atum.agent-sweep-setting/1"}', { status: 200 });
  const request = (headers: Record<string, string> = {}) => new Request(`https://api.test/api/matrix/v1/agents/${agent}/answering`,
    { method: "POST", headers: { authorization: "Bearer test", "content-type": "application/json", ...headers }, body: "{}" });
  const resource = { kind: "agent", id: agent, action: "answering" } as const;
  const absent = matrixDomainHandler(config, mas, rpc);
  assert.equal((await absent(request(), resource)).status, 503, "without the S1 composition the route is unavailable");
  const composed = matrixDomainHandler(config, mas, rpc, undefined, undefined, undefined, undefined, undefined, undefined, undefined, undefined,
    undefined, undefined, undefined, undefined, undefined, undefined, { answering, deviceServices, serviceStatus, executionPolicy, modelChoice, dailyCapNotice, sweep });
  assert.equal((await composed(request(), resource)).status, 200);
  assert.equal((await composed(request({ cookie: "session=x" }), resource)).status, 403, "a cookie never authorizes an S1 route");
  assert.equal((await composed(request(), "device-services")).status, 200);
  const statusRequest = new Request(`https://api.test/api/matrix/v1/agents/${agent}/service-status`,
    { headers: { authorization: "Bearer test" } });
  assert.equal((await composed(statusRequest, { kind: "agent", id: agent, action: "service-status" })).status, 200);
  const policyRequest = new Request(`https://api.test/api/matrix/v1/agents/${agent}/execution-policy`,
    { headers: { authorization: "Bearer test" } });
  assert.equal((await composed(policyRequest, { kind: "agent", id: agent, action: "execution-policy" })).status, 200);
  const modelsRequest = new Request(`https://api.test/api/matrix/v1/agents/${agent}/models`,
    { headers: { authorization: "Bearer test" } });
  assert.equal((await composed(modelsRequest, { kind: "agent", id: agent, action: "models" })).status, 200);
});
