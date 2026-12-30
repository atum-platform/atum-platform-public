import { createHash, createPrivateKey, createPublicKey, generateKeyPairSync, randomBytes, randomUUID, sign } from "node:crypto";
import { describe, expect, it, vi } from "vitest";

import { AgentHomeArchiveExportReceiptSchema } from "@atum/protocol";

import { agentHomeV24SignedBytes, createAgentHomePlatformSigner } from "../agent-home-platform-signing.ts";
import { controllerAgentHome } from "../cloud-controller-agent-home.ts";

const controller = "10000000-0000-4000-8000-000000000001";
const executor = "10000000-0000-4000-8000-000000000002";
const owner = "10000000-0000-4000-8000-000000000003";
const agent = "10000000-0000-4000-8000-000000000004";
const home = "10000000-0000-4000-8000-000000000005";
const move = "10000000-0000-4000-8000-000000000006";
const lease = "10000000-0000-4000-8000-000000000007";
const requestId = "10000000-0000-4000-8000-000000000008";
const commandId = "10000000-0000-4000-8000-000000000009";
const issuer = "https://mas.test/";

function keyPair() {
  const pair = generateKeyPairSync("ed25519");
  const publicDer = pair.publicKey.export({ format: "der", type: "spki" });
  return { ...pair, publicDer, kid: createHash("sha256").update(publicDer).digest("base64url") };
}

function platformSigner() {
  const seed = randomBytes(32);
  const prefix = Buffer.from("302e020100300506032b657004220420", "hex");
  // createAgentHomePlatformSigner derives from a raw seed; derive its public ID
  // through the same helper by first probing the configured seed.
  const encoded = seed.toString("base64url");
  const key = createPrivateKey({ key: Buffer.concat([prefix, seed]), format: "der", type: "pkcs8" });
  const kid = createHash("sha256").update(createPublicKey(key).export({ format: "der", type: "spki" })).digest("base64url");
  return createAgentHomePlatformSigner({
    ATUM_AGENT_HOME_PLATFORM_SIGNING_KEY_ID: kid,
    ATUM_AGENT_HOME_PLATFORM_SIGNING_PRIVATE_KEY: encoded,
  })!;
}

function exportMessage(keys: ReturnType<typeof keyPair>) {
  const now = Date.now();
  const lineage = { ownerUserId: "@owner:mas.test", agentPrincipal: agent, homeId: home,
    source: { kind: "cloud" as const }, homeEpoch: 1, placementRevision: 2,
    generation: 2, parentGeneration: 1, manifestSha256: "a".repeat(64) };
  const value = {
    meta: { requestId, commandId, signer: "cloud_workload" as const, signerKeyId: keys.kid,
      sequence: 1, issuedAt: now - 1_000, expiresAt: now + 60_000,
      nonce: randomBytes(32).toString("base64url"), signature: "" },
    fence: { ownerUserId: "@owner:mas.test", agentPrincipal: agent, homeId: home, homeEpoch: 1,
      executorTerm: 3, leaseId: lease, leaseExpiresAtPlatform: now + 60_000 },
    moveId: move, expectedActiveMoveId: move, lineage, exportAdapter: "cloud_home_store_v1" as const,
    sourceArchiveSha256: "b".repeat(64), sourceSealing: "controller_workload_key_custody" as const,
    workloadKeysExposed: false as const,
  };
  value.meta.signature = sign(null, agentHomeV24SignedBytes("home.cloud-archive.export", value), keys.privateKey)
    .toString("base64url");
  return value;
}

function harness(sqlPayload?: Record<string, unknown>) {
  const controllerKeys = keyPair();
  const value = exportMessage(controllerKeys);
  const payload = { moveId: move, sourceArchiveSha256: value.sourceArchiveSha256,
    lineage: value.lineage, outcome: "exported", reason: null };
  const rpc = vi.fn(async (name: string) => {
    if (name === "cloud_controller_mas_binding") return { kind: "cloud", issuer, ownerPrincipal: owner,
      agentPrincipal: agent, masUser: "agent", ownerMasUser: "owner" };
    if (name === "agent_home_cloud_participant_context" || name === "agent_home_cloud_context") return {
      ownerPrincipal: owner, ownerUserId: "@owner:mas.test", agentPrincipal: agent, executorId: executor,
      ...(name === "agent_home_cloud_context" ? { controllerKeyId: controllerKeys.kid,
        controllerPublicKey: controllerKeys.publicDer.toString("base64url") } : {}), placement: {
        ownerUserId: "@owner:mas.test", agentPrincipal: agent, homeId: home, location: { kind: "cloud" },
        homeEpoch: 1, placementRevision: 2, selectedGeneration: 2, rollbackFloorGeneration: 1,
        activeMove: { moveId: move, idempotencyKey: randomUUID(), intent: "manual", status: "ready_to_commit",
          source: { kind: "cloud" }, target: { kind: "mac", deviceServiceId: "20000000-0000-4000-8000-000000000001" },
          expectedHomeEpoch: 1, expectedPlacementRevision: 1, requestedAtPlatform: Date.now() - 5_000 },
        policyRevision: 1,
      } };
    if (name === "agent_home_cloud_export_admit") return sqlPayload ?? { payload, signing: {
      requestId, commandId: randomUUID(), sequence: 9, issuedAt: Date.now() - 500,
      expiresAt: Date.now() + 60_000, nonce: randomBytes(32).toString("base64url"),
    } };
    throw new Error(`unexpected rpc ${name}`);
  });
  const request = new Request(`https://platform.test/api/matrix/v1/cloud/controller/executors/${executor}/home/exports`, {
    method: "POST", headers: { "content-type": "application/json", "Atum-Agent-Home-Wire": "2.5" },
    body: JSON.stringify(value),
  });
  return { rpc, request, handle: () => controllerAgentHome({ controller, digest: "d".repeat(64), executor,
    issuer, rpc: rpc as never, mas: { userStatus: async () => "active" } as never, ownerAllowed: () => true,
    request, action: "export", archive: {} as never, signer: platformSigner() }) };
}

describe("cloud controller agent-home SQL/schema seam", () => {
  it("adds settled placement, portable key and verified archive facts to an empty move feed", async () => {
    const placement = { ownerUserId: "@owner:mas.test", agentPrincipal: agent, homeId: home,
      location: { kind: "cloud" as const }, homeEpoch: 1, placementRevision: 2,
      selectedGeneration: 2, rollbackFloorGeneration: 1, activeMove: null, policyRevision: 1 };
    const rpc = vi.fn(async (name: string) => {
      if (name === "cloud_controller_mas_binding") return { kind: "cloud", issuer, ownerPrincipal: owner,
        agentPrincipal: agent, masUser: "agent", ownerMasUser: "owner" };
      if (name === "agent_home_cloud_participant_context") return { ownerPrincipal: owner,
        ownerUserId: "@owner:mas.test", agentPrincipal: agent, executorId: executor, placement };
      if (name === "agent_home_cloud_move_feed") return { cursor: "c0", pollAfterMs: 5_000, observations: [] };
      if (name === "agent_home_cloud_standing") return { placement, latestVerifiedArchive: {
        generation: 2, manifestSha256: "a".repeat(64), archiveSha256: "b".repeat(64), bytes: 123,
      } };
      throw new Error(name);
    });
    const request = new Request(`https://platform.test/api/matrix/v1/cloud/controller/executors/${executor}/home/moves/feed`, {
      method: "POST", headers: { "content-type": "application/json", "Atum-Agent-Home-Wire": "2.5" },
      body: "{}",
    });
    const response = await controllerAgentHome({ controller, digest: "d".repeat(64), executor, issuer,
      rpc, mas: { userStatus: async () => "active" } as never, ownerAllowed: () => true,
      request, action: "feed", archive: { key: async () => ({ v: 1, rootVersion: 1, homeId: home,
        keyId: "k".repeat(43), key: "s".repeat(43) }) } as never, signer: platformSigner() });
    expect(response.status).toBe(200);
    expect(await response.json()).toMatchObject({ observations: [], standing: { placement,
      portableKey: { homeId: home }, latestVerifiedArchive: { generation: 2, bytes: 123 } } });
  });

  it("carries the SQL export receipt through the frozen Zod schema and signs it", async () => {
    const h = harness();
    const response = await h.handle();
    expect(response.status).toBe(200);
    expect(AgentHomeArchiveExportReceiptSchema.parse(await response.json())).toMatchObject({
      moveId: move, outcome: "exported", reason: null,
    });
    expect(h.rpc).toHaveBeenCalledWith("agent_home_cloud_export_admit", expect.objectContaining({
      p_owner: owner, p_agent: agent, p_signature_valid: true,
    }));
  });

  it("fails closed when SQL output does not conform to the receipt schema", async () => {
    const h = harness({ payload: { outcome: "exported" }, signing: {
      requestId, commandId: randomUUID(), sequence: 9, issuedAt: Date.now() - 500,
      expiresAt: Date.now() + 60_000, nonce: randomBytes(32).toString("base64url"),
    } });
    expect((await h.handle()).status).toBe(503);
  });

  it("does not let a valid controller key relabel cloud-workload evidence as a Mac signer", async () => {
    const keys = keyPair();
    const now = Date.now();
    const value = {
      meta: { requestId, commandId, signer: "mac_executor" as const, signerKeyId: keys.kid,
        deviceServiceId: executor, sequence: 1, issuedAt: now - 1_000, expiresAt: now + 60_000,
        nonce: randomBytes(32).toString("base64url"), signature: "" },
      homeId: home, homeEpoch: 1, reportRevision: 1, lossCodes: [], unknownExportClass: false,
      conversationOverrideCount: 0,
    };
    value.meta.signature = sign(null, agentHomeV24SignedBytes("home.feature-inventory.report", value), keys.privateKey)
      .toString("base64url");
    const rpc = vi.fn(async (name: string) => {
      if (name === "cloud_controller_mas_binding") return { kind: "cloud", issuer, ownerPrincipal: owner,
        agentPrincipal: agent, masUser: "agent", ownerMasUser: "owner" };
      if (name === "agent_home_cloud_participant_context") return { ownerPrincipal: owner,
        ownerUserId: "@owner:mas.test", agentPrincipal: agent, executorId: executor, placement: {
          ownerUserId: "@owner:mas.test", agentPrincipal: agent, homeId: home, location: { kind: "cloud" },
          homeEpoch: 1, placementRevision: 2, selectedGeneration: 2, rollbackFloorGeneration: 1,
          activeMove: null, policyRevision: 1,
        } };
      throw new Error(`unexpected rpc ${name}`);
    });
    const request = new Request(`https://platform.test/api/matrix/v1/cloud/controller/executors/${executor}/home/features`, {
      method: "POST", headers: { "content-type": "application/json", "Atum-Agent-Home-Wire": "2.5" },
      body: JSON.stringify(value),
    });
    const result = await controllerAgentHome({ controller, digest: "d".repeat(64), executor, issuer,
      rpc: rpc as never, mas: { userStatus: async () => "active" } as never, ownerAllowed: () => true,
      request, action: "features", archive: {} as never, signer: platformSigner() });
    expect(result.status).toBe(403);
    expect(rpc).not.toHaveBeenCalledWith("agent_home_cloud_context", expect.anything());
  });
});

describe("cloud controller periodic checkpoint reserve", () => {
  function reserveHarness(operation: unknown) {
    const keys = keyPair();
    const now = Date.now();
    const checkpointId = randomUUID();
    const value = {
      operation,
      meta: { requestId, commandId, signer: "cloud_workload" as const, signerKeyId: keys.kid,
        deviceServiceId: executor, sequence: 1, issuedAt: now - 1_000, expiresAt: now + 60_000,
        nonce: randomBytes(32).toString("base64url"), signature: "" },
      checkpointId, expectedPlacementRevision: 2,
      fence: { ownerUserId: "@owner:mas.test", agentPrincipal: agent, homeId: home, homeEpoch: 1,
        executorTerm: 3, leaseId: lease, leaseExpiresAtPlatform: now + 60_000,
        operation: { kind: "invocation" as const, id: randomUUID() } },
    };
    value.meta.signature = sign(null, agentHomeV24SignedBytes("home.checkpoint.reserve", value as never), keys.privateKey)
      .toString("base64url");
    const rpc = vi.fn(async (name: string, _args?: unknown) => {
      if (name === "cloud_controller_mas_binding") return { kind: "cloud", issuer, ownerPrincipal: owner,
        agentPrincipal: agent, masUser: "agent", ownerMasUser: "owner" };
      if (name === "agent_home_cloud_participant_context" || name === "agent_home_cloud_context") return {
        ownerPrincipal: owner, ownerUserId: "@owner:mas.test", agentPrincipal: agent, executorId: executor,
        ...(name === "agent_home_cloud_context" ? { controllerKeyId: keys.kid,
          controllerPublicKey: keys.publicDer.toString("base64url") } : {}), placement: {
          ownerUserId: "@owner:mas.test", agentPrincipal: agent, homeId: home, location: { kind: "cloud" },
          homeEpoch: 1, placementRevision: 2, selectedGeneration: 2, rollbackFloorGeneration: 1,
          activeMove: null, policyRevision: 1,
        } };
      if (name === "agent_home_cloud_checkpoint_reserve") return { outcome: "reserved", checkpointId };
      throw new Error(`unexpected rpc ${name}`);
    });
    const request = new Request(`https://platform.test/api/matrix/v1/cloud/controller/executors/${executor}/home/checkpoints`, {
      method: "POST", headers: { "content-type": "application/json", "Atum-Agent-Home-Wire": "2.5" },
      body: JSON.stringify(value),
    });
    const handle = () => controllerAgentHome({ controller, digest: "d".repeat(64), executor, issuer,
      rpc: rpc as never, mas: { userStatus: async () => "active" } as never, ownerAllowed: () => true,
      request, action: "checkpoint", archive: {} as never, signer: platformSigner() });
    return { rpc, value, handle };
  }

  it("verifies the signed wire body, then hands SQL only the four exact effect keys", async () => {
    const h = reserveHarness("reserve");
    const result = await h.handle();
    expect(result.status).toBe(200);
    const call = h.rpc.mock.calls.find(([name]) => name === "agent_home_cloud_checkpoint_reserve");
    const input = (call?.[1] as { p_input: Record<string, unknown> }).p_input;
    expect(Object.keys(input).sort()).toEqual(["checkpointId", "expectedPlacementRevision", "fence", "meta"]);
    expect(input).toEqual({ meta: h.value.meta, checkpointId: h.value.checkpointId,
      expectedPlacementRevision: h.value.expectedPlacementRevision, fence: h.value.fence });
  });

  it("still refuses a reserve without the route discriminator before SQL", async () => {
    const h = reserveHarness("commit");
    expect((await h.handle()).status).toBe(400);
    expect(h.rpc).not.toHaveBeenCalledWith("agent_home_cloud_checkpoint_reserve", expect.anything());
  });
});
