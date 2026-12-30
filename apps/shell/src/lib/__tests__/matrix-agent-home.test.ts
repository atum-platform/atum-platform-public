import assert from "node:assert/strict";
import { createHash, generateKeyPairSync, sign } from "node:crypto";
import { test } from "vitest";
import {
  matrixAgentHome,
  agentHomeSignedBytes,
  AGENT_HOME_PLACEMENT_WIRE_VERSION,
  AGENT_HOME_UNLEDGERED_WIRE_VERSION,
  AGENT_HOME_WIRE_HEADER,
} from "../matrix-agent-home.ts";
import { domainRpcError } from "../domain-rpc-error.ts";
import { cloudFailure } from "../matrix-cloud-domain.ts";

const owner = { issuer: "https://issuer.test", subject: "owner", principal: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa" };
const agent = "11111111-1111-4111-8111-111111111111";
const home = "99999999-9999-4999-8999-999999999999";
const device = "dddddddd-dddd-4ddd-8ddd-dddddddddddd";
const lease = "88888888-8888-4888-8888-888888888888";
const operationId = "eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee";
const moveId = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
const checkpointId = "66666666-6666-4666-8666-666666666666";
const { publicKey, privateKey } = generateKeyPairSync("ec", { namedCurve: "prime256v1" });
const publicDer = publicKey.export({ format: "der", type: "spki" });
const publicB64 = publicDer.toString("base64url");
const keyId = createHash("sha256").update(publicDer).digest("base64url");
const now = 1_800_000_000_000;

const location = { kind: "mac" as const, deviceServiceId: device };
const fence = {
  ownerUserId: "@owner:atum.example",
  agentPrincipal: agent,
  homeId: home,
  homeEpoch: 4,
  executorTerm: 12,
  leaseId: lease,
  leaseExpiresAtPlatform: now + 60_000,
  operation: { kind: "invocation" as const, id: operationId },
};
const placement = {
  ownerUserId: "@owner:atum.example",
  agentPrincipal: agent,
  homeId: home,
  location,
  homeEpoch: 4,
  placementRevision: 9,
  selectedGeneration: 12,
  rollbackFloorGeneration: 10,
  activeMove: null,
  policyRevision: 2,
};
const keyRecord = {
  deviceServiceId: device,
  keyEpoch: 3,
  keyId,
  publicKey: publicB64,
  status: "active",
  activatedAtPlatform: now - 60_000,
  retiredAtPlatform: null,
};
const unsignedMeta = {
  requestId: "44444444-4444-4444-8444-444444444444",
  commandId: "55555555-5555-4555-8555-555555555555",
  signer: "mac_executor" as const,
  signerKeyId: keyId,
  deviceServiceId: device,
  sequence: 12,
  issuedAt: now - 1_000,
  expiresAt: now + 15_000,
  nonce: "C".repeat(43),
};
const replay = {
  commandId: unsignedMeta.commandId,
  sequence: unsignedMeta.sequence,
  issuedAt: unsignedMeta.issuedAt,
  expiresAt: unsignedMeta.expiresAt,
  nonce: unsignedMeta.nonce,
};

function signed<T extends Record<string, unknown>>(action: string, value: T) {
  const input = { ...value, meta: { ...unsignedMeta, signature: "A".repeat(86) } };
  input.meta.signature = sign("sha256", agentHomeSignedBytes(action, input), {
    key: privateKey, dsaEncoding: "ieee-p1363",
  }).toString("base64url");
  return input;
}

function request(path: string, method: string, body?: unknown, wire: boolean | string = true) {
  return new Request(`https://api.test/api/matrix/v1/agents/${agent}/home${path}`, {
    method,
    headers: {
      ...(wire ? { [AGENT_HOME_WIRE_HEADER]: typeof wire === "string" ? wire : "2.1" } : {}),
      ...(body === undefined ? {} : { "content-type": "application/json" }),
    },
    ...(body === undefined ? {} : { body: JSON.stringify(body) }),
  });
}

test("owner placement routes negotiate 2.5 and refuse the superseded 2.4 wire", async () => {
  assert.equal(AGENT_HOME_PLACEMENT_WIRE_VERSION, "2.5");
  let calls = 0;
  const handle = matrixAgentHome(async () => { calls += 1; return { _platformSequence: 1 }; });
  const resource = { kind: "agent" as const, id: agent, action: "home-owner" as const };
  const legacy = await handle(owner, request("/owner", "GET", undefined, "2.4"), resource, "ios");
  assert.equal(legacy.status, 400);
  assert.equal(calls, 0);
  const current = await handle(owner, request("/owner", "GET", undefined, AGENT_HOME_PLACEMENT_WIRE_VERSION),
    resource, "ios");
  assert.equal(current.status, 503);
  assert.equal((await current.json()).details.reason, "not_configured");
  assert.equal(calls, 1);
});

test("placement read requires the 2.1 wire and returns only a contract record", async () => {
  let calls = 0;
  const handle = matrixAgentHome(async (name, args) => {
    calls += 1;
    assert.deepEqual([name, args], ["matrix_agent_home_read", { p_owner: owner.principal, p_agent: agent }]);
    return placement;
  }, { now: () => now });

  const missing = await handle(owner, request("", "GET", undefined, false), { kind: "agent", id: agent, action: "home" });
  assert.equal(missing.status, 400);
  assert.equal(calls, 0);

  const response = await handle(owner, request("", "GET"), { kind: "agent", id: agent, action: "home" });
  assert.equal(response.status, 200);
  assert.equal(response.headers.get("vary"), AGENT_HOME_WIRE_HEADER);
  assert.deepEqual(await response.json(), placement);
  assert.equal(calls, 1);
});

test("owner move request has a narrow body and calls the CAS RPC", async () => {
  const calls: unknown[] = [];
  const move = {
    moveId,
    idempotencyKey: "44444444-4444-4444-8444-444444444444",
    intent: "manual",
    status: "requested",
    source: location,
    target: { kind: "mac", deviceServiceId: "cccccccc-cccc-4ccc-8ccc-cccccccccccc" },
    expectedHomeEpoch: 4,
    expectedPlacementRevision: 9,
    requestedAtPlatform: now,
  };
  const handle = matrixAgentHome(async (name, args) => {
    calls.push([name, args]);
    return { outcome: "requested", move, placement: { ...placement, activeMove: move } };
  }, { now: () => now });
  const body = {
    operation: "request",
    moveId,
    idempotencyKey: move.idempotencyKey,
    intent: "manual",
    target: move.target,
    expectedHomeEpoch: 4,
    expectedPlacementRevision: 9,
  };
  const response = await handle(owner, request("/moves", "POST", body), { kind: "agent", id: agent, action: "home-moves" });
  assert.equal(response.status, 200);
  assert.deepEqual(calls, [["agent_home_move_request", {
    p_owner: owner.principal,
    p_agent: agent,
    p_input: {
      moveId, idempotencyKey: move.idempotencyKey, intent: "manual", target: move.target,
      expectedHomeEpoch: 4, expectedPlacementRevision: 9,
    },
  }]]);

  const injected = await handle(owner, request("/moves", "POST", { ...body, ownerUserId: "@attacker:test" }),
    { kind: "agent", id: agent, action: "home-moves" });
  assert.equal(injected.status, 400);
  const cloud = await handle(owner, request("/moves", "POST", { ...body, target: { kind: "cloud" } }),
    { kind: "agent", id: agent, action: "home-moves" });
  assert.equal(cloud.status, 400);
  assert.equal(calls.length, 1);
});

test("drain acknowledgement verifies the pinned Mac signature before its RPC", async () => {
  const body = signed("DrainAck", { moveId, fence, result: "quiesced" });
  const calls: Array<[string, Record<string, unknown>]> = [];
  const handle = matrixAgentHome(async (name, args) => {
    calls.push([name, args]);
    if (name === "matrix_agent_home_read") return placement;
    if (name === "agent_home_mac_executor_key") return keyRecord;
    return { outcome: "draining" };
  }, { now: () => now });
  const response = await handle(owner, request("/drain", "POST", body), { kind: "agent", id: agent, action: "home-drain" });
  assert.equal(response.status, 200);
  assert.deepEqual(calls.at(-1), ["agent_home_move_drain_ack", {
    p_owner: owner.principal,
    p_agent: agent,
    p_input: { moveId, fence, result: "quiesced", replay, signerKeyId: keyId, signatureValid: true },
  }]);

  const bad = structuredClone(body);
  bad.result = "unreachable";
  const refused = await handle(owner, request("/drain", "POST", bad), { kind: "agent", id: agent, action: "home-drain" });
  assert.equal(refused.status, 400);
  assert.equal((await refused.json()).details.reason, "bad_signature");
  assert.equal(calls.filter(([name]) => name === "agent_home_move_drain_ack").length, 1);
});

test("checkpoint reserve and commit preserve the exact signed fields", async () => {
  const reserve = signed("CheckpointReserve", { operation: "reserve", checkpointId, expectedPlacementRevision: 9, fence });
  const commit = signed("CheckpointCommit", {
    operation: "commit", checkpointId, generation: 13, parentGeneration: 12,
    expectedHomeEpoch: 4, expectedPlacementRevision: 9, manifestSha256: "d".repeat(64),
    uploadVerified: true, fence,
  });
  const decisions: unknown[] = [];
  const handle = matrixAgentHome(async (name, args) => {
    if (name === "matrix_agent_home_read") return placement;
    if (name === "agent_home_mac_executor_key") return keyRecord;
    decisions.push([name, args]);
    return name.endsWith("reserve")
      ? { outcome: "reserved", checkpointId, generation: 13, parentGeneration: 12 }
      : { outcome: "committed", checkpointId, generation: 13 };
  }, { now: () => now });
  assert.equal((await handle(owner, request("/checkpoints", "POST", reserve),
    { kind: "agent", id: agent, action: "home-checkpoints" })).status, 200);
  assert.equal((await handle(owner, request("/checkpoints", "POST", commit),
    { kind: "agent", id: agent, action: "home-checkpoints" })).status, 200);
  assert.deepEqual(decisions.map((entry) => (entry as [string])[0]), [
    "agent_home_checkpoint_reserve", "agent_home_checkpoint_commit",
  ]);
  for (const [, args] of decisions as Array<[string, { p_input: Record<string, unknown> }]>) {
    assert.equal(args.p_input.signerKeyId, keyId);
    assert.equal(args.p_input.signatureValid, true);
    assert.deepEqual(args.p_input.replay, replay);
    assert.equal("meta" in args.p_input, false);
  }
});

test("readiness is platform-shaped and refuses an expired or wrong-location signer", async () => {
  const { operation: _operation, ...leaseFence } = fence;
  const report = signed("ReadinessReport", {
    fence: leaseFence,
    reportedAtLocal: now - 3_600_000,
    powerState: "awake",
    checks: { homeAccessible: true, runtimeUsable: true, matrixIntakeWorking: true },
  });
  const handle = matrixAgentHome(async (name) => {
    if (name === "matrix_agent_home_read") return placement;
    if (name === "agent_home_mac_executor_key") return keyRecord;
    return {
      ownerUserId: placement.ownerUserId, agentPrincipal: agent, homeId: home, homeEpoch: 4,
      receivedAtPlatform: now, lastReadyAtPlatform: now, reachable: true, powerState: "awake",
      basis: "authenticated_agent_service_readiness",
    };
  }, { now: () => now });
  const response = await handle(owner, request("/readiness", "POST", report),
    { kind: "agent", id: agent, action: "home-readiness" });
  assert.equal(response.status, 200);

  const expired = structuredClone(report);
  expired.meta.issuedAt = now - 30_000;
  expired.meta.expiresAt = now - 1;
  const denied = await handle(owner, request("/readiness", "POST", expired),
    { kind: "agent", id: agent, action: "home-readiness" });
  assert.equal(denied.status, 401, "an otherwise valid signed-message window is expired at platform time");

  const future = structuredClone(report);
  future.meta.issuedAt = now + 1;
  future.meta.expiresAt = now + 15_000;
  const futureDenied = await handle(owner, request("/readiness", "POST", future),
    { kind: "agent", id: agent, action: "home-readiness" });
  assert.equal(futureDenied.status, 401, "Shell and contract admission both refuse any future issue time");

  const otherPlacement = { ...placement, location: { kind: "mac" as const, deviceServiceId: "cccccccc-cccc-4ccc-8ccc-cccccccccccc" } };
  const wrong = matrixAgentHome(async (name) => name === "matrix_agent_home_read" ? otherPlacement : keyRecord, { now: () => now });
  const wrongLocation = await wrong(owner, request("/readiness", "POST", report),
    { kind: "agent", id: agent, action: "home-readiness" });
  assert.equal(wrongLocation.status, 403);
  assert.equal((await wrongLocation.json()).details.reason, "wrong_signer_location");
});

test("drain and checkpoint schemas enforce the two-hour signed lifetime ceiling", async () => {
  let calls = 0;
  const handle = matrixAgentHome(async () => { calls += 1; return placement; }, { now: () => now });
  const drain = signed("DrainAck", { moveId, fence, result: "quiesced" });
  drain.meta.expiresAt = drain.meta.issuedAt + 7_200_001;
  const drainResponse = await handle(owner, request("/drain", "POST", drain),
    { kind: "agent", id: agent, action: "home-drain" });
  assert.equal(drainResponse.status, 400);

  const reserve = signed("CheckpointReserve", { operation: "reserve", checkpointId, expectedPlacementRevision: 9, fence });
  reserve.meta.expiresAt = reserve.meta.issuedAt + 7_200_001;
  const checkpointResponse = await handle(owner, request("/checkpoints", "POST", reserve),
    { kind: "agent", id: agent, action: "home-checkpoints" });
  assert.equal(checkpointResponse.status, 400);
  assert.equal(calls, 0);
});

test("publication upload binds exact Matrix event bytes to the signed 2.1 hash", async () => {
  const payload = Buffer.from(JSON.stringify({ msgtype: "m.text", body: "x".repeat(20_000) }));
  const publication = signed("MatrixPublicationEnqueue", {
    fence,
    expectedPlacementRevision: 9,
    moveSerializationRevision: 9,
    outboxId: checkpointId,
    roomId: "!room:atum.test",
    transactionId: "agent-home-transaction-12",
    payloadSha256: createHash("sha256").update(payload).digest("hex"),
  });
  const calls: Array<[string, Record<string, unknown>]> = [];
  const handle = matrixAgentHome(async (name, args) => {
    calls.push([name, args]);
    if (name === "matrix_agent_home_read") return placement;
    if (name === "agent_home_mac_executor_key") return keyRecord;
    return {
      outboxId: checkpointId,
      fence,
      moveSerializationRevision: 9,
      state: "queued",
      eventId: null,
      reason: null,
    };
  }, { now: () => now });
  const envelope = {
    publication,
    eventType: "m.room.message",
    payloadBase64: payload.toString("base64"),
  };
  const response = await handle(owner, request("/publications", "POST", envelope),
    { kind: "agent", id: agent, action: "home-publications" });
  assert.equal(response.status, 200);
  assert.deepEqual(calls.at(-1), ["agent_home_publication_enqueue", {
    p_owner: owner.principal,
    p_agent: agent,
    p_input: {
      fence,
      expectedPlacementRevision: 9,
      moveSerializationRevision: 9,
      outboxId: checkpointId,
      roomId: "!room:atum.test",
      transactionId: "agent-home-transaction-12",
      payloadSha256: publication.payloadSha256,
      replay,
    },
    p_signer_key_id: keyId,
    p_signature_valid: true,
    p_event_type: "m.room.message",
    p_payload_base64: payload.toString("base64"),
    p_part_index: 0,
    p_part_count: 1,
  }]);

  const altered = structuredClone(envelope);
  altered.publication.payloadSha256 = "f".repeat(64);
  const refused = await handle(owner, request("/publications", "POST", altered),
    { kind: "agent", id: agent, action: "home-publications" });
  assert.equal(refused.status, 400, "changing the signed hash invalidates the frame before SQL");
});

test("publication enqueue attempts its exact row inline and returns the published receipt", async () => {
  const payload = Buffer.from(JSON.stringify({ msgtype: "m.text", body: "inline" }));
  const publication = signed("MatrixPublicationEnqueue", {
    fence,
    expectedPlacementRevision: 9,
    moveSerializationRevision: 9,
    outboxId: checkpointId,
    roomId: "!room:atum.test",
    transactionId: "agent-home-inline-1",
    payloadSha256: createHash("sha256").update(payload).digest("hex"),
  });
  const inline: string[] = [];
  const handle = matrixAgentHome(async (name) => {
    if (name === "matrix_agent_home_read") return placement;
    if (name === "agent_home_mac_executor_key") return keyRecord;
    if (name === "agent_home_publication_status") return {
      outboxId: checkpointId, state: "published", eventId: "$inline:atum.test", reason: null,
    };
    return {
      outboxId: checkpointId, fence, moveSerializationRevision: 9,
      state: "queued", eventId: null, reason: null,
    };
  }, {
    now: () => now,
    inlinePublish: async outboxId => { inline.push(outboxId); },
  });
  const response = await handle(owner, request("/publications", "POST", {
    publication, eventType: "m.room.message", payloadBase64: payload.toString("base64"),
  }), { kind: "agent", id: agent, action: "home-publications" });
  assert.equal(response.status, 200);
  assert.deepEqual(inline, [checkpointId]);
  assert.deepEqual(await response.json(), {
    outboxId: checkpointId, fence, moveSerializationRevision: 9,
    state: "published", eventId: "$inline:atum.test", reason: null,
  });
});

test("the 2.3 publication route signs and forwards an operation-free closed-kind event", async () => {
  const { operation: _operation, ...leaseFence } = fence;
  const payload = Buffer.from(JSON.stringify({ msgtype: "m.notice", body: "routine finished" }));
  const publication = signed("MatrixPublicationEnqueue", {
    fence: leaseFence,
    expectedPlacementRevision: 9,
    moveSerializationRevision: 9,
    outboxId: checkpointId,
    publicationKind: "routine_result",
    clientKey: "desktop:routine:42",
    roomId: "!room:atum.test",
    transactionId: "agent-home-unledgered-routine-42",
    payloadSha256: createHash("sha256").update(payload).digest("hex"),
    payloadBytes: payload.byteLength,
  });
  const calls: Array<[string, Record<string, unknown>]> = [];
  const handle = matrixAgentHome(async (name, args) => {
    calls.push([name, args]);
    if (name === "matrix_agent_home_read") return placement;
    if (name === "agent_home_mac_executor_key") return keyRecord;
    return {
      outboxId: checkpointId,
      fence: leaseFence,
      publicationKind: "routine_result",
      clientKey: "desktop:routine:42",
      moveSerializationRevision: 9,
      state: "queued",
      eventId: null,
      reason: null,
    };
  }, { now: () => now });
  const envelope = { publication, eventType: "m.room.message", payloadBase64: payload.toString("base64") };
  const response = await handle(owner, request("/publications", "POST", envelope, AGENT_HOME_UNLEDGERED_WIRE_VERSION),
    { kind: "agent", id: agent, action: "home-publications" });
  assert.equal(response.status, 200, JSON.stringify({ body: await response.clone().json(), calls }));
  assert.deepEqual(calls.at(-1), ["agent_home_unledgered_publication_enqueue", {
    p_owner: owner.principal,
    p_agent: agent,
    p_input: {
      fence: leaseFence,
      expectedPlacementRevision: 9,
      moveSerializationRevision: 9,
      outboxId: checkpointId,
      publicationKind: "routine_result",
      clientKey: "desktop:routine:42",
      roomId: "!room:atum.test",
      transactionId: "agent-home-unledgered-routine-42",
      payloadSha256: publication.payloadSha256,
      payloadBytes: payload.byteLength,
      replay,
    },
    p_signer_key_id: keyId,
    p_signature_valid: true,
    p_event_type: "m.room.message",
    p_payload_base64: payload.toString("base64"),
  }]);

  const oldWireCalls = calls.length;
  const oldWire = await handle(owner, request("/publications", "POST", envelope),
    { kind: "agent", id: agent, action: "home-publications" });
  assert.equal(oldWire.status, 400);
  assert.equal(calls.length, oldWireCalls, "2.1 cannot silently opt into the new operation-free lane");

  const withOperation = structuredClone(envelope);
  (withOperation.publication.fence as Record<string, unknown>).operation = fence.operation;
  const operationRefused = await handle(owner,
    request("/publications", "POST", withOperation, AGENT_HOME_UNLEDGERED_WIRE_VERSION),
    { kind: "agent", id: agent, action: "home-publications" });
  assert.equal(operationRefused.status, 400);
  assert.equal(calls.length, oldWireCalls);

  const wrongSize = signed("MatrixPublicationEnqueue", { ...publication, payloadBytes: payload.byteLength + 1 });
  const sizeRefused = await handle(owner, request("/publications", "POST", {
    publication: wrongSize, eventType: "m.room.message", payloadBase64: payload.toString("base64"),
  }, AGENT_HOME_UNLEDGERED_WIRE_VERSION), { kind: "agent", id: agent, action: "home-publications" });
  assert.equal(sizeRefused.status, 400);
  assert.equal(calls.length, oldWireCalls);
});

test("archive and sealing-key routes require signed device-bound envelopes", async () => {
  const calls: string[] = [];
  const archive = {
    key: async (_owner: string, _agent: string, boundHome: string) => ({
      v: 1 as const, rootVersion: 1 as const, homeId: boundHome, keyId: "K".repeat(43), key: "S".repeat(43),
    }),
    begin: async (_owner: string, _agent: string, boundDevice: string, generation: number) => {
      calls.push(`begin:${boundDevice}:${generation}`);
      return { outcome: "upload" };
    },
    finalize: async (_owner: string, _agent: string, boundDevice: string, generation: number) => {
      calls.push(`finalize:${boundDevice}:${generation}`);
      return { outcome: "stored" as const, bytes: 14, sha256: "a".repeat(64), rootVersion: 1 as const };
    },
    download: async (_owner: string, _agent: string, boundDevice: string, generation: number) => {
      calls.push(`download:${boundDevice}:${generation}`);
      return { url: "https://storage.test/signed", expiresAt: now + 90_000, bytes: 14,
        sha256: "a".repeat(64), manifestSha256: "d".repeat(64), rootVersion: 1 as const };
    },
  };
  let bindingCalls = 0;
  const handle = matrixAgentHome(async (name) => {
    if (name === "agent_home_mac_executor_key") return keyRecord;
    if (name === "agent_home_seal_binding") { bindingCalls += 1; return { homeId: home, homeEpoch: 4 }; }
    throw new Error(`unexpected rpc ${name}`);
  }, { now: () => now, archive });
  const keyBody = signed("HomeKeyRead", { fence });
  const key = await handle(owner, request("/key", "POST", keyBody), { kind: "agent", id: agent, action: "home-key" });
  assert.equal(key.status, 200);
  assert.deepEqual(await key.json(), { v: 1, rootVersion: 1, homeId: home,
    keyId: "K".repeat(43), key: "S".repeat(43) });

  const begin = signed("CheckpointArchiveBegin", {
    operation: "begin", fence, checkpointId, generation: 2, byteSize: 14,
  });
  assert.equal((await handle(owner, request("/checkpoints/2/archive", "POST", begin), {
    kind: "agent", id: agent, action: "home-checkpoint-archive", generation: 2,
  })).status, 200);
  const finalize = signed("CheckpointArchiveFinalize", {
    operation: "finalize", fence, checkpointId, generation: 2, byteSize: 14,
    uploadToken: "77777777-7777-4777-8777-777777777777", archiveSha256: "a".repeat(64),
  });
  assert.equal((await handle(owner, request("/checkpoints/2/archive", "POST", finalize), {
    kind: "agent", id: agent, action: "home-checkpoint-archive", generation: 2,
  })).status, 200);
  const download = signed("CheckpointArchiveDownload", { operation: "download", fence, generation: 2 });
  const downloaded = await handle(owner, request("/checkpoints/2/archive", "POST", download), {
    kind: "agent", id: agent, action: "home-checkpoint-archive", generation: 2,
  });
  assert.deepEqual(await downloaded.json(), { url: "https://storage.test/signed", expiresAt: now + 90_000,
    bytes: 14, sha256: "a".repeat(64), manifestSha256: "d".repeat(64), rootVersion: 1 });
  assert.deepEqual(calls, [`begin:${device}:2`, `finalize:${device}:2`, `download:${device}:2`]);
  assert.equal(bindingCalls, 4);

  const legacyGet = await handle(owner, request("/key", "GET"), { kind: "agent", id: agent, action: "home-key" });
  assert.equal(legacyGet.status, 400);
  const legacyArchiveGet = await handle(owner, request("/checkpoints/2/archive", "GET"), {
    kind: "agent", id: agent, action: "home-checkpoint-archive", generation: 2,
  });
  assert.equal(legacyArchiveGet.status, 400);
  assert.equal(bindingCalls, 4, "an unsigned GET neither verifies a device nor creates/reads a placement");
});

test("publication flag-off keeps ordinary rows closed but permits signed sweep staging", async () => {
  const payload = Buffer.from(JSON.stringify({ msgtype: "m.text", body: "sweep" }));
  const ordinary = signed("MatrixPublicationEnqueue", {
    fence, expectedPlacementRevision: 9, moveSerializationRevision: 9, outboxId: checkpointId,
    roomId: "!room:atum.test", transactionId: "ordinary-disabled",
    payloadSha256: createHash("sha256").update(payload).digest("hex"),
  });
  const calls: string[] = [];
  const inline: string[] = [];
  const handle = matrixAgentHome(async name => {
    calls.push(name);
    if (name === "matrix_agent_home_read") return placement;
    if (name === "agent_home_mac_executor_key") return keyRecord;
    if (name === "agent_sweep_native_publication_stage_allowed") return true;
    return { outboxId: checkpointId, fence: { ...fence, operation: { kind: "job", id: operationId } },
      moveSerializationRevision: 9, state: "queued", eventId: null, reason: null };
  }, {
    now: () => now,
    publicationEnabled: () => false,
    inlinePublish: async outboxId => { inline.push(outboxId); },
  });
  const response = await handle(owner, request("/publications", "POST", {
    publication: ordinary, eventType: "m.room.message", payloadBase64: payload.toString("base64"),
  }),
    { kind: "agent", id: agent, action: "home-publications" });
  assert.equal(response.status, 503);
  assert.deepEqual(await response.json(), {
    error: "matrix_503",
    details: { reason: "publication_disabled" },
  });
  assert.deepEqual(calls, ["matrix_agent_home_read", "agent_home_mac_executor_key"]);

  calls.length = 0;
  const sweepFence = { ...fence, operation: { kind: "job" as const, id: operationId } };
  const sweep = signed("MatrixPublicationEnqueue", {
    fence: sweepFence, expectedPlacementRevision: 9, moveSerializationRevision: 9, outboxId: checkpointId,
    roomId: "!room:atum.test", transactionId: "sweep-disabled",
    payloadSha256: createHash("sha256").update(payload).digest("hex"),
  });
  const staged = await handle(owner, request("/publications", "POST", {
    publication: sweep, eventType: "m.room.message", payloadBase64: payload.toString("base64"),
  }), { kind: "agent", id: agent, action: "home-publications" });
  assert.equal(staged.status, 200);
  assert.deepEqual(calls.slice(0, 3), ["matrix_agent_home_read", "agent_home_mac_executor_key",
    "agent_sweep_native_publication_stage_allowed"]);
  assert.deepEqual(inline, [checkpointId], "the SQL settlement hold makes this inline attempt unclaimable");
});

test("agent-home uniqueness races map to distinct redacted domain conflicts", async () => {
  for (const name of ["agent_home_move_request", "agent_home_publication_enqueue", "agent_home_unledgered_publication_enqueue"]) {
    const error = domainRpcError(name, { code: "23505", message: "duplicate key value violates unique constraint" });
    assert.equal((error as { status?: number }).status, 409);
  }
  const inFlight = domainRpcError("agent_home_move_commit", {
    code: "PT409", message: "agent_home_publication_in_flight",
  });
  assert.deepEqual({ status: (inFlight as { status?: number }).status, reason: (inFlight as { reason?: string }).reason }, {
    status: 409, reason: "agent_home_publication_in_flight",
  });
  assert.equal(cloudFailure(inFlight, true).headers.get("retry-after"), "1");
  const archiveBusy = domainRpcError("agent_home_checkpoint_archive_upload_complete", {
    code: "PT409", message: "agent_home_archive_conflict",
  });
  const archiveBusyResponse = cloudFailure(archiveBusy, true);
  assert.equal(archiveBusyResponse.headers.get("retry-after"), "1");
  assert.deepEqual(await archiveBusyResponse.json(), {
    error: "matrix_409", details: { reason: "agent_home_archive_conflict" },
  });
  const changed = domainRpcError("agent_home_publication_enqueue", {
    code: "PT409", message: "agent_home_idempotency_conflict",
  });
  assert.deepEqual(await cloudFailure(changed, true).json(), {
    error: "matrix_409", details: { reason: "agent_home_publication_changed_replay" },
  });
  const full = domainRpcError("agent_home_publication_enqueue", {
    code: "PT429", message: "agent_home_publication_queue_full",
  });
  const fullResponse = cloudFailure(full, true);
  assert.equal(fullResponse.headers.get("retry-after"), "60");
  assert.deepEqual(await fullResponse.json(), {
    error: "matrix_429", details: { reason: "agent_home_publication_queue_full" },
  });
  const unledgeredChanged = domainRpcError("agent_home_unledgered_publication_enqueue", {
    code: "PT409", message: "agent_home_idempotency_conflict",
  });
  assert.deepEqual(await cloudFailure(unledgeredChanged, true).json(), {
    error: "matrix_409", details: { reason: "agent_home_publication_changed_replay" },
  });
});
