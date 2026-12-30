import assert from "node:assert/strict";
import { createHash, generateKeyPairSync, sign } from "node:crypto";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import { AGENT_SWEEP_SIGNATURE_ACTION, agentSweepExecutorResult, agentSweepSettingResult, matrixAgentSweep } from "./agent-sweep.ts";
import { agentHomeSignedBytes } from "./matrix-agent-home.ts";
import type { DomainIdentity, Rpc } from "./matrix-authority.ts";

const owner: DomainIdentity = { issuer: "https://mas.test/", subject: "OWNER", principal: "31600000-0000-4000-8000-000000000020" };
const assistant = "31600000-0000-4000-8000-000000000001";
const agentPrincipal = "31600000-0000-4000-8000-000000000002";
const activeProjection = () => [{ id: assistant, principal: agentPrincipal, status: "active" }];
const fixtureRoot = new URL("../../../../spec/agent-sweep/v1/fixtures/", import.meta.url);
const fixture = (name: string): any => JSON.parse(readFileSync(new URL(`${name}.json`, fixtureRoot), "utf8"));
const fixtureRootV11 = new URL("../../../../spec/agent-sweep/v1.1/fixtures/", import.meta.url);
const fixtureV11 = (name: string): any => JSON.parse(readFileSync(new URL(`${name}.json`, fixtureRootV11), "utf8"));
const fixtureRootV2 = new URL("../../../../spec/agent-sweep/v2/fixtures/", import.meta.url);
const fixtureV2 = (name: string): any => JSON.parse(readFileSync(new URL(`${name}.json`, fixtureRootV2), "utf8"));

function request(method: string, action: "background-sweep" | "background-sweep-executor", body?: unknown) {
  return new Request(`https://api.test/api/matrix/v1/agents/${assistant}/background-sweep${action.endsWith("executor") ? "/executor" : ""}`, {
    method,
    ...(body === undefined ? {} : { headers: { "content-type": "application/json" }, body: JSON.stringify(body) }),
  });
}

test("owner setting GET/POST derive identity and preserve revision conflict snapshots", async () => {
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const state = { mutation: fixture("setting.snapshot") as unknown };
  const rpc: Rpc = async (name, args) => {
    calls.push({ name, args });
    if (name === "matrix_agent_sweep_setting_read") return fixture("setting.snapshot");
    if (name === "matrix_agent_sweep_setting_mutate") return state.mutation;
    throw new Error(name);
  };
  const handle = matrixAgentSweep(rpc);
  const resource = { kind: "agent", id: assistant, action: "background-sweep" } as const;
  const read = await handle(owner, request("GET", resource.action), resource);
  assert.equal(read.status, 200);
  assert.deepEqual(await read.json(), fixture("setting.snapshot"));
  const written = await handle(owner, request("POST", resource.action, fixture("setting.write")), resource);
  assert.equal(written.status, 200);
  assert.deepEqual(calls, [
    { name: "matrix_agent_sweep_setting_read", args: { p_owner: owner.principal, p_assistant: assistant } },
    { name: "matrix_agent_sweep_setting_mutate", args: { p_owner: owner.principal, p_assistant: assistant, p_input: fixture("setting.write") } },
  ]);
  state.mutation = { _conflict: "revision", current: fixture("setting.snapshot") };
  const stale = await handle(owner, request("POST", resource.action, fixture("setting.write")), resource);
  assert.equal(stale.status, 409);
  assert.deepEqual(await stale.json(), fixture("setting.snapshot"));
});

test("owner setting bodies are exact and cannot inject owner, agent, model or cadence", async () => {
  const calls: string[] = [];
  const handle = matrixAgentSweep(async name => { calls.push(name); return fixture("setting.snapshot"); });
  const resource = { kind: "agent", id: assistant, action: "background-sweep" } as const;
  for (const extra of [{ owner: owner.principal }, { agentPrincipal: assistant }, { model: "nhat-thuc" },
    { intervalMs: 1 }, { roomId: "!forged:test" }]) {
    const response = await handle(owner, request("POST", resource.action, { ...fixture("setting.write"), ...extra }), resource);
    assert.equal(response.status, 400);
  }
  assert.deepEqual(calls, []);
  assert.equal((await handle(owner, request("PUT", resource.action, fixture("setting.write")), resource)).status, 400);
  assert.equal((await handle(owner, new Request(`https://api.test/api/matrix/v1/agents/${assistant}/background-sweep?owner=x`), resource)).status, 400);
});

function signedEnvelope(requestOverride?: Record<string, unknown>) {
  const { privateKey, publicKey } = generateKeyPairSync("ec", { namedCurve: "prime256v1" });
  const publicDer = publicKey.export({ format: "der", type: "spki" }) as Buffer;
  const envelope = structuredClone(fixture("native.dispatch-envelope"));
  if (requestOverride) {
    envelope.request = requestOverride;
    if (typeof requestOverride.occurrenceId === "string") envelope.fence.operation.id = requestOverride.occurrenceId;
  }
  envelope.meta.signerKeyId = createHash("sha256").update(publicDer).digest("base64url");
  envelope.meta.signature = "A".repeat(86);
  envelope.meta.signature = sign("sha256", agentHomeSignedBytes(AGENT_SWEEP_SIGNATURE_ACTION, envelope),
    { key: privateKey, dsaEncoding: "ieee-p1363" }).toString("base64url");
  return { envelope, publicKey: publicDer.toString("base64url") };
}

test("native executor verifies the pinned Mac signature before the runtime RPC", async () => {
  const { envelope, publicKey } = signedEnvelope();
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const rpc: Rpc = async (name, args) => {
    calls.push({ name, args });
    if (name === "agent_home_mac_executor_key") return {
      deviceServiceId: envelope.meta.deviceServiceId,
      keyEpoch: 1,
      keyId: envelope.meta.signerKeyId,
      publicKey,
      status: "active",
      activatedAtPlatform: envelope.meta.issuedAt - 1_000,
      retiredAtPlatform: null,
    };
    if (name === "matrix_agent_sweep_executor") return fixture("dispatch.native");
    throw new Error(name);
  };
  const handle = matrixAgentSweep(rpc, { now: () => envelope.meta.issuedAt + 1 });
  const resource = { kind: "agent", id: assistant, action: "background-sweep-executor" } as const;
  const response = await handle(owner, request("POST", resource.action, envelope), resource);
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), fixture("dispatch.native"));
  assert.deepEqual(calls.map(call => call.name), ["agent_home_mac_executor_key", "matrix_agent_sweep_executor"]);
  assert.deepEqual(calls[1]?.args, {
    p_owner: owner.principal,
    p_assistant: assistant,
    p_input: envelope,
    p_signer_key_id: envelope.meta.signerKeyId,
    p_signature_valid: true,
  });
});

test("native v2 execution injects current admission after signature verification", async () => {
  const { privateKey, publicKey } = generateKeyPairSync("ec", { namedCurve: "prime256v1" });
  const publicDer = publicKey.export({ format: "der", type: "spki" }) as Buffer;
  const envelope = structuredClone(fixtureV2("native.active-envelope"));
  envelope.meta.signerKeyId = createHash("sha256").update(publicDer).digest("base64url");
  envelope.meta.signature = "A".repeat(86);
  envelope.meta.signature = sign("sha256", agentHomeSignedBytes(AGENT_SWEEP_SIGNATURE_ACTION, envelope),
    { key: privateKey, dsaEncoding: "ieee-p1363" }).toString("base64url");
  const admission = fixtureV2("claim.normal").admittedSources;
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const rpc: Rpc = async (name, args) => {
    calls.push({ name, args });
    if (name === "agent_home_mac_executor_key") return {
      deviceServiceId: envelope.meta.deviceServiceId, keyEpoch: 1,
      keyId: envelope.meta.signerKeyId, publicKey: publicDer.toString("base64url"), status: "active",
      activatedAtPlatform: envelope.meta.issuedAt - 1_000, retiredAtPlatform: null,
    };
    if (name === "matrix_agents_projection") return activeProjection();
    if (name === "matrix_agent_sweep_executor_v2") return fixtureV2("dispatch.normal.native");
    throw new Error(name);
  };
  let projectedAgent: string | undefined;
  const handle = matrixAgentSweep(rpc, { now: () => envelope.meta.issuedAt + 1,
    sources: async (_owner, agent) => {
      projectedAgent = agent;
      return { access: {} as any, admission, gateRevision: 7 };
    } });
  const resource = { kind: "agent", id: assistant, action: "background-sweep-executor" } as const;
  const response = await handle(owner, request("POST", resource.action, envelope), resource);
  assert.equal(response.status, 200);
  assert.equal(projectedAgent, agentPrincipal);
  assert.deepEqual(await response.json(), fixtureV2("dispatch.normal.native"));
  assert.deepEqual(calls.at(-1), { name: "matrix_agent_sweep_executor_v2", args: {
    p_owner: owner.principal, p_assistant: assistant, p_input: envelope,
    p_signer_key_id: envelope.meta.signerKeyId, p_signature_valid: true,
    p_admitted_sources: admission,
    p_gate_revision: 7,
  } });
});

test("native v2 claim admits the four exact Mac descriptors only for its signed device", async () => {
  const { privateKey, publicKey } = generateKeyPairSync("ec", { namedCurve: "prime256v1" });
  const publicDer = publicKey.export({ format: "der", type: "spki" }) as Buffer;
  const envelope = structuredClone(fixtureV2("native.claim-envelope"));
  envelope.meta.signerKeyId = createHash("sha256").update(publicDer).digest("base64url");
  envelope.meta.signature = "A".repeat(86);
  envelope.meta.signature = sign("sha256", agentHomeSignedBytes(AGENT_SWEEP_SIGNATURE_ACTION, envelope),
    { key: privateKey, dsaEncoding: "ieee-p1363" }).toString("base64url");
  const binding = (revision = 12) => ({ connectionRef: `device:${envelope.meta.deviceServiceId}`,
    scopeRef: `home:${envelope.home.homeId}`, descriptorRevision: 1, authorityRevision: revision });
  const source = (id: string, kind: string, gate: string, operationRef: string) => ({
    descriptor: { id, kind, connectionRef: `device:${envelope.meta.deviceServiceId}`,
      optOutGate: gate, revision: 1, scopeRef: `home:${envelope.home.homeId}`,
      readCapabilities: [{ operationRef, backgroundSafe: true }],
      scan: { operationRef, cursorSemantics: "opaque-v1" },
      provenanceTags: ["device-derived"], policyTags: ["owner-only"] },
    binding: binding(),
  });
  const admission = { profile: "atum.agent-sources/1", snapshotRevision: 42,
    snapshotDigest: "c".repeat(64), sources: [
      source("mac_browser_history", "mac.browser-history", "browser", "mac.list_browser_history"),
      source("mac_files", "mac.files", "folders", "mac.list_recent_files"),
      source("mac_location", "mac.location", "location", "mac.read_city_location"),
      source("mac_messages", "mac.message-metadata", "messages", "mac.list_message_conversations"),
    ] } as any;
  const expected = { ...structuredClone(fixtureV2("claim.normal")), admittedSources: admission,
    sourceCursors: {}, cursorBindings: {} };
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const rpc: Rpc = async (name, args) => {
    calls.push({ name, args });
    if (name === "agent_home_mac_executor_key") return {
      deviceServiceId: envelope.meta.deviceServiceId, keyEpoch: 1,
      keyId: envelope.meta.signerKeyId, publicKey: publicDer.toString("base64url"), status: "active",
      activatedAtPlatform: envelope.meta.issuedAt - 1_000, retiredAtPlatform: null,
    };
    if (name === "matrix_agents_projection") return activeProjection();
    if (name === "matrix_agent_sweep_executor_v2") return expected;
    throw new Error(name);
  };
  const handle = matrixAgentSweep(rpc, { now: () => envelope.meta.issuedAt + 1,
    sources: async (_owner, agent, host) => {
      assert.equal(agent, agentPrincipal);
      assert.deepEqual(host, { kind: "native", deviceServiceId: envelope.meta.deviceServiceId });
      return { access: {} as any, admission, gateRevision: 12 };
    } });
  const resource = { kind: "agent", id: assistant, action: "background-sweep-executor" } as const;
  const response = await handle(owner, request("POST", resource.action, envelope), resource);
  assert.equal(response.status, 200);
  assert.deepEqual((await response.json() as any).admittedSources.sources.map((item: any) => item.descriptor.id),
    ["mac_browser_history", "mac_files", "mac_location", "mac_messages"]);
  assert.deepEqual(calls.at(-1)?.args.p_admitted_sources, admission);
  assert.equal(calls.at(-1)?.args.p_gate_revision, 12);
});

function offerSettlementEnvelope() {
  const requestBody = structuredClone(fixture("settle.offer"));
  requestBody.commit = { kind: "native", homeId: "31600000-0000-4000-8000-000000000042",
    homeEpoch: 4, executorTerm: 12, leaseId: requestBody.leaseToken };
  return signedEnvelope(requestBody);
}

function offerSettlementHandle(options: {
  status: string;
  inlineResult?: unknown;
  inlineError?: Error;
}) {
  const signed = offerSettlementEnvelope();
  const outboxId = fixture("settlement.offer").publication.outboxId as string;
  const calls: string[] = [];
  const rpc: Rpc = async (name, args) => {
    calls.push(name);
    if (name === "agent_home_mac_executor_key") return {
      deviceServiceId: signed.envelope.meta.deviceServiceId, keyEpoch: 1,
      keyId: signed.envelope.meta.signerKeyId, publicKey: signed.publicKey, status: "active",
      activatedAtPlatform: signed.envelope.meta.issuedAt - 1_000, retiredAtPlatform: null,
    };
    if (name === "matrix_agents_projection") {
      assert.deepEqual(args, { p_owner: owner.principal });
      return activeProjection();
    }
    if (name === "matrix_agent_sweep_executor") return fixture("settlement.offer");
    if (name === "agent_home_publication_status") {
      assert.deepEqual(args, { p_owner: owner.principal, p_agent: agentPrincipal, p_outbox: outboxId });
      return { outboxId, state: options.status, eventId: options.status === "published" ? "$published:test" : null,
        reason: options.status === "refused" ? "matrix_error" : options.status === "uncertain" ? "effect_unknown" : null };
    }
    throw new Error(name);
  };
  const handle = matrixAgentSweep(rpc, {
    now: () => signed.envelope.meta.issuedAt + 1,
    inlinePublish: async () => {
      if (options.inlineError) throw options.inlineError;
      return options.inlineResult;
    },
  });
  const resource = { kind: "agent", id: assistant, action: "background-sweep-executor" } as const;
  return { handle, envelope: signed.envelope, resource, outboxId, calls };
}

const publishedInline = { claimed: 1, published: 1, refused: 0, retryScheduled: 0, completionPending: 0,
  receiptsCompleted: 0, sessionRevocationPending: 0 };

test("native offer settlement publishes inline and answers only durable publication", async () => {
  const published = offerSettlementHandle({ status: "published", inlineResult: publishedInline });
  const response = await published.handle(owner, request("POST", published.resource.action, published.envelope),
    published.resource);
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), fixture("settlement.offer"));
  assert.equal(published.calls.filter(name => name === "agent_home_publication_status").length, 0,
    "a worker that published needs no status fallback");

  const retry = offerSettlementHandle({ status: "queued",
    inlineResult: { ...publishedInline, published: 0, retryScheduled: 1 } });
  const retried = await retry.handle(owner, request("POST", retry.resource.action, retry.envelope), retry.resource);
  assert.equal(retried.status, 503, "a scheduled publication retry is not answered as done");
  assert.equal((await retried.json() as { details?: { reason?: string } }).details?.reason, "publication_pending");

  const pending = offerSettlementHandle({ status: "sending",
    inlineResult: { ...publishedInline, published: 0, completionPending: 1 } });
  assert.equal((await pending.handle(owner, request("POST", pending.resource.action, pending.envelope),
    pending.resource)).status, 503, "an unconfirmed Matrix PUT is not answered as done");

  const replay = offerSettlementHandle({ status: "published",
    inlineResult: { ...publishedInline, claimed: 0, published: 0 } });
  assert.equal((await replay.handle(owner, request("POST", replay.resource.action, replay.envelope),
    replay.resource)).status, 200, "an already-published replay is recognised from the durable row");

  for (const status of ["refused", "uncertain", "partial"]) {
    const terminal = offerSettlementHandle({ status,
      inlineResult: { ...publishedInline, published: 0, refused: status === "refused" ? 1 : 0 } });
    assert.equal((await terminal.handle(owner, request("POST", terminal.resource.action, terminal.envelope),
      terminal.resource)).status, 200, `terminal ${status} publication is acknowledged as durable`);
  }

  const failure = offerSettlementHandle({ status: "published", inlineError: new Error("transport unavailable") });
  assert.equal((await failure.handle(owner, request("POST", failure.resource.action, failure.envelope),
    failure.resource)).status, 503,
  "a failed send makes the caller replay the identical cached settlement");
});

function signedReleaseEnvelope(): { envelope: any; publicKey: string } {
  const { privateKey, publicKey } = generateKeyPairSync("ec", { namedCurve: "prime256v1" });
  const publicDer = publicKey.export({ format: "der", type: "spki" }) as Buffer;
  const envelope = structuredClone(fixtureV11("native.release-envelope"));
  envelope.meta.signerKeyId = createHash("sha256").update(publicDer).digest("base64url");
  envelope.meta.signature = "A".repeat(86);
  envelope.meta.signature = sign("sha256", agentHomeSignedBytes(AGENT_SWEEP_SIGNATURE_ACTION, envelope),
    { key: privateKey, dsaEncoding: "ieee-p1363" }).toString("base64url");
  return { envelope, publicKey: publicDer.toString("base64url") };
}

test("native nudge release is signed, forwarded and validated by the 1.1 release schema", async () => {
  const signed = signedReleaseEnvelope();
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const rpc: Rpc = async (name, args) => {
    calls.push({ name, args });
    if (name === "agent_home_mac_executor_key") return {
      deviceServiceId: signed.envelope.meta.deviceServiceId, keyEpoch: 1,
      keyId: signed.envelope.meta.signerKeyId, publicKey: signed.publicKey, status: "active",
      activatedAtPlatform: signed.envelope.meta.issuedAt - 1_000, retiredAtPlatform: null,
    };
    if (name === "matrix_agent_sweep_executor") return fixtureV11("release.released");
    throw new Error(name);
  };
  const handle = matrixAgentSweep(rpc, { now: () => signed.envelope.meta.issuedAt + 1 });
  const resource = { kind: "agent", id: assistant, action: "background-sweep-executor" } as const;
  const response = await handle(owner, request("POST", resource.action, signed.envelope), resource);
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), fixtureV11("release.released"));
  assert.deepEqual(calls.map(call => call.name), ["agent_home_mac_executor_key", "matrix_agent_sweep_executor"]);
  assert.deepEqual(calls[1]?.args, {
    p_owner: owner.principal, p_assistant: assistant, p_input: signed.envelope,
    p_signer_key_id: signed.envelope.meta.signerKeyId, p_signature_valid: true,
  });

  const unmetered = structuredClone(signed.envelope);
  unmetered.request.usage = { ...unmetered.request.usage, modelAttempts: 0, inputTokens: 1 };
  const rejected = await handle(owner, request("POST", resource.action, unmetered), resource);
  assert.equal(rejected.status, 400, "a zero-attempt release cannot claim metered tokens");

  const retiring: Rpc = async name => {
    if (name === "agent_home_mac_executor_key") return {
      deviceServiceId: signed.envelope.meta.deviceServiceId, keyEpoch: 1,
      keyId: signed.envelope.meta.signerKeyId, publicKey: signed.publicKey, status: "active",
      activatedAtPlatform: signed.envelope.meta.issuedAt - 1_000, retiredAtPlatform: null,
    };
    return fixtureV11("release.retired");
  };
  const retired = await matrixAgentSweep(retiring, { now: () => signed.envelope.meta.issuedAt + 1 })(
    owner, request("POST", resource.action, signed.envelope), resource);
  assert.equal(retired.status, 200);
  assert.deepEqual(await retired.json(), fixtureV11("release.retired"));
  assert.deepEqual(agentSweepExecutorResult("release", fixtureV11("release.retired")), fixtureV11("release.retired"));
  assert.throws(() => agentSweepExecutorResult("release", fixtureV11("settlement.warmup-offer")));
});

test("owner bearer alone, stale signatures and malformed runtime answers fail closed", async () => {
  const signed = signedEnvelope();
  let calls = 0;
  const rpc: Rpc = async name => {
    calls += 1;
    if (name === "agent_home_mac_executor_key") return {
      deviceServiceId: signed.envelope.meta.deviceServiceId, keyEpoch: 1, keyId: signed.envelope.meta.signerKeyId,
      publicKey: signed.publicKey, status: "active", activatedAtPlatform: 1, retiredAtPlatform: null,
    };
    return { profile: "atum.agent-sweep/1", decision: "dispatched", authorization: {} };
  };
  const resource = { kind: "agent", id: assistant, action: "background-sweep-executor" } as const;
  const missing = matrixAgentSweep(rpc, { now: () => signed.envelope.meta.issuedAt + 1 });
  assert.equal((await missing(owner, request("POST", resource.action, signed.envelope.request), resource)).status, 400);
  assert.equal(calls, 0);
  const stale = matrixAgentSweep(rpc, { now: () => signed.envelope.meta.expiresAt + 1 });
  assert.equal((await stale(owner, request("POST", resource.action, signed.envelope), resource)).status, 401);
  assert.equal(calls, 0);
  const bad = structuredClone(signed.envelope); bad.meta.signature = "B".repeat(86);
  assert.equal((await missing(owner, request("POST", resource.action, bad), resource)).status, 401);
  assert.equal(calls, 1, "only the pinned key lookup happened before signature rejection");
  assert.equal((await missing(owner, request("POST", resource.action, signed.envelope), resource)).status, 503,
    "a malformed SQL answer is not forwarded");
});

test("result validators reject native authorization on cloud and unknown setting fields", () => {
  assert.throws(() => agentSweepSettingResult({ ...fixture("setting.snapshot"), owner: owner.principal }));
  assert.deepEqual(agentSweepExecutorResult("claim", fixture("claim.defer")), fixture("claim.defer"));
  assert.throws(() => agentSweepExecutorResult("settle", fixture("dispatch.native")));
});

function signedV2OfferSettlementEnvelope() {
  const { privateKey, publicKey } = generateKeyPairSync("ec", { namedCurve: "prime256v1" });
  const publicDer = publicKey.export({ format: "der", type: "spki" }) as Buffer;
  const envelope = structuredClone(fixtureV2("native.active-envelope"));
  const requestBody = structuredClone(fixtureV2("settle.normal-offer"));
  requestBody.commit = {
    kind: "native",
    homeId: envelope.fence.homeId,
    homeEpoch: envelope.fence.homeEpoch,
    executorTerm: envelope.fence.executorTerm,
    leaseId: requestBody.leaseToken,
  };
  envelope.request = requestBody;
  envelope.fence.operation.id = requestBody.occurrenceId;
  envelope.meta.signerKeyId = createHash("sha256").update(publicDer).digest("base64url");
  envelope.meta.signature = "A".repeat(86);
  envelope.meta.signature = sign("sha256", agentHomeSignedBytes(AGENT_SWEEP_SIGNATURE_ACTION, envelope),
    { key: privateKey, dsaEncoding: "ieee-p1363" }).toString("base64url");
  return { envelope, publicKey: publicDer.toString("base64url") };
}

test("native v2 settlement resolves distinct agent principal for sources and publication status and fails closed when unresolvable", async () => {
  assert.notEqual(assistant, agentPrincipal);
  const signed = signedV2OfferSettlementEnvelope();
  const admission = fixtureV2("claim.normal").admittedSources;
  const settlement = fixtureV2("settlement.normal-offer");
  const outboxId = settlement.publication.outboxId as string;
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const sourceAgents: string[] = [];
  const rpc: Rpc = async (name, args) => {
    calls.push({ name, args });
    if (name === "agent_home_mac_executor_key") return {
      deviceServiceId: signed.envelope.meta.deviceServiceId, keyEpoch: 1,
      keyId: signed.envelope.meta.signerKeyId, publicKey: signed.publicKey, status: "active",
      activatedAtPlatform: signed.envelope.meta.issuedAt - 1_000, retiredAtPlatform: null,
    };
    if (name === "matrix_agents_projection") return activeProjection();
    if (name === "matrix_agent_sweep_executor_v2") return settlement;
    if (name === "agent_home_publication_status") {
      return { outboxId, state: "published", eventId: "$published:test", reason: null };
    }
    throw new Error(name);
  };
  const handle = matrixAgentSweep(rpc, {
    now: () => signed.envelope.meta.issuedAt + 1,
    sources: async (_owner, agent) => {
      sourceAgents.push(agent);
      return { access: {} as any, admission, gateRevision: 7 };
    },
    inlinePublish: async () => ({ ...publishedInline, claimed: 0, published: 0 }),
  });
  const resource = { kind: "agent", id: assistant, action: "background-sweep-executor" } as const;
  const response = await handle(owner, request("POST", resource.action, signed.envelope), resource);
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), settlement);
  assert.deepEqual(sourceAgents, [agentPrincipal]);
  assert.deepEqual(calls.map(call => call.name), [
    "agent_home_mac_executor_key",
    "matrix_agents_projection",
    "matrix_agent_sweep_executor_v2",
    "agent_home_publication_status",
  ]);
  assert.equal(calls[2]?.args.p_assistant, assistant);
  assert.deepEqual(calls[3]?.args, {
    p_owner: owner.principal,
    p_agent: agentPrincipal,
    p_outbox: outboxId,
  });

  // Fail closed on v2 when the assistant ID cannot be resolved to an active principal.
  const retired = "31600000-0000-4000-8000-000000000006";
  for (const [label, routeId, projection, expectedStatus, expectedReason] of [
    ["unknown assistant", assistant, [], 403, undefined],
    ["retired assistant", retired, [{ id: assistant, principal: agentPrincipal, status: "active",
      retired_agents: [{ id: retired, principal: "31600000-0000-4000-8000-000000000008", status: "retired" }] }], 403, undefined],
    ["principal passed as route id", agentPrincipal, activeProjection(), 403, undefined],
    ["malformed projection", assistant, [{ id: assistant, status: "active" }], 503, "store_unavailable"],
    ["duplicate assistant row", assistant, [
      { id: assistant, principal: agentPrincipal, status: "active" },
      { id: assistant, principal: "31600000-0000-4000-8000-000000000009", status: "active" },
    ], 503, "store_unavailable"],
  ] as const) {
    let sourcesCalled = false;
    let executorCalled = false;
    const failHandle = matrixAgentSweep(async name => {
      if (name === "agent_home_mac_executor_key") return {
        deviceServiceId: signed.envelope.meta.deviceServiceId, keyEpoch: 1,
        keyId: signed.envelope.meta.signerKeyId, publicKey: signed.publicKey, status: "active",
        activatedAtPlatform: signed.envelope.meta.issuedAt - 1_000, retiredAtPlatform: null,
      };
      if (name === "matrix_agents_projection") return projection;
      if (name === "matrix_agent_sweep_executor_v2") { executorCalled = true; return settlement; }
      throw new Error(name);
    }, {
      now: () => signed.envelope.meta.issuedAt + 1,
      sources: async () => { sourcesCalled = true; return { access: {} as any, admission, gateRevision: 7 }; },
    });
    const failed = await failHandle(owner,
      new Request(`https://api.test/api/matrix/v1/agents/${routeId}/background-sweep/executor`, {
        method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(signed.envelope),
      }),
      { kind: "agent", id: routeId, action: "background-sweep-executor" });
    assert.equal(failed.status, expectedStatus, label);
    if (expectedReason) {
      assert.equal((await failed.json() as { details?: { reason?: string } }).details?.reason, expectedReason, label);
    }
    assert.equal(sourcesCalled, false, `${label}: sources must not run`);
    assert.equal(executorCalled, false, `${label}: executor RPC must not run`);
  }

  // Fail closed on v1 settlement status fallback when principal cannot be resolved.
  const v1Signed = offerSettlementEnvelope();
  let statusCalled = false;
  const v1Unresolvable = matrixAgentSweep(async name => {
    if (name === "agent_home_mac_executor_key") return {
      deviceServiceId: v1Signed.envelope.meta.deviceServiceId, keyEpoch: 1,
      keyId: v1Signed.envelope.meta.signerKeyId, publicKey: v1Signed.publicKey, status: "active",
      activatedAtPlatform: v1Signed.envelope.meta.issuedAt - 1_000, retiredAtPlatform: null,
    };
    if (name === "matrix_agent_sweep_executor") return fixture("settlement.offer");
    if (name === "matrix_agents_projection") return [];
    if (name === "agent_home_publication_status") {
      statusCalled = true;
      return { outboxId: fixture("settlement.offer").publication.outboxId, state: "published", eventId: "$x:test", reason: null };
    }
    throw new Error(name);
  }, {
    now: () => v1Signed.envelope.meta.issuedAt + 1,
    inlinePublish: async () => ({ ...publishedInline, claimed: 0, published: 0 }),
  });
  const pending = await v1Unresolvable(owner, request("POST", resource.action, v1Signed.envelope), resource);
  assert.equal(pending.status, 503);
  assert.equal((await pending.json() as { details?: { reason?: string } }).details?.reason, "publication_pending");
  assert.equal(statusCalled, false, "publication status must not be queried without a resolved principal");
});
