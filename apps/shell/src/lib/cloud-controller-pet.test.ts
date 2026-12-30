import assert from "node:assert/strict";
import { test } from "node:test";
import { matrixCloudController } from "./matrix-cloud-controller.ts";
import { matrixPets } from "./matrix-pets.ts";
import { CloudAuthorityError, credentialDigest } from "./cloud-execution-authority.ts";
import type { MasAuthority, Rpc } from "./matrix-authority.ts";
import { isUnavailableReason } from "./matrix-503-log.ts";
import { verifyStoreAssertion } from "@atum/store-contract/service-assertion";

const controller = "15800000-0000-4000-8000-000000000001";
const executor = "15800000-0000-4000-8000-000000000002";
const owner = "15800000-0000-4000-8000-000000000003";
const agent = "15800000-0000-4000-8000-000000000004";
const assistant = "15800000-0000-4000-8000-000000000005";
const issuer = "https://mas.test/", token = "c".repeat(43), key = "test-controller-pet-store-key-0000";
const binding = { kind: "cloud", issuer, ownerPrincipal: owner, agentPrincipal: agent,
  masUser: "AGENT", ownerMasUser: "OWNER", deviceId: "CLOUD" };
const path = ["executors", executor, "pet"];
function request(method = "GET", suffix = "", headers: Record<string, string> = {}) {
  return new Request("https://api.test/api/matrix/v1/cloud/controller/" + path.join("/") + suffix,
    { method, headers: { authorization: "Bearer " + token, "x-atum-controller": controller, ...headers } });
}
function fixture() {
  const calls: string[] = [];
  const state = { enabled: true, allowed: true, status: "active", assigned: true, revokeAfterRead: false,
    storeOk: true, owned: true, readiness: "ready", binding: { ...binding }, snapshot: {
      owner, agent, revision: 4, pet: { ref: { kind: "bundled", slug: "gigi" }, enabled: true, scale: 0.33 },
      provenance: "explicit", access: "owned", visitEndsAt: null, serverTime: new Date().toISOString(),
    } as any };
  let bindingReads = 0;
  const rpc: Rpc = async (name, args) => {
    calls.push(name);
    if (name === "cloud_controller_mas_binding") {
      assert.deepEqual(args, { p_controller: controller, p_executor: executor, p_credential_digest: credentialDigest(token) });
      if (!state.assigned || ++bindingReads > 1 && state.revokeAfterRead) throw new CloudAuthorityError(403);
      return state.binding;
    }
    if (name === "matrix_agents_projection") {
      assert.deepEqual(args, { p_owner: owner });
      return state.owned ? [{ id: assistant, principal: agent }] : [];
    }
    if (name === "cloud_execution_status") {
      assert.deepEqual(args, { p_owner: owner });
      return { agents: [{ agentPrincipal: agent, executor: "cloud", readiness: state.readiness,
        enrollment: { state: "active", trust: "trusted" } }] };
    }
    if (name === "matrix_pet_read") {
      assert.deepEqual(args, { p_owner: owner, p_assistant: assistant, p_assets: [] });
      return state.snapshot;
    }
    throw new Error("unexpected write or authority call");
  };
  const mas: MasAuthority = { introspect: async () => { throw Error("no owner token"); },
    agentUser: async () => { throw Error("no user creation"); }, session: async () => { throw Error("no session creation"); },
    userStatus: async input => { assert.equal(input.issuer, issuer); calls.push("status:" + input.masUser); return state.status as "active"; } };
  const pets = matrixPets(rpc, () => { throw Error("no sprite storage"); }, () => ({ origin: "https://store.test", key }),
    (async (url, init) => {
      calls.push("store");
      assert.equal(String(url), "https://store.test/atum-store/pets/assets");
      const headers = new Headers(init?.headers);
      assert.equal(headers.get("authorization"), null);
      assert.deepEqual(verifyStoreAssertion(headers.get("x-atum-store-assertion")!,
        { method: "GET", path: "/atum-store/pets/assets", body: "" }, key), { principal: owner, assistantId: null });
      return state.storeOk ? Response.json({ assets: [] }) : new Response("private failure", { status: 500 });
    }) as typeof fetch);
  return { state, calls, handle: matrixCloudController({ issuer }, mas, rpc, () => state.enabled, () => state.allowed, {}, pets) };
}

test("controller pet reader resolves its assigned assistant and uses the existing signed Store/SQL path", async () => {
  const f = fixture(), before = Date.now();
  const response = await f.handle(request(), path), value = await response.json();
  assert.equal(response.status, 200);
  assert.deepEqual({ ...value, validUntil: 0 }, { executorId: executor, agentPrincipal: agent, revision: 4, enabled: true, validUntil: 0 });
  assert.ok(value.validUntil > before && value.validUntil <= Date.now() + 5000);
  assert.equal(response.headers.get("cache-control"), "no-store");
  assert.deepEqual(f.calls, ["cloud_controller_mas_binding", "cloud_execution_status", "status:OWNER", "status:AGENT", "matrix_agents_projection", "store",
    "matrix_pet_read", "cloud_controller_mas_binding", "cloud_execution_status"]);
});

test("empty, disabled, unavailable and expired bindings do not admit gestures", async () => {
  for (const patch of [{ pet: null, provenance: null, access: null }, { pet: { ref: null, enabled: true, scale: 1 }, access: null },
    { pet: { ref: { kind: "bundled", slug: "gigi" }, enabled: false, scale: 1 } },
    { access: "visiting", visitEndsAt: new Date(Date.now() - 1000).toISOString() }]) {
    const f = fixture(); Object.assign(f.state.snapshot, patch);
    const response = await f.handle(request(), path);
    assert.equal(response.status, 200); assert.equal((await response.json()).enabled, false);
  }
  const f = fixture(), expiry = Date.now() + 2000;
  Object.assign(f.state.snapshot, { access: "visiting", visitEndsAt: new Date(expiry).toISOString() });
  const response = await f.handle(request(), path);
  assert.equal(response.status, 200); assert.equal((await response.json()).validUntil, expiry);
});

test("wrong owner, malformed or stale authority and Store failures remain errors", async () => {
  for (const patch of [{ owner: agent }, { agent: owner }, { revision: -1 }, { pet: {} }, { pet: null },
    { access: "invented" }, { access: "visiting", visitEndsAt: null }, { serverTime: "invalid" },
    { serverTime: new Date(Date.now() - 60_000).toISOString() }, { serverTime: new Date(Date.now() + 60_000).toISOString() }]) {
    const f = fixture(); Object.assign(f.state.snapshot, patch);
    const response = await f.handle(request(), path);
    // Whichever check refused it, the 503 names a closed reason and nothing of the snapshot (R6).
    assert.equal(response.status, 503);
    const body = await response.json();
    assert.equal(body.error, "matrix_503"); assert.deepEqual(Object.keys(body.details), ["reason"]);
    assert.ok(isUnavailableReason(body.details.reason), JSON.stringify(patch));
  }
  const f = fixture(); f.state.storeOk = false;
  const response = await f.handle(request(), path);
  assert.equal(response.status, 503); assert.doesNotMatch(await response.text(), /private/);
  assert.ok(!f.calls.includes("matrix_pet_read"));
});

test("assignment, owner allowlist, participant status and revocation fence the read", async () => {
  for (const patch of [{ assigned: false }, { allowed: false }, { owned: false }, { readiness: "offline" }, { readiness: "starting" }, { status: "locked" },
    { status: "deactivated" }, { binding: { ...binding, kind: "owner_reader" } }, { revokeAfterRead: true }]) {
    const f = fixture(); Object.assign(f.state, patch);
    assert.equal((await f.handle(request(), path)).status, 403);
    if (!(patch as any).revokeAfterRead) assert.ok(!f.calls.includes("store"));
  }
  const f = fixture(); f.state.status = "unknown";
  assert.equal((await f.handle(request(), path)).status, 503);
  assert.ok(!f.calls.includes("store"));
});

test("closed route rejects caller selectors, writes and mixed authority before data access", async () => {
  for (const req of [request("GET", "?agent=" + agent), request("POST"), request("PUT"),
    request("GET", "", { cookie: "session=x" }), request("GET", "", { origin: "https://browser.test" }),
    request("GET", "", { "x-atum-principal": owner }), request("GET", "", { authorization: "Bearer owner-sign-in-token" })]) {
    const f = fixture(), response = await f.handle(req, path);
    assert.ok([400, 401].includes(response.status)); assert.deepEqual(f.calls, []);
  }
  const f = fixture(); f.state.enabled = false;
  assert.equal((await f.handle(request(), path)).status, 503); assert.deepEqual(f.calls, []);
});
