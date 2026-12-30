import assert from "node:assert/strict";
import { test } from "node:test";
import { hermesSignup } from "./hermes-signup.ts";
import type { MasAuthority, Rpc } from "./matrix-authority.ts";
import { openProviderKey, providerCustody } from "./provider-connection-custody.ts";
const owner = { principal: "47900000-0000-4000-8000-000000000001", issuer: "https://mas.test/", subject: "OWNER" };
const agent = "47900000-0000-4000-8000-000000000002";
const env = { ATUM_PROVIDER_CONNECTION_SEALING_KEY: Buffer.alloc(32, 7).toString("base64url") };
function fixture(options: { placement?: string; busy?: boolean; finish?: string; lost?: boolean } = {}) {
  const calls: string[] = [];
  let saved: Record<string, any> | undefined;
  const rpc: Rpc = async (name, args) => {
    calls.push(name);
    if (name === "agent_runtime_provision") return { state: options.placement ?? "placed" };
    if (name === "agent_runtime_signup_claim") return { state: options.busy ? "busy" : "preparing", masUser: "MASAGENT", matrixUser: "@agent:test", deviceId: "ATUM_HERMES_test", ...saved };
    if (name === "agent_runtime_signup_store") {
      saved = { roomId: args.p_room, sessionId: args.p_session, sealedSession: args.p_sealed, sessionExpiresAt: args.p_expires };
      if (options.lost) { options.lost = false; throw new Error("response_lost"); }
      return null;
    }
    if (name === "agent_runtime_signup_finish") return { state: options.finish ?? "cloud" };
    throw new Error(name);
  };
  const mas = {
    async personalSessions() { calls.push("sessions"); return [{ id: "OLD", humanName: "old", scope: "urn:matrix:org.matrix.msc2967.client:device:ATUM_HERMES_test" }]; },
    async session(action: string) { calls.push(action); return { data: { id: "NEW", attributes: { access_token: "synthetic-runtime-token", expires_at: new Date(Date.now()+86400000).toISOString() } } }; },
    async ownerDirectRoom() { calls.push("room"); return "!owner:test"; },
  } as unknown as MasAuthority;
  return { rpc, mas, run: hermesSignup(rpc, mas, env), calls, saved: () => saved };
}
test("fresh signup seals MAS token, revokes orphans, then admits", async () => {
  const f = fixture();
  assert.equal(await f.run(owner, agent), "cloud");
  assert.ok(f.calls.indexOf("revoke") < f.calls.indexOf("create"));
  assert.ok(f.calls.indexOf("room") < f.calls.indexOf("agent_runtime_signup_finish"));
  assert.doesNotMatch(JSON.stringify(f.saved()), /synthetic-runtime-token/);
  assert.equal(openProviderKey(f.saved()!.sealedSession, providerCustody(env)!, "matrix_runtime", `${owner.principal}:${agent}`), "synthetic-runtime-token");
  assert.throws(() => openProviderKey(f.saved()!.sealedSession, providerCustody(env)!, "matrix_runtime", `${owner.principal}:other-agent`));
});
test("replay reuses sealed personal session and canonical room", async () => {
  const f = fixture(); await f.run(owner, agent); await f.run(owner, agent);
  assert.equal(f.calls.filter(c => c === "create").length, 1);
});
test("lost SQL response resumes without minting another token", async () => {
  const f = fixture({ lost: true }); await assert.rejects(f.run(owner, agent));
  assert.equal(await f.run(owner, agent), "cloud");
  assert.equal(f.calls.filter(c => c === "create").length, 1);
});
test("capacity is visible and performs no MAS work", async () => {
  const f = fixture({ placement: "capacity" }); assert.equal(await f.run(owner, agent), "capacity"); assert.equal(f.calls.length, 1);
});
test("legacy history is left to handover", async () => {
  const f = fixture({ placement: "legacy" }); assert.equal(await f.run(owner, agent), "existing_account"); assert.equal(f.calls.length, 1);
});
test("another Shell's lease is pending, not duplicated", async () => {
  const f = fixture({ busy: true }); assert.equal(await f.run(owner, agent), "preparing"); assert.equal(f.calls.length, 2);
});
test("model key not sealed yet remains preparing", async () => {
  const f = fixture({ finish: "preparing" }); assert.equal(await f.run(owner, agent), "preparing");
});

test("host pull opens only the process-authorized owner/agent envelope", async () => {
  const { hermesMatrixToken } = await import("./hermes-signup.ts");
  const f = fixture(); await f.run(owner, agent);
  const token = hermesMatrixToken(async (name, args) => {
    assert.equal(name, "agent_runtime_matrix_session"); assert.equal(args.p_credential, "process-only");
    return { owner: owner.principal, agent, sealedSession: f.saved()!.sealedSession, expiresAt: f.saved()!.sessionExpiresAt };
  }, env);
  assert.equal((await token("process-only")).accessToken, "synthetic-runtime-token");
});
test("host pull never returns an expired personal session", async () => {
  const { hermesMatrixToken } = await import("./hermes-signup.ts");
  const token = hermesMatrixToken(async () => ({ expiresAt: new Date(Date.now()-1000).toISOString() }), env);
  await assert.rejects(token("process-only"), /expired/);
});

test("first-48h host pull renews an expired MAS session without an open app", async () => {
  const { hermesMatrixToken } = await import("./hermes-signup.ts");
  const f = fixture(); await f.run(owner, agent);
  f.saved()!.sessionExpiresAt = new Date(Date.now()-1000).toISOString();
  const rpc: Rpc = (name, args) => name === "agent_runtime_matrix_session" ? Promise.resolve({ ...owner, owner: owner.principal, agent,
    sealedSession: f.saved()!.sealedSession, expiresAt: f.saved()!.sessionExpiresAt }) : f.rpc(name, args);
  assert.equal((await hermesMatrixToken(rpc, env, f.mas)("process")).accessToken, "synthetic-runtime-token");
  assert.equal(f.calls.filter(c => c === "create").length, 2);
});
test("revocation during MAS renewal prevents credential release", async () => {
  const { hermesMatrixToken } = await import("./hermes-signup.ts");
  const f = fixture(); await f.run(owner, agent);
  f.saved()!.sessionExpiresAt = new Date(Date.now()-1000).toISOString();
  let reads = 0;
  const rpc: Rpc = async (name, args) => {
    if (name !== "agent_runtime_matrix_session") return f.rpc(name, args);
    if (++reads > 1) throw new Error("runtime_stale");
    return { ...owner, owner: owner.principal, agent, sealedSession: f.saved()!.sealedSession, expiresAt: f.saved()!.sessionExpiresAt };
  };
  await assert.rejects(hermesMatrixToken(rpc, env, f.mas)("process"), /runtime_stale/);
});

test("usable active placement skips custody and every MAS call", async () => {
  const calls: string[] = [];
  const rpc: Rpc = async name => {
    calls.push(name);
    return { state: name === "agent_runtime_provision" ? "placed" : "cloud" };
  };
  const run = hermesSignup(rpc, {} as MasAuthority, {});
  assert.equal(await run(owner, agent), "cloud");
  assert.deepEqual(calls, ["agent_runtime_provision", "agent_runtime_signup_claim"]);
});

test("specialist Matrix pull uses only its MAS identity and rechecks authority", async () => {
  const { hermesMatrixToken } = await import("./hermes-signup.ts");
  const binding = { companyRole: "company-agent", owner: owner.principal, agent, masUser: "SPECIALIST",
    deviceId: `ATUM_HERMES_${agent.replaceAll("-", "")}` };
  const calls: string[] = [];
  const mas = { session: async (action: string, input: any) => {
    calls.push(action);
    if (action === "create") {
      assert.equal(input.masUser, "SPECIALIST"); assert.equal(input.executorId, agent);
      return { data: { id: "specialist-session", attributes: { access_token: "specialist-only", expires_at: new Date(Date.now()+600000).toISOString() } } };
    }
  } } as unknown as MasAuthority;
  let checks = 0;
  const rpc: Rpc = async (name) => { assert.equal(name, "agent_runtime_matrix_session"); checks++; return binding; };
  assert.equal((await hermesMatrixToken(rpc, env, mas)("process")).accessToken, "specialist-only");
  assert.equal(checks, 2); assert.deepEqual(calls, ["create"]);
  checks = 0;
  const stale: Rpc = async () => { if (++checks === 2) throw new Error("matrix_denied"); return binding; };
  await assert.rejects(hermesMatrixToken(stale, env, mas)("process"), /matrix_denied/);
  assert.equal(calls.at(-1), "revoke");
});
