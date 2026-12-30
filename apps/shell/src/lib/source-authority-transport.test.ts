import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { createHash, generateKeyPairSync, sign } from "node:crypto";
import { test } from "node:test";
import { deviceSignedBytes } from "@atum/protocol";
import { matrixCloudController } from "./matrix-cloud-controller.ts";
import { matrixAgentSources } from "./agent-sources.ts";
import { matrixDeviceServices } from "./device-services.ts";
import { CloudAuthorityError } from "./cloud-execution-authority.ts";
import { matrixDomainHandler, type MasAuthority, type MatrixS1Domain, type Rpc } from "./matrix-authority.ts";
const owner = { issuer: "https://auth.test/", subject: "HUMAN", principal: "04270000-0000-4000-8000-000000000001" };
const agent = "04270000-0000-4000-8000-000000000002";
const executor = "04270000-0000-4000-8000-000000000003";
const controller = "04270000-0000-4000-8000-000000000004";
const device = "04270000-0000-4000-8000-000000000005";
const binding = { kind: "cloud", issuer: owner.issuer, ownerPrincipal: owner.principal, agentPrincipal: agent,
  ownerMasUser: owner.subject, masUser: "AGENT", deviceId: "AGENTDEVICE" };
function fixture(options: { wrongProof?: boolean; wrongReply?: boolean; denied?: boolean } = {}) {
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const { publicKey, privateKey } = generateKeyPairSync("ed25519");
  const der = publicKey.export({ format: "der", type: "spki" });
  const kid = createHash("sha256").update(der).digest("base64url");
  const mas: MasAuthority = { async introspect(token) { return { active: true, token_type: "access_token", client_id: "native",
    sub: token === "proof" && options.wrongProof ? "OTHER" : owner.subject, iss: owner.issuer,
    nbf: Date.now() / 1000 - 10, exp: Date.now() / 1000 + 3600,
    scope: token === "proof" ? "urn:matrix:client:api:* urn:matrix:client:device:MAC" : "openid" }; },
    async userStatus() { return "active"; }, async session() { throw Error("unused"); }, async agentUser() { throw Error("unused"); },
    async userMatrixId({ masUser }) { return masUser === "HUMAN" ? "@human:test" : "@agent:test"; } };
  const rpc: Rpc = async (name, args) => {
    calls.push({ name, args });
    if (name === "matrix_resolve_principal") return owner;
    if (name === "matrix_human_user_recorded") return true;
    if (name === "cloud_controller_mas_binding") return binding;
    if (name === "cloud_controller_source_key") return { kid, publicKey: der.toString("base64url") };
    if (name === "cloud_controller_device_fleet") return { accepted: true };
    if (name === "agent_source_gate_authority_read" || name === "cloud_controller_source_authority") {
      if (name === "agent_source_gate_authority_read" && args.p_agent !== agent) throw new CloudAuthorityError(403);
      return { profile: "atum.agent-source-authority/1", ownerPrincipal: options.wrongReply ? device : owner.principal,
        agentPrincipal: agent, gate: args.p_gate, revision: 2,
        allowed: !options.denied && (args.p_expected_revision === null || args.p_expected_revision === 2) };
    }
    throw Error(`unexpected RPC ${name}`);
  };
  const args: Parameters<typeof matrixDomainHandler> = [{ issuer: owner.issuer, nativeClientId: "native" }, mas, rpc];
  args[17] = { sources: matrixAgentSources({ rpc, registrations: () => [], verifyAppRoom: async () => true }) } as MatrixS1Domain;
  const native = matrixDomainHandler(...args);
  const hub = matrixCloudController({ issuer: owner.issuer }, mas, rpc, () => true);
  const grantBody = { grantId: executor, ownerUserId: "@human:test", agentPrincipal: agent, agentUserId: "@agent:test",
    invocationId: executor, originKind: "other", originAssertionHash: null,
    writerEpoch: { leaseGeneration: 1, leaseTokenHash: "A".repeat(43) }, targetDeviceServiceId: device,
    enrollmentEpoch: 1, accountEpoch: 1, scopes: ["files"], connectionId: executor,
    issuedAt: Date.now(), expiresAt: Date.now() + 60000 };
  const envelope = (body = grantBody) => ({ v: 1, type: "TurnGrant", body, kid,
    sig: sign(null, deviceSignedBytes("TurnGrant", body), privateKey).toString("base64url") });
  return { calls, mas, rpc, envelope, grantBody,
    native: (body: unknown, principal = agent, proof = "proof") => native(new Request("https://api.test/source-authority", {
      method: "POST", headers: { authorization: "Bearer native", "content-type": "application/json",
        "x-atum-matrix-authorization": `Bearer ${proof}` }, body: JSON.stringify(body),
    }), { kind: "agent", id: principal, action: "source-authority" }),
    hub: (action: string, body: unknown, token = "c".repeat(43)) => hub(new Request(`https://api.test/${action}`, {
      method: "POST", headers: { authorization: `Bearer ${token}`, "x-atum-controller": controller,
        "content-type": "application/json" }, body: JSON.stringify(body),
    }), ["executors", executor, action]) };
}

test("Mac authority derives owner from native account plus same-owner Matrix proof", async () => {
  const f = fixture();
  assert.equal((await f.native({ gate: "messages", expectedRevision: null })).status, 200);
  assert.deepEqual(f.calls.find(c => c.name === "agent_source_gate_authority_read")?.args,
    { p_owner: owner.principal, p_agent: agent, p_gate: "messages", p_expected_revision: null });
  assert.equal((await f.native({ gate: "messages", expectedRevision: 1 })).status, 200);
  assert.equal((await (await f.native({ gate: "messages", expectedRevision: 1 })).json()).allowed, false);
  assert.equal((await f.native({ gate: "messages", expectedRevision: null, ownerPrincipal: device })).status, 400);
  assert.equal((await f.native({ gate: "messages", expectedRevision: null }, device)).status, 403);
  assert.equal((await fixture({ wrongProof: true }).native({ gate: "messages", expectedRevision: null })).status, 401);
  assert.equal((await f.native({ gate: "messages", expectedRevision: null }, agent, "native")).status, 401);
  assert.equal((await fixture({ wrongReply: true }).native({ gate: "messages", expectedRevision: null })).status, 503);
});

test("controller authority verifies signed grant and executor-derived identity at start/release", async () => {
  const f = fixture();
  const input = { gate: "messages", expectedRevision: null, grant: f.envelope() };
  assert.equal((await f.hub("source-authority", input)).status, 200);
  assert.equal((await (await f.hub("source-authority", { ...input, expectedRevision: 1 })).json()).allowed, false);
  const denied = fixture({ denied: true });
  assert.equal((await (await denied.hub("source-authority", { ...input, grant: denied.envelope() })).json()).allowed, false);
  assert.equal((await f.hub("source-authority", { ...input, grant: { ...input.grant,
    body: { ...input.grant.body, scopes: ["computer"] } } })).status, 403);
  assert.equal((await f.hub("source-authority", { ...input, grant: f.envelope({ ...f.grantBody, ownerUserId: "@other:test" }) })).status, 403);
  assert.equal((await f.hub("source-authority", { ...input, ownerPrincipal: device })).status, 400);
  assert.equal((await f.hub("source-authority", input, "bad")).status, 401);
});

test("fleet controller handler accepts only closed advisory facts, no account selectors", async () => {
  const f = fixture();
  const body = { operation: "connect", deviceServiceId: device, connectionId: executor, connectionStartedAt: Date.now(),
    presence: { connected: true, lastSeenAt: Date.now() }, sourceProtocol: 1,
    sources: { messages: "ready", browser: "off", location: "off", folders: "needs_permission" } };
  assert.equal((await f.hub("device-fleet", body)).status, 200);
  assert.equal((await f.hub("device-fleet", { ...body, ownerPrincipal: device })).status, 400);
  assert.equal((await f.hub("device-fleet", { ...body, sources: { messages: "unknown" } })).status, 400);
  assert.equal((await f.hub("device-fleet", body, "bad")).status, 401);
  assert.equal(f.calls.filter(c => c.name === "cloud_controller_device_fleet").length, 1);
});


test("owner device-list handler preserves optional fleet fields and forwards only the authenticated owner", async () => {
  const record = JSON.parse(readFileSync(new URL("../../../../spec/device-fleet/v1/fixtures/record-fleet.json", import.meta.url), "utf8"));
  const f = fixture();
  const handle = matrixDeviceServices(async (name, args) => {
    assert.equal(name, "device_services_list");
    return { deviceServices: args.p_owner === owner.principal ? [record] : [] };
  }, { open: () => true, mas: () => f.mas });
  const response = await handle(owner, new Request("https://api.test/devices"), "device-services");
  assert.equal(response.status, 200);
  assert.deepEqual((await response.json()).deviceServices[0].sources, record.sources);
  const other = await handle({ ...owner, principal: device }, new Request("https://api.test/devices"), "device-services");
  assert.deepEqual((await other.json()).deviceServices, []);
});
