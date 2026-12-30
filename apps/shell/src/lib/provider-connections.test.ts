import assert from "node:assert/strict";
import test from "node:test";

import { CloudAuthorityError } from "./cloud-execution-authority.ts";
import { providerConnections, providerConnectionsStatus } from "./provider-connections.ts";
import {
  openProviderKey, providerCustody, sealProviderKey, PROVIDER_CONNECTIONS_PROFILE,
  type ProviderCustody,
} from "./provider-connection-custody.ts";
import { activeProviderCalls, beginProviderCall } from "./provider-connection-inflight.ts";

const owner = { issuer: "https://issuer.test", subject: "owner", principal: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa" };
const other = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb";
const requestId = "cccccccc-cccc-4ccc-8ccc-cccccccccccc";
const key = Buffer.alloc(32, 7);
const env = { ATUM_PROVIDER_CONNECTION_SEALING_KEY: key.toString("base64url") };
const custody = providerCustody(env) as ProviderCustody;
const fixedRandom = (size: number) => Buffer.alloc(size, 9);
const plaintext = "sk-synthetic-opencode-go-key";

function status(state: "connected" | "disconnected", revision: number) {
  const models = [{ id: "glm-5.2", displayName: "GLM-5.2", efforts: ["low", "medium", "high"],
    defaultEffort: "medium", contextBudget: 131072, outputBudget: 16384 }];
  return {
    profile: PROVIDER_CONNECTIONS_PROFILE, revision,
    connections: [state === "connected"
      ? { provider: "opencode_go", state, revision, models, modelPolicy: "subscription", connectedAt: 1, keyVersion: 1 }
      : { provider: "opencode_go", state, revision, models, modelPolicy: "none" }],
  };
}

function request(path: string, method: "GET" | "POST", body?: unknown) {
  return new Request(`https://api.atum.test${path}`, {
    method,
    ...(body === undefined ? {} : { headers: { "content-type": "application/json" }, body: JSON.stringify(body) }),
  });
}

test("sealed custody is owner- and provider-bound and never returns plaintext on failure", () => {
  assert.ok(custody);
  const sealed = sealProviderKey(plaintext, custody, "opencode_go", owner.principal, fixedRandom);
  assert.match(sealed, /^v1[.]/u);
  assert.equal(openProviderKey(sealed, custody, "opencode_go", owner.principal), plaintext);
  assert.throws(() => openProviderKey(sealed, custody, "opencode_go", other), (error: unknown) =>
    error instanceof CloudAuthorityError && error.status === 503 && !String(error.message).includes("synthetic"));
  const damaged = `${sealed.slice(0, -1)}${sealed.endsWith("A") ? "B" : "A"}`;
  assert.throws(() => openProviderKey(damaged, custody, "opencode_go", owner.principal));
  assert.throws(() => sealProviderKey("short", custody, "opencode_go", owner.principal, fixedRandom));
  assert.equal(providerCustody({}), null);
  assert.equal(providerCustody({ ATUM_PROVIDER_CONNECTION_SEALING_KEY: "not-a-key" }), null);
});

test("status parsing rebuilds only known fields and never carries a credential", () => {
  const parsed = providerConnectionsStatus(status("connected", 1));
  assert.equal(parsed.connections[0].state, "connected");
  assert.ok(!JSON.stringify(parsed).includes("secret"));
  assert.throws(() => providerConnectionsStatus({ ...status("connected", 1), secretCiphertext: "v1.x" }));
  assert.throws(() => providerConnectionsStatus(status("disconnected", 0).connections[0]));
  const leaked = status("connected", 1) as Record<string, unknown>;
  leaked.connections = [{ ...(leaked.connections as unknown[])[0] as object, secretCiphertext: "v1.x" }];
  assert.throws(() => providerConnectionsStatus(leaked));
});

test("Atum Free connects only for the pilot owner and seals under its own purpose", async () => {
  const key = "sk-or-v1-" + "f".repeat(64);
  const domain = providerConnections(async (name, args) => {
    assert.equal(name, "provider_connection_connect");
    assert.deepEqual(Object.keys(args).sort(), ["p_input", "p_owner"]);
    const input = args.p_input as Record<string, unknown>;
    assert.equal(openProviderKey(String(input.secretCiphertext), custody, "openrouter_free", owner.principal), key);
    assert.throws(() => openProviderKey(String(input.secretCiphertext), custody, "opencode_go", owner.principal));
    const reply = status("connected", 1);
    return { ...reply, connections: [{
      ...reply.connections[0], provider: "openrouter_free", models: [], keyHash: input.keyHash, eligibleAgents: [other],
    }] };
  }, { env: () => ({ ...env, ATUM_FREE_PILOT_OWNERS: owner.principal }) });
  const connect = () => request("/provider-connections/connect", "POST", {
    profile: PROVIDER_CONNECTIONS_PROFILE, requestId, provider: "openrouter_free", credential: { kind: "api_key", value: key },
  });
  const resource = { kind: "provider-connections", action: "connect" } as const;
  assert.equal((await domain({ ...owner, principal: other }, connect(), resource)).status, 403);
  const response = await domain(owner, connect(), resource);
  assert.equal(response.status, 200);
  assert.ok(!(await response.text()).includes(key));
});

test("the owner is derived from authentication; a body naming it is refused before SQL", async () => {
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const domain = providerConnections(async (name, args) => {
    calls.push({ name, args });
    return status("connected", 1);
  }, { env: () => env });
  for (const body of [
    { profile: PROVIDER_CONNECTIONS_PROFILE, requestId, provider: "opencode_go",
      credential: { kind: "api_key", value: plaintext }, owner: other },
    { profile: PROVIDER_CONNECTIONS_PROFILE, requestId, provider: "opencode_go",
      credential: { kind: "api_key", value: plaintext }, principal: other },
    { profile: PROVIDER_CONNECTIONS_PROFILE, requestId, provider: "opencode_go",
      credential: { kind: "api_key", value: plaintext }, apiKey: plaintext },
  ]) {
    const response = await domain(owner, request("/api/matrix/v1/provider-connections/connect", "POST", body),
      { kind: "provider-connections", action: "connect" });
    assert.equal(response.status, 400);
  }
  assert.deepEqual(calls, []);
});

test("connect sends only sealed bytes to SQL and never reflects the key", async () => {
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const logs: string[] = [];
  const original = console.info;
  console.info = (...values: unknown[]) => { logs.push(values.map(String).join(" ")); };
  try {
    const domain = providerConnections(async (name, args) => {
      calls.push({ name, args });
      return status("connected", 1);
    }, { env: () => env });
    const response = await domain(owner, request("/api/matrix/v1/provider-connections/connect", "POST", {
      profile: PROVIDER_CONNECTIONS_PROFILE, requestId, provider: "opencode_go",
      credential: { kind: "api_key", value: plaintext },
    }), { kind: "provider-connections", action: "connect" });
    assert.equal(response.status, 200);
    const text = await response.text();
    assert.ok(!text.includes(plaintext));
    assert.ok(!text.includes("secretCiphertext"));
    const call = calls[0]!;
    assert.equal(call.name, "provider_connection_connect");
    assert.equal(call.args.p_owner, owner.principal);
    const input = call.args.p_input as Record<string, unknown>;
    assert.match(String(input.secretCiphertext), /^v1[.]/u);
    assert.ok(!JSON.stringify(call.args).includes(plaintext));
    assert.equal(openProviderKey(String(input.secretCiphertext), custody, "opencode_go", owner.principal), plaintext);
    assert.equal(logs.join("\n").includes(plaintext), false);
  } finally { console.info = original; }
});

test("status is a bare owner GET; disconnect aborts in-flight calls and preserves CAS", async () => {
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const domain = providerConnections(async (name, args) => {
    calls.push({ name, args });
    if (name === "provider_connection_revoke" && args.p_input
      && (args.p_input as Record<string, unknown>).expectedRevision === 0) {
      return { _providerConnectionError: { reason: "revision_conflict", revision: 2 } };
    }
    return status("disconnected", 2);
  }, { env: () => env });
  assert.equal((await domain(owner, request("/api/matrix/v1/provider-connections?x=1", "GET"), "provider-connections")).status, 400);
  const read = await domain(owner, request("/api/matrix/v1/provider-connections", "GET"), "provider-connections");
  assert.equal(read.status, 200);
  assert.equal(((await read.json()) as { connections: Array<{ state: string }> }).connections[0]!.state, "disconnected");

  const first = beginProviderCall(owner.principal, "opencode_go");
  assert.equal(activeProviderCalls(owner.principal, "opencode_go"), 1);
  const conflict = await domain(owner, request("/api/matrix/v1/provider-connections/disconnect", "POST", {
    profile: PROVIDER_CONNECTIONS_PROFILE, requestId, provider: "opencode_go", expectedRevision: 0,
  }), { kind: "provider-connections", action: "disconnect" });
  assert.equal(conflict.status, 409);
  assert.deepEqual(await conflict.json(), { error: "matrix_409", details: { reason: "revision_conflict" }, revision: 2 });

  const response = await domain(owner, request("/api/matrix/v1/provider-connections/disconnect", "POST", {
    profile: PROVIDER_CONNECTIONS_PROFILE, requestId, provider: "opencode_go", expectedRevision: 2,
  }), { kind: "provider-connections", action: "disconnect" });
  assert.equal(response.status, 200);
  assert.equal(first.signal.aborted, true);
  assert.equal(activeProviderCalls(owner.principal, "opencode_go"), 0);
  first.release();
});

test("a revoke aborts in-flight calls even when its answer cannot be parsed", async () => {
  const domain = providerConnections(async (name) => name === "provider_connection_revoke"
    ? { unexpected: true } : status("connected", 1), { env: () => env });
  const call = beginProviderCall(owner.principal, "opencode_go");
  assert.equal(activeProviderCalls(owner.principal, "opencode_go"), 1);
  const response = await domain(owner, request("/api/matrix/v1/provider-connections/disconnect", "POST", {
    profile: PROVIDER_CONNECTIONS_PROFILE, requestId, provider: "opencode_go", expectedRevision: 1,
  }), { kind: "provider-connections", action: "disconnect" });
  assert.equal(response.status, 503);
  assert.equal(call.signal.aborted, true);
  assert.equal(activeProviderCalls(owner.principal, "opencode_go"), 0);
  call.release();
});
