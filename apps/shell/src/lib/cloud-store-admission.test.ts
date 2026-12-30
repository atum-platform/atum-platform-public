import assert from "node:assert/strict";
import { test } from "node:test";
import { admitCloudStoreAgent } from "./cloud-store-admission.ts";
import { matrixCloudDomain } from "./matrix-cloud-domain.ts";
import { matrixCloudController } from "./matrix-cloud-controller.ts";
import type { MasAuthority, Rpc } from "./matrix-authority.ts";
import { verifyStoreAssertion } from "@atum/store-contract/service-assertion";

const owner = { principal: "10000000-0000-4000-8000-000000000001", issuer: "https://mas.test/", subject: "OWNER" };
const agent = "10000000-0000-4000-8000-000000000002";
const assistant = "10000000-0000-4000-8000-000000000003";
const executor = "10000000-0000-4000-8000-000000000004";
const controller = "10000000-0000-4000-8000-000000000005";
const requestId = "10000000-0000-4000-8000-000000000006";
const serviceKey = "store-admission-test-key-00000000";
function fixture() {
  const calls: string[] = [];
  const state = { paid: true, available: true, owned: true };
  const rpc: Rpc = async (name, args) => {
    calls.push(name);
    if (name === "cloud_controller_mas_binding") return {
      kind: "cloud", issuer: owner.issuer, ownerPrincipal: owner.principal,
      agentPrincipal: agent, masUser: "AGENT", ownerMasUser: "OWNER", deviceId: "CLOUD",
    };
    if (name === "matrix_agents_projection") {
      assert.deepEqual(args, { p_owner: owner.principal });
      return state.owned ? [{ id: assistant, principal: agent }] : [];
    }
    if (name === "matrix_read_agent_definition") {
      assert.deepEqual(args, { p_owner: owner.principal, p_assistant: assistant });
      return { assistant: { id: assistant } };
    }
    if (name === "cloud_controller_operation") return { state: "claimed" };
    if (name === "cloud_enrollment_create" || name === "cloud_owner_reader_enrollment_create") return { enrollment: { enrollmentId: requestId } };
    throw new Error("unexpected authority operation");
  };
  const options = {
    env: {} as Record<string, string | undefined>,
    config: () => ({ origin: "https://store.test", key: serviceKey }),
    transport: (async (url, init) => {
      calls.push("paid-content");
      assert.equal(String(url), "https://store.test/atum-store/paid-content");
      assert.deepEqual(verifyStoreAssertion(new Headers(init?.headers).get("X-Atum-Store-Assertion")!,
        { method: "GET", path: "/atum-store/paid-content", body: "" }, serviceKey),
      { principal: owner.principal, assistantId: assistant });
      return state.available ? Response.json({ hasPaidContent: state.paid }) : new Response(null, { status: 503 });
    }) as typeof fetch,
  };
  return { calls, state, rpc, options };
}
function post(body: unknown, controllerAuth = false) {
  return new Request("https://api.test/cloud", { method: "POST", headers: { "content-type": "application/json",
    ...(controllerAuth ? { authorization: "Bearer " + "c".repeat(43), "x-atum-controller": controller } : {}) },
  body: JSON.stringify(body) });
}
const mas: MasAuthority = { introspect: async () => null, agentUser: async () => ({ id: "", matrixUser: "" }),
  userStatus: async () => "active", session: async () => null };

test("default-off admission derives assistant from this owner and never turns unknown Store state into free", async () => {
  const f = fixture();
  await assert.rejects(admitCloudStoreAgent(owner, agent, f.rpc, f.options), { status: 403, reason: "not_eligible" });
  f.state.paid = false;
  await admitCloudStoreAgent(owner, agent, f.rpc, f.options);
  f.state.available = false;
  await assert.rejects(admitCloudStoreAgent(owner, agent, f.rpc, f.options), { status: 503 });
  f.state.owned = false;
  const before = f.calls.filter(x => x === "paid-content").length;
  await assert.rejects(admitCloudStoreAgent(owner, agent, f.rpc, f.options), { status: 403 });
  assert.equal(f.calls.filter(x => x === "paid-content").length, before);
});

test("paid enrollment refuses before executor creation; free and explicitly enabled enrollment proceed", async () => {
  const f = fixture();
  const handle = matrixCloudDomain(f.rpc, { enabled: () => true, store: f.options });
  const input = { requestId, kind: "cloud", agentPrincipal: agent, ownerDevice: "MAC", disclosureVersion: 1 };
  assert.equal((await handle(owner, post(input), "cloud-enrollments")).status, 403);
  assert.ok(!f.calls.includes("cloud_enrollment_create"));
  f.state.paid = false;
  assert.equal((await handle(owner, post(input), "cloud-enrollments")).status, 200);
  f.state.paid = true;
  f.options.env.ATUM_STORE_CLOUD_DELIVERY = "true";
  assert.equal((await handle(owner, post(input), "cloud-enrollments")).status, 200);
  f.options.env.ATUM_STORE_CLOUD_DELIVERY = "TRUE";
  assert.equal((await handle(owner, post(input), "cloud-enrollments")).status, 403);
});

test("purchase after enrollment closes fresh claim/dispatch without blocking completion or owner reader", async () => {
  const f = fixture();
  const handle = matrixCloudController({ issuer: owner.issuer }, mas, f.rpc, () => true, () => true, f.options);
  const input = { executorId: executor, protocol: 3, operation: "claim", roomId: "!room:test", eventId: "$turn",
    requestHash: "a".repeat(64), senderDevice: "MAC", admission: "automatic" };
  f.state.paid = false;
  assert.equal((await handle(post(input, true), ["invocations"])).status, 200);
  f.state.paid = true;
  for (const operation of ["claim", "dispatch"]) {
    f.calls.length = 0;
    assert.equal((await handle(post({ ...input, operation }, true), ["invocations"])).status, 403);
    assert.ok(!f.calls.includes("cloud_controller_operation"));
  }
  f.calls.length = 0;
  assert.equal((await handle(post({ operation: "dispatch", executorId: executor, protocol: 3,
    leaseToken: requestId, occurrenceId: requestId }, true), ["occurrences"])).status, 403);
  assert.ok(!f.calls.includes("cloud_controller_occurrence"));
  f.calls.length = 0;
  assert.equal((await handle(post({ ...input, operation: "complete" }, true), ["invocations"])).status, 200);
  assert.ok(!f.calls.includes("paid-content"));
  const domain = matrixCloudDomain(f.rpc, { enabled: () => true, store: f.options });
  assert.equal((await domain(owner, post({ requestId, kind: "owner_reader", ownerDevice: "MAC", disclosureVersion: 1 }), "cloud-enrollments")).status, 200);
});
