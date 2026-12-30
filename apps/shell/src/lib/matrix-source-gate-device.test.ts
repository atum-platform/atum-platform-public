import assert from "node:assert/strict";
import { test } from "node:test";
import { matrixAgentSources } from "./agent-sources.ts";
import { matrixDomainHandler, type MasAuthority, type MatrixS1Domain, type Rpc } from "./matrix-authority.ts";

const owner = { issuer: "https://mas.example/", subject: "OWNER", principal: "04270000-0000-4000-8000-000000000001" };
const agent = "04270000-0000-4000-8000-000000000002";
const assistant = "04270000-0000-4000-8000-000000000003";
const gates = { google: true, folders: true, messages: false, browser: true, location: true, team_spaces: true };
const input = { profile: "atum.agent-source-gates/1", requestId: "04270000-0000-4000-8000-000000000004",
  expectedRevision: 0, gates };

const combinedClient = "01MDQW96M08CJ0D1ZS9C69PAMX";
const macCombinedClient = "01M9ASSG4DC6M2K0MTMGDT8JPC";
const combinedDevice = "COMBINEDDEVICE";

function fixture(matrixPatch: Record<string, unknown> = {}, combined: false | "ios" | "mac" = false) {
  const writes: Array<{ name: string; args: Record<string, unknown> }> = [];
  const introspected: string[] = [];
  const activeCombinedClient = combined === "mac" ? macCombinedClient : combinedClient;
  const mas: MasAuthority = {
    async introspect(token) {
      introspected.push(token);
      const now = Math.floor(Date.now() / 1000);
      return { active: true, client_id: combined && token === "domain-token" ? activeCombinedClient : "native", token_type: "access_token", iss: owner.issuer,
        sub: owner.subject, nbf: now - 10, exp: now + 3600,
        scope: token === "matrix-proof" ? "urn:matrix:client:api:* urn:matrix:client:device:MAC_A"
          : combined ? `openid urn:atum:account urn:matrix:client:api:* urn:matrix:client:device:${combinedDevice}` : "openid",
        ...(token === "matrix-proof" ? matrixPatch : {}) };
    },
    async session() { throw new Error("not used"); },
    async userStatus() { return "active"; },
    async agentUser() { throw new Error("not used"); },
  };
  const rpc: Rpc = async (name, args) => {
    if (name === "matrix_resolve_principal") return owner;
    if (name === "matrix_agents_projection") return [{ id: assistant, principal: agent, status: "active" }];
    writes.push({ name, args });
    return { profile: "atum.agent-source-gates/1", revision: 1, gates };
  };
  const options: Parameters<typeof matrixDomainHandler> = [{
    issuer: owner.issuer,
    nativeClientId: "native",
    ...(combined === "ios" ? { iosCombinedClientId: combinedClient } : {}),
    ...(combined === "mac" ? { macCombinedClientId: macCombinedClient } : {}),
  }, mas, rpc];
  options[17] = { sources: matrixAgentSources({ rpc, registrations: () => [], verifyAppRoom: async () => false }) } as MatrixS1Domain;
  const handle = matrixDomainHandler(...options);
  return { writes, introspected, run: (proof?: string) => handle(new Request("https://api.example/gates", {
    method: "PUT", headers: { authorization: "Bearer domain-token", "content-type": "application/json",
      ...(proof === undefined ? {} : { "x-atum-matrix-authorization": proof }), "x-atum-device-id": "FORGED" },
    body: JSON.stringify(input),
  }), { kind: "agent", id: assistant, action: "source-gates" }) };
}

test("gate writer device comes only from same-owner Matrix proof, never a device header", async () => {
  const f = fixture();
  assert.equal((await f.run("Bearer matrix-proof")).status, 200);
  assert.deepEqual(f.introspected, ["domain-token", "matrix-proof"]);
  assert.deepEqual(f.writes, [{ name: "agent_source_gates_write_device",
    args: { p_owner: owner.principal, p_agent: agent, p_input: input, p_device: "MAC_A" } }]);
});

test("unchanged v1 caller remains compatible and unattributed", async () => {
  const f = fixture();
  assert.equal((await f.run()).status, 200);
  assert.deepEqual(f.introspected, ["domain-token"]);
  assert.deepEqual(f.writes, [{ name: "agent_source_gates_write",
    args: { p_owner: owner.principal, p_agent: agent, p_input: input } }]);
});

test("cross-owner, expired and invalid Matrix proofs cannot attribute or write", async () => {
  for (const patch of [{ sub: "OTHER" }, { active: false }, { scope: "openid" },
    { exp: 1 }, { iss: "https://other.example/" }]) {
    const f = fixture(patch);
    assert.equal((await f.run("Bearer matrix-proof")).status, 401);
    assert.deepEqual(f.writes, []);
  }
  const malformed = fixture();
  assert.equal((await malformed.run("not-bearer")).status, 401);
  assert.deepEqual(malformed.writes, []);
});

test("combined callers (ios and mac) write with the token device and refuse a conflicting bearer", async () => {
  for (const kind of ["ios", "mac"] as const) {
    const f = fixture({}, kind);
    assert.equal((await f.run()).status, 200, kind);
    assert.deepEqual(f.introspected, ["domain-token"]);
    assert.deepEqual(f.writes, [{ name: "agent_source_gates_write_device",
      args: { p_owner: owner.principal, p_agent: agent, p_input: input, p_device: combinedDevice } }]);
    assert.equal((await f.run("Bearer matrix-proof")).status, 401, kind);
    assert.deepEqual(f.introspected, ["domain-token", "domain-token"]);
    assert.equal(f.writes.length, 1);
  }
});
