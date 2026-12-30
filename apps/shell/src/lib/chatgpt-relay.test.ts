import assert from "node:assert/strict";
import test from "node:test";

import { chatGptRelay } from "./chatgpt-relay.ts";
import { matrixDomainHandler } from "./matrix-authority.ts";

const owner = { issuer: "https://issuer.test", subject: "owner", principal: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa" };
const device = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb";
const requestId = "cccccccc-cccc-4ccc-8ccc-cccccccccccc";
const model = { id: "gpt-5.6-luna", displayName: "GPT-5.6 Luna", efforts: ["low", "medium", "high"],
  defaultEffort: "medium", contextBudget: 196608, outputBudget: 16384 };
const enabled = { profile: "atum.chatgpt-relay/1", revision: 1, state: "enabled", deviceServiceId: device,
  selectedAt: 1, models: [model] };

function request(path: string, method: "GET" | "POST", body?: unknown) {
  return new Request(`https://api.atum.test${path}`, { method,
    ...(body === undefined ? {} : { headers: { "content-type": "application/json" }, body: JSON.stringify(body) }) });
}

test("relay enable derives the owner and carries only device/model metadata", async () => {
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const domain = chatGptRelay(async (name, args) => { calls.push({ name, args }); return enabled; });
  const response = await domain(owner, request("/api/matrix/v1/chatgpt-relay/enable", "POST", {
    profile: "atum.chatgpt-relay/1", requestId, deviceServiceId: device, models: [model],
  }), { kind: "chatgpt-relay", action: "enable" });
  assert.equal(response.status, 200);
  assert.equal(calls[0]?.name, "chatgpt_relay_enable");
  assert.equal(calls[0]?.args.p_owner, owner.principal);
  const wire = JSON.stringify(calls[0]?.args);
  assert.doesNotMatch(wire, /refresh|access.?token|authorization|oauth|secret|content/iu);
});

test("credential-shaped or owner-declared enable bodies are refused before SQL", async () => {
  const calls: unknown[] = [];
  const domain = chatGptRelay(async (...args) => { calls.push(args); return enabled; });
  for (const extra of [{ owner: owner.principal }, { refreshToken: "synthetic" }, { authorization: "synthetic" }]) {
    const response = await domain(owner, request("/api/matrix/v1/chatgpt-relay/enable", "POST", {
      profile: "atum.chatgpt-relay/1", requestId, deviceServiceId: device, models: [model], ...extra,
    }), { kind: "chatgpt-relay", action: "enable" });
    assert.equal(response.status, 400);
  }
  assert.deepEqual(calls, []);
});

test("status is no-store and disable preserves the revision fence", async () => {
  const domain = chatGptRelay(async (name, args) => {
    if (name === "chatgpt_relay_disable" && (args.p_input as { expectedRevision: number }).expectedRevision === 0) {
      return { _chatgptRelayError: { reason: "revision_conflict", revision: 1 } };
    }
    return name === "chatgpt_relay_status" ? enabled : { profile: "atum.chatgpt-relay/1", revision: 2,
      state: "disabled", models: [] };
  });
  const status = await domain(owner, request("/api/matrix/v1/chatgpt-relay", "GET"), "chatgpt-relay");
  assert.equal(status.status, 200);
  assert.match(status.headers.get("cache-control") ?? "", /no-store/u);
  const conflict = await domain(owner, request("/api/matrix/v1/chatgpt-relay/disable", "POST", {
    profile: "atum.chatgpt-relay/1", requestId, expectedRevision: 0,
  }), { kind: "chatgpt-relay", action: "disable" });
  assert.equal(conflict.status, 400, "the contract refuses revision zero before SQL");
  const disabled = await domain(owner, request("/api/matrix/v1/chatgpt-relay/disable", "POST", {
    profile: "atum.chatgpt-relay/1", requestId, expectedRevision: 1,
  }), { kind: "chatgpt-relay", action: "disable" });
  assert.equal(disabled.status, 200);
  assert.equal((await disabled.json() as { state: string }).state, "disabled");
});


test("expired domain auth returns 401 before relay publication or any owner SQL", async () => {
  let sqlCalls = 0;
  const unexpected = async (): Promise<never> => { throw new Error("unexpected MAS operation"); };
  const handle = matrixDomainHandler({ issuer: owner.issuer, nativeClientId: "desktop" }, {
    introspect: async () => ({ active: false }), userStatus: unexpected, session: unexpected, agentUser: unexpected,
  }, async () => { sqlCalls++; throw new Error("unexpected SQL"); });
  for (const [resource, method, path] of [
    ["chatgpt-relay", "GET", "/api/matrix/v1/chatgpt-relay"],
    [{ kind: "chatgpt-relay", action: "enable" }, "POST", "/api/matrix/v1/chatgpt-relay/enable"],
  ] as const) {
    const response = await handle(new Request(`https://api.atum.test${path}`, {
      method, headers: { authorization: "Bearer synthetic-expired-domain-token" },
    }), resource);
    assert.equal(response.status, 401);
    assert.match(response.headers.get("cache-control") ?? "", /no-store/u);
    assert.doesNotMatch(await response.text(), /synthetic-expired-domain-token/u);
  }
  assert.equal(sqlCalls, 0);
});
