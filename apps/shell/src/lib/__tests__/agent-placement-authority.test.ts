import { readFileSync, readdirSync } from "node:fs";
import {
  createHash,
  createPrivateKey,
  createPublicKey,
  generateKeyPairSync,
  randomBytes,
  sign,
  verify,
} from "node:crypto";
import path from "node:path";

import {
  AgentHomeOwnerModelChoiceReceiptSchema,
  AgentHomeOwnerModelChoiceRefusalSchema,
  AgentHomeOwnerModelChoiceWriteSchema,
  AgentHomeOwnerMoveCancelSchema,
  AgentHomeOwnerMovePreflightSchema,
  AgentHomeOwnerMoveProgressSchema,
  AgentHomeOwnerMoveRefusalSchema,
  AgentHomeOwnerMoveRequestSchema,
  AgentHomeOwnerPlacementSnapshotSchema,
  AgentHomeOwnerPreflightRequestSchema,
  HomeModelApplicationReportSchema,
  MacCatalogMoveRepublishCaseSchema,
  MacConnectionCatalogIngestSchema,
  MacConnectionCatalogReceiptSchema,
  MacConnectionCatalogSchema,
  ModelApplicationProjectionSchema,
  PreflightAcceptanceCaseSchema,
  canonicalJson,
} from "@atum/protocol";
import { describe, expect, it, vi } from "vitest";
import { z } from "zod";

vi.mock("server-only", () => ({}));

import {
  agentHomeV24SignedBytes,
  createAgentHomePlatformSigner,
} from "../agent-home-platform-signing.ts";
import { matrixAgentPlacementAuthority } from "../agent-placement-authority.ts";
import { CloudAuthorityError } from "../cloud-execution-authority.ts";
import { domainRpcError } from "../domain-rpc-error.ts";

const fixtures = path.resolve(process.cwd(), "../../spec/agent-home/v2.5/fixtures");
const owner = { issuer: "https://mas.atum.test", subject: "owner", principal: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa" };
const agent = "11111111-1111-4111-8111-111111111111";
const now = 1_800_000_000_000;

function fixture<T = Record<string, unknown>>(name: string): T {
  return JSON.parse(readFileSync(path.join(fixtures, name), "utf8")) as T;
}

function platformSigner() {
  const seed = Buffer.alloc(32, 7);
  const privateKey = createPrivateKey({
    key: Buffer.concat([Buffer.from("302e020100300506032b657004220420", "hex"), seed]),
    format: "der",
    type: "pkcs8",
  });
  const publicKey = createPublicKey(privateKey);
  const keyId = createHash("sha256").update(publicKey.export({ format: "der", type: "spki" })).digest("base64url");
  let command = 0;
  const signer = createAgentHomePlatformSigner({
    ATUM_AGENT_HOME_PLATFORM_SIGNING_KEY_ID: keyId,
    ATUM_AGENT_HOME_PLATFORM_SIGNING_PRIVATE_KEY: seed.toString("base64url"),
  }, {
    now: () => now,
    randomBytes: () => Buffer.alloc(32, 9),
    randomUUID: () => `00000000-0000-4000-8000-${String(++command).padStart(12, "0")}`,
  })!;
  return { signer, publicKey };
}

function ownerIdentity() {
  const keyPair = generateKeyPairSync("ec", { namedCurve: "prime256v1" });
  const publicDer = keyPair.publicKey.export({ format: "der", type: "spki" });
  const keyId = createHash("sha256").update(publicDer).digest("base64url");
  const deviceServiceId = "22222222-2222-4222-8222-222222222222";
  return {
    keyPair,
    keyId,
    deviceServiceId,
    listRecord: { deviceServiceId, identityKeyId: keyId, state: "active" },
    keyRecord: {
      deviceServiceId, keyEpoch: 1, keyId, publicKey: publicDer.toString("base64url"),
      status: "active", activatedAtPlatform: now - 1_000, retiredAtPlatform: null,
    },
  } as const;
}

function signedOwnerInput<T extends { meta: Record<string, unknown> }>(message: string, value: T,
  identity: ReturnType<typeof ownerIdentity>): T {
  const input = structuredClone(value);
  input.meta.surface = "desktop";
  input.meta.authenticatedChannel = "desktop";
  input.meta.signerKeyId = identity.keyId;
  input.meta.signature = "A".repeat(86);
  input.meta.signature = sign("sha256",
    agentHomeV24SignedBytes(message, input as unknown as Record<string, unknown>),
    { key: identity.keyPair.privateKey, dsaEncoding: "ieee-p1363" }).toString("base64url");
  return input;
}

function request(pathname: string, method: string, body?: unknown) {
  return new Request(`https://atum.test${pathname}`, {
    method,
    headers: {
      "Atum-Agent-Home-Wire": "2.5",
      ...(body === undefined ? {} : { "content-type": "application/json" }),
    },
    ...(body === undefined ? {} : { body: JSON.stringify(body) }),
  });
}

function withoutTopMeta<T extends Record<string, unknown>>(value: T, extra: Record<string, unknown> = {}) {
  const { meta: _meta, ...body } = value;
  return { ...body, ...extra };
}

function withoutCommonMeta<T extends { common: Record<string, unknown> }>(value: T, extra: Record<string, unknown> = {}) {
  const { meta: _meta, ...common } = value.common;
  return { ...value, common, ...extra };
}

describe("agent-home 2.5 platform signer", () => {
  it("uses the inherited device-service/3 domain and emits a verifiable Ed25519 envelope", () => {
    const { signer, publicKey } = platformSigner();
    const snapshot = fixture<Record<string, unknown>>("owner.placement.snapshot.json");
    const signed = signer.sign("owner.home.snapshot", withoutTopMeta(snapshot), {
      requestId: "44444444-4444-4444-8444-444444444444",
      sequence: 12,
    });
    expect(AgentHomeOwnerPlacementSnapshotSchema.safeParse(signed).success).toBe(true);
    const signature = Buffer.from((signed.meta as { signature: string }).signature, "base64url");
    expect(verify(null, agentHomeV24SignedBytes("owner.home.snapshot", signed), publicKey, signature)).toBe(true);
  });

  it("fails closed on a missing half or mismatched key id", () => {
    expect(() => createAgentHomePlatformSigner({ ATUM_AGENT_HOME_PLATFORM_SIGNING_KEY_ID: "A".repeat(43) }))
      .toThrow("agent_home_platform_signing_config_invalid");
    expect(() => createAgentHomePlatformSigner({
      ATUM_AGENT_HOME_PLATFORM_SIGNING_KEY_ID: "A".repeat(43),
      ATUM_AGENT_HOME_PLATFORM_SIGNING_PRIVATE_KEY: Buffer.alloc(32, 1).toString("base64url"),
    })).toThrow("agent_home_platform_signing_key_mismatch");
  });
});

describe("agent-home 2.5 S1 fixture authority", () => {
  it("conforms every accepted S1-owned single-message fixture and rejects the named negative fixtures", () => {
    const names = readdirSync(fixtures).sort();
    const accepted: Array<[RegExp, { parse(value: unknown): unknown }]> = [
      [/^owner\.placement\.snapshot(?:\..+)?\.json$/u, AgentHomeOwnerPlacementSnapshotSchema],
      [/^owner\.move\.preflight-request(?:\.unsigned-phone)?\.json$/u, AgentHomeOwnerPreflightRequestSchema],
      [/^owner\.move\.preflight(?:\..+)?\.json$/u, AgentHomeOwnerMovePreflightSchema],
      [/^owner\.move\.request\..+\.json$/u, AgentHomeOwnerMoveRequestSchema],
      [/^owner\.move\.cancel(?:\.unsigned-phone)?\.json$/u, AgentHomeOwnerMoveCancelSchema],
      [/^owner\.move\.refusal\..+\.json$/u, AgentHomeOwnerMoveRefusalSchema],
      [/^owner\.move\.progress\..+\.json$/u, AgentHomeOwnerMoveProgressSchema],
      [/^preflight\.acceptance\..+\.json$/u, PreflightAcceptanceCaseSchema],
      [/^mac\.connection-catalog\.ingest(?:\..+)?\.json$/u, MacConnectionCatalogIngestSchema],
      [/^mac\.connection-catalog\.receipt(?:\..+)?\.json$/u, MacConnectionCatalogReceiptSchema],
      [/^mac\.connection-catalog\.(?:fresh|stale|unavailable|needs-attention|own-key|two-plan-connections)\.json$/u,
        MacConnectionCatalogSchema],
      [/^catalog\.move-republish\.commit\.json$/u, MacCatalogMoveRepublishCaseSchema],
      [/^owner\.model-choice\.write\..+\.json$/u, AgentHomeOwnerModelChoiceWriteSchema],
      [/^owner\.model-choice\.receipt(?:\..+)?\.json$/u, AgentHomeOwnerModelChoiceReceiptSchema],
      [/^owner\.model-choice\.refusal\..+\.json$/u, AgentHomeOwnerModelChoiceRefusalSchema],
      [/^model-choice\.projection\..+\.json$/u, ModelApplicationProjectionSchema],
      [/^model-choice\.application\.(?:report|unavailable)\.json$/u, HomeModelApplicationReportSchema],
    ];
    let acceptedCount = 0;
    for (const [pattern, schema] of accepted) {
      for (const name of names.filter((candidate) => pattern.test(candidate))) {
        expect(() => schema.parse(fixture(name)), name).not.toThrow();
        acceptedCount += 1;
      }
    }
    expect(acceptedCount).toBeGreaterThanOrEqual(65);

    const rejected = names.filter((name) => /^reject-mac\.connection-catalog\.receipt\..+\.json$/u.test(name));
    for (const name of rejected) expect(MacConnectionCatalogReceiptSchema.safeParse(fixture(name)).success, name).toBe(false);
    const rejectedWrites = names.filter((name) => /^reject-owner\.model-choice\.write\..+\.json$/u.test(name));
    for (const name of rejectedWrites) expect(AgentHomeOwnerModelChoiceWriteSchema.safeParse(fixture(name)).success, name).toBe(false);
    const rejectedProjections = names.filter((name) => /^reject-model-choice\.projection\..+\.json$/u.test(name));
    for (const name of rejectedProjections) expect(ModelApplicationProjectionSchema.safeParse(fixture(name)).success, name).toBe(false);
    const rejectedApplications = names.filter((name) => /^reject-model-choice\.application\..+\.json$/u.test(name));
    for (const name of rejectedApplications) expect(HomeModelApplicationReportSchema.safeParse(fixture(name)).success, name).toBe(false);
    expect(rejected).toHaveLength(5);
    expect(rejectedWrites).toHaveLength(3);
    expect(rejectedProjections).toHaveLength(4);
    expect(rejectedApplications).toHaveLength(4);
  });

  it("returns signed owner snapshots and preflights and binds the owner surface to MAS transport", async () => {
    const { signer } = platformSigner();
    const snapshot = fixture<Record<string, unknown>>("owner.placement.snapshot.json");
    const preflight = fixture<{ common: Record<string, unknown> }>("owner.move.preflight.actual-losses.json");
    const calls: string[] = [];
    const rpc = async (name: string) => {
      calls.push(name);
      if (name === "agent_home_owner_snapshot") return withoutTopMeta(snapshot, { _platformSequence: 1 });
      if (name === "agent_home_owner_bearer_replay_admit") return "accepted";
      if (name === "agent_home_owner_preflight") return withoutCommonMeta(preflight, { _platformSequence: 2 });
      throw new Error(name);
    };
    const rateKinds: string[] = [];
    const handle = matrixAgentPlacementAuthority(rpc, {
      now: () => now,
      signer,
      rateLimit: async (_owner, kind) => { rateKinds.push(kind); return { allowed: true, retryAfterSeconds: 1 }; },
    });
    const snapshotResponse = await handle(owner, request("/home/owner", "GET"),
      { kind: "agent", id: agent, action: "home-owner" }, "ios");
    expect(snapshotResponse.status).toBe(200);
    expect(snapshotResponse.headers.get("Atum-Agent-Home-Wire")).toBe("atum.agent-home/2.5");
    const snapshotBody = await snapshotResponse.json();
    expect(AgentHomeOwnerPlacementSnapshotSchema.safeParse(snapshotBody).success).toBe(true);
    expect(snapshotBody).toMatchObject({
      profile: "atum.agent-home/2.5",
      moveCapability: { state: "available", profile: "atum.agent-home/2.5" },
    });

    const preflightInput = fixture("owner.move.preflight-request.unsigned-phone.json");
    const preflightResponse = await handle(owner, request("/home/owner/preflight", "POST", preflightInput),
      { kind: "agent", id: agent, action: "home-owner-preflight" }, "ios");
    expect(preflightResponse.status).toBe(200);
    expect(AgentHomeOwnerMovePreflightSchema.safeParse(await preflightResponse.json()).success).toBe(true);
    expect(calls).toEqual(["agent_home_owner_snapshot", "agent_home_owner_bearer_replay_admit",
      "agent_home_owner_preflight"]);
    expect(rateKinds).toEqual(["read", "mutation"]);

    const wrongSurface = await handle(owner, request("/home/owner/preflight", "POST", preflightInput),
      { kind: "agent", id: agent, action: "home-owner-preflight" }, "desktop");
    expect(wrongSurface.status).toBe(403);
    expect((await wrongSurface.json()).details.reason).toBe("surface_mismatch");
  });

  it("writes the exact owner fallback-order CAS through the existing owner route", async () => {
    const deviceServiceId = "22222222-2222-4222-8222-222222222222";
    const input = { operation: "fallback_order", requestId: "33333333-3333-4333-8333-333333333333",
      idempotencyKey: "44444444-4444-4444-8444-444444444444", expectedPolicyRevision: 4,
      fallbackOrder: [{ kind: "cloud", enabled: false },
        { kind: "mac", deviceServiceId, enabled: true }] };
    const rpc = vi.fn(async (name: string, args: Record<string, unknown>) => {
      expect(name).toBe("agent_home_owner_fallback_order");
      expect(args).toEqual({ p_owner: owner.principal, p_agent: agent, p_input: input });
      return { outcome: "applied", policyRevision: 5, fallbackOrder: input.fallbackOrder };
    });
    const handle = matrixAgentPlacementAuthority(rpc);
    const accepted = await handle(owner, request("/home/owner", "POST", input),
      { kind: "agent", id: agent, action: "home-owner" }, "desktop");
    expect(accepted.status).toBe(200);
    expect(await accepted.json()).toEqual({ outcome: "applied", policyRevision: 5,
      fallbackOrder: input.fallbackOrder });
    expect(rpc).toHaveBeenCalledTimes(1);
  });

  it("rate-limits each owner bucket before touching canonical SQL and fails closed when the limiter is unavailable", async () => {
    let calls = 0;
    const rpc = async () => { calls += 1; return {}; };
    const limited = matrixAgentPlacementAuthority(rpc, {
      rateLimit: async () => ({ allowed: false, retryAfterSeconds: 17 }),
    });
    const denied = await limited(owner, request("/home/owner", "GET"),
      { kind: "agent", id: agent, action: "home-owner" }, "ios");
    expect(denied.status).toBe(429);
    expect(denied.headers.get("retry-after")).toBe("17");
    expect(calls).toBe(0);
    const deniedMutation = await limited(owner, request("/home/owner/preflight", "POST",
      fixture("owner.move.preflight-request.unsigned-phone.json")),
      { kind: "agent", id: agent, action: "home-owner-preflight" }, "ios");
    expect(deniedMutation.status).toBe(429);
    expect(calls).toBe(0);

    const unavailable = matrixAgentPlacementAuthority(rpc, {
      rateLimit: async () => { throw new Error("private limiter text"); },
    });
    const failed = await unavailable(owner, request("/home/owner", "GET"),
      { kind: "agent", id: agent, action: "home-owner" }, "ios");
    expect(failed.status).toBe(503);
    expect((await failed.json()).details.reason).toBe("store_unavailable");
    expect(calls).toBe(0);
  });

  it("admits the owner bearer and verifies an optional enrolled-device signature for the same owner", async () => {
    const { signer } = platformSigner();
    const identity = ownerIdentity();
    const result = fixture<{ common: Record<string, unknown> }>("owner.move.preflight.actual-losses.json");
    let registry: Array<Record<string, unknown>> = [identity.listRecord];
    const calls: string[] = [];
    const rpc = async (name: string) => {
      calls.push(name);
      if (name === "device_services_list") return { deviceServices: registry };
      if (name === "agent_home_mac_executor_key") return identity.keyRecord;
      if (name === "agent_home_owner_preflight") return withoutCommonMeta(result, { _platformSequence: 3 });
      throw new Error(name);
    };
    const handle = matrixAgentPlacementAuthority(rpc, { now: () => now, signer });
    const input = signedOwnerInput("owner.home.move.preflight-request",
      fixture<{ meta: Record<string, unknown> }>("owner.move.preflight-request.json"), identity);
    const accepted = await handle(owner, request("/home/owner/preflight", "POST", input),
      { kind: "agent", id: agent, action: "home-owner-preflight" }, "desktop");
    expect(accepted.status).toBe(200);
    expect(calls).toEqual(["device_services_list", "agent_home_mac_executor_key", "agent_home_owner_preflight"]);

    registry = [];
    const foreign = await handle(owner, request("/home/owner/preflight", "POST", input),
      { kind: "agent", id: agent, action: "home-owner-preflight" }, "desktop");
    expect(foreign.status).toBe(403);
    expect((await foreign.json()).details.reason).toBe("bad_signature");

    registry = [{ ...identity.listRecord, state: "revoked" }];
    const revoked = await handle(owner, request("/home/owner/preflight", "POST", input),
      { kind: "agent", id: agent, action: "home-owner-preflight" }, "desktop");
    expect(revoked.status).toBe(403);
    expect((await revoked.json()).details.reason).toBe("bad_signature");

    registry = [identity.listRecord];
    const bad = structuredClone(input);
    bad.meta.signature = "A".repeat(86);
    const badSignature = await handle(owner, request("/home/owner/preflight", "POST", bad),
      { kind: "agent", id: agent, action: "home-owner-preflight" }, "desktop");
    expect(badSignature.status).toBe(403);
    expect((await badSignature.json()).details.reason).toBe("bad_signature");

    const expired = structuredClone(input);
    expired.meta.issuedAt = now - 60_000;
    expired.meta.expiresAt = now;
    const expiredSignature = await handle(owner, request("/home/owner/preflight", "POST", expired),
      { kind: "agent", id: agent, action: "home-owner-preflight" }, "desktop");
    expect(expiredSignature.status).toBe(401);
    expect((await expiredSignature.json()).details.reason).toBe("signature_expired");
  });

  it("stops a changed bearer requestId replay before the canonical effect RPC", async () => {
    const { signer } = platformSigner();
    const calls: string[] = [];
    const handle = matrixAgentPlacementAuthority(async (name) => {
      calls.push(name);
      if (name === "agent_home_owner_bearer_replay_admit") {
        throw domainRpcError(name, { code: "PT409", message: "agent_home_idempotency_conflict" });
      }
      throw new Error(name);
    }, { now: () => now, signer });
    const response = await handle(owner, request("/home/owner/preflight", "POST",
      fixture("owner.move.preflight-request.unsigned-phone.json")),
      { kind: "agent", id: agent, action: "home-owner-preflight" }, "ios");
    expect(response.status).toBe(409);
    expect((await response.json()).details.reason).toBe("idempotency_conflict");
    expect(calls).toEqual(["agent_home_owner_bearer_replay_admit"]);
  });

  it("refuses a catalog with an absent device key as bad_signature before persistence", async () => {
    const input = fixture<z.infer<typeof MacConnectionCatalogIngestSchema>>("mac.connection-catalog.ingest.json");
    const calls: string[] = [];
    const handle = matrixAgentPlacementAuthority(async (name) => {
      calls.push(name);
      return null;
    }, { now: () => now });
    const result = await handle(owner, request("/home/catalogs", "PUT", input),
      { kind: "agent", id: agent, action: "home-catalogs" }, "desktop");
    expect(result.status).toBe(403);
    expect((await result.json()).details.reason).toBe("bad_signature");
    expect(calls).toEqual(["agent_home_mac_executor_key"]);
  });

  it("verifies catalog bytes and returns a platform-signed content-only revision receipt", async () => {
    const { signer } = platformSigner();
    const keyPair = generateKeyPairSync("ec", { namedCurve: "prime256v1" });
    const publicDer = keyPair.publicKey.export({ format: "der", type: "spki" });
    const keyId = createHash("sha256").update(publicDer).digest("base64url");
    const input = fixture<z.infer<typeof MacConnectionCatalogIngestSchema>>("mac.connection-catalog.ingest.json");
    input.contentSha256 = createHash("sha256").update(canonicalJson(input.connections)).digest("hex");
    input.meta.signerKeyId = keyId;
    input.meta.signature = "A".repeat(86);
    input.meta.signature = sign("sha256",
      agentHomeV24SignedBytes("home.connection-catalog.ingest", input as unknown as Record<string, unknown>),
      { key: keyPair.privateKey, dsaEncoding: "ieee-p1363" }).toString("base64url");
    const receiptFixture = fixture<Record<string, unknown>>("mac.connection-catalog.receipt.json");
    const receipt = withoutTopMeta(receiptFixture, {
      _platformSequence: 7,
      contentSha256: input.contentSha256,
    });
    const rpc = async (name: string) => name === "agent_home_mac_executor_key"
      ? {
        deviceServiceId: input.deviceServiceId, keyEpoch: 1, keyId,
        publicKey: publicDer.toString("base64url"), status: "active",
        activatedAtPlatform: now - 1_000, retiredAtPlatform: null,
      }
      : receipt;
    const handle = matrixAgentPlacementAuthority(rpc, { now: () => now, signer });
    const response = await handle(owner, request("/home/catalogs", "PUT", input),
      { kind: "agent", id: agent, action: "home-catalogs" }, "desktop");
    expect(response.status).toBe(200);
    const body = await response.json();
    expect(MacConnectionCatalogReceiptSchema.safeParse(body).success).toBe(true);
    expect(body.contentSha256).toBe(input.contentSha256);

    const changed = structuredClone(input);
    changed.contentSha256 = randomBytes(32).toString("hex");
    const refused = await handle(owner, request("/home/catalogs", "PUT", changed),
      { kind: "agent", id: agent, action: "home-catalogs" }, "desktop");
    expect(refused.status).toBe(403);
    expect((await refused.json()).details.reason).toBe("bad_signature");
  });

  it("projects signed refusals/receipts and monotonic progress on the owner move and model routes", async () => {
    const { signer } = platformSigner();
    const moveRefusal = fixture<Record<string, unknown>>("owner.move.refusal.another_move_in_progress.json");
    const cancelled = fixture<Record<string, unknown>>("owner.move.progress.failed.owner_cancelled.json");
    const progress = fixture<Record<string, unknown>>("owner.move.progress.finishing.json");
    const modelReceipt = fixture<Record<string, unknown>>("owner.model-choice.receipt.json");
    const modelRefusal = fixture<Record<string, unknown>>("owner.model-choice.refusal.catalog_stale.json");
    let refuseModel = false;
    const rpc = async (name: string) => {
      if (name === "agent_home_owner_bearer_replay_admit") return "accepted";
      if (name === "agent_home_owner_move_request") {
        return withoutTopMeta(moveRefusal, { _kind: "refusal", _platformSequence: 20 });
      }
      if (name === "agent_home_owner_move_cancel") {
        return { ...cancelled, _kind: "progress", _platformSequence: 21 };
      }
      if (name === "agent_home_owner_move_progress") return progress;
      if (name === "agent_home_owner_model_choice_write") {
        return refuseModel
          ? withoutTopMeta(modelRefusal, { _kind: "model_refusal", _platformSequence: 23 })
          : withoutTopMeta(modelReceipt, { _kind: "receipt", _platformSequence: 22 });
      }
      throw new Error(name);
    };
    const handle = matrixAgentPlacementAuthority(rpc, { now: () => now, signer });
    const moveInput = fixture("owner.move.request.unsigned-phone.json");
    const refusedMove = await handle(owner, request("/home/owner/moves", "POST", moveInput),
      { kind: "agent", id: agent, action: "home-owner-moves" }, "ios");
    expect(refusedMove.status).toBe(409);
    expect(AgentHomeOwnerMoveRefusalSchema.safeParse(await refusedMove.json()).success).toBe(true);

    const cancelInput = fixture("owner.move.cancel.unsigned-phone.json");
    const cancel = await handle(owner, request("/home/owner/moves", "DELETE", cancelInput),
      { kind: "agent", id: agent, action: "home-owner-moves" }, "ios");
    expect(cancel.status).toBe(200);
    expect(AgentHomeOwnerMoveProgressSchema.safeParse(await cancel.json()).success).toBe(true);
    const progressResponse = await handle(owner, request("/home/owner/moves/move", "GET"),
      { kind: "agent", id: agent, action: "home-owner-progress", moveId: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa" }, "ios");
    expect(progressResponse.status).toBe(200);
    expect((await progressResponse.json()).sequence).toBe(1);

    const modelInput = fixture("owner.model-choice.write.unsigned-phone.json");
    const receipt = await handle(owner, request("/home/owner/model-choice", "PUT", modelInput),
      { kind: "agent", id: agent, action: "home-owner-model-choice" }, "ios");
    expect(receipt.status).toBe(200);
    expect(AgentHomeOwnerModelChoiceReceiptSchema.safeParse(await receipt.json()).success).toBe(true);
    refuseModel = true;
    const refusal = await handle(owner, request("/home/owner/model-choice", "PUT", modelInput),
      { kind: "agent", id: agent, action: "home-owner-model-choice" }, "ios");
    expect(refusal.status).toBe(409);
    expect(AgentHomeOwnerModelChoiceRefusalSchema.safeParse(await refusal.json()).success).toBe(true);
  });

  it("serves the owner model-application projection and verifies Mac reports before persistence", async () => {
    const keyPair = generateKeyPairSync("ec", { namedCurve: "prime256v1" });
    const publicDer = keyPair.publicKey.export({ format: "der", type: "spki" });
    const keyId = createHash("sha256").update(publicDer).digest("base64url");
    const applied = fixture<Record<string, unknown>>("model-choice.projection.applied.json");
    const report = fixture<z.infer<typeof HomeModelApplicationReportSchema>>("model-choice.application.report.json");
    report.meta.signerKeyId = keyId;
    report.meta.signature = "A".repeat(86);
    report.meta.signature = sign("sha256",
      agentHomeV24SignedBytes("home.model-choice.application", report as unknown as Record<string, unknown>),
      { key: keyPair.privateKey, dsaEncoding: "ieee-p1363" }).toString("base64url");
    const calls: string[] = [];
    const rpc = async (name: string) => {
      calls.push(name);
      if (name === "agent_home_mac_executor_key") return {
        deviceServiceId: report.meta.deviceServiceId, keyEpoch: 1, keyId,
        publicKey: publicDer.toString("base64url"), status: "active",
        activatedAtPlatform: now - 1_000, retiredAtPlatform: null,
      };
      return applied;
    };
    const handle = matrixAgentPlacementAuthority(rpc, { now: () => now });
    const read = await handle(owner, request("/home/owner/model-choice/application", "GET"),
      { kind: "agent", id: agent, action: "home-owner-model-application" }, "ios");
    expect(read.status).toBe(200);
    expect(ModelApplicationProjectionSchema.safeParse(await read.json()).success).toBe(true);
    const written = await handle(owner, request("/home/model-choice/application", "PUT", report),
      { kind: "agent", id: agent, action: "home-model-application" }, "desktop");
    expect(written.status).toBe(200);
    expect(ModelApplicationProjectionSchema.safeParse(await written.json()).success).toBe(true);
    expect(calls).toEqual(["agent_home_owner_model_application_read", "agent_home_mac_executor_key",
      "agent_home_model_application_report"]);
  });

  it("keeps model-application CAS refusals in the closed Matrix error envelope", () => {
    for (const reason of ["wrong_device", "stale_home", "active_move_changed", "stale_choice_revision",
      "stale_catalog_revision", "choice_mismatch", "idempotency_conflict"]) {
      const error = domainRpcError("agent_home_model_application_report", { code: "PT409", message: reason });
      expect(error).toBeInstanceOf(CloudAuthorityError);
      expect((error as CloudAuthorityError).status).toBe(409);
      expect((error as CloudAuthorityError).reason).toBe(reason);
    }
  });
});
