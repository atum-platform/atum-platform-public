import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import test from "node:test";
import {
  COMPANY_S2_ADOPTION_PROFILE,
  companyS2AdoptionController,
  parseCompanyS2AdoptionAbortInput,
  parseCompanyS2AdoptionCommitInput,
  parseCompanyS2AdoptionFenceRepairInput,
  parseCompanyS2AdoptionPlanInput,
  parseCompanyS2AdoptionStatus,
  parseCompanyS2FenceEvidence,
  revokeRetainedLegacySessionWithReadback,
} from "./company-s2-adoption.ts";

const CONTROLLER = "67300000-0000-4000-8000-000000000001";
const COMPANY = "67300000-0000-4000-8000-000000000002";
const AGENT = "67300000-0000-4000-8000-000000000003";
const EXECUTOR = "67300000-0000-4000-8000-000000000004";
const COMPUTER = "67300000-0000-4000-8000-000000000005";
const INCARNATION = "67300000-0000-4000-8000-000000000006";
const CHANNEL = "67300000-0000-4000-8000-000000000007";
const TOKEN = "A".repeat(43);
const DIGEST = createHash("sha256").update(TOKEN, "utf8").digest("hex");

function req(
  path: string,
  method: "GET" | "POST",
  body?: unknown,
  headers: Record<string, string> = {},
): Request {
  return new Request(`https://atum.invalid${path}`, {
    method,
    headers: {
      "x-atum-controller": CONTROLLER,
      authorization: `Bearer ${TOKEN}`,
      ...(body !== undefined ? { "content-type": "application/json" } : {}),
      ...headers,
    },
    ...(body !== undefined ? { body: JSON.stringify(body) } : {}),
  });
}

function sampleStatus(overrides: Record<string, unknown> = {}) {
  return {
    schemaVersion: 1,
    companyId: COMPANY,
    agentPrincipal: AGENT,
    executorId: EXECUTOR,
    held: false,
    mode: "fresh",
    state: "planned",
    modelAlias: "nguyet-thuc",
    defaultChannelId: null,
    defaultRoomId: null,
    targetComputer: COMPUTER,
    targetIncarnation: INCARNATION,
    fundingInitialized: true,
    fundingSnapshot: { present: true, enabled: true, payerStopped: false },
    cutoverState: null,
    manifestAdmitted: false,
    ratelimitVerified: false,
    switchedAt: null,
    abortedAt: null,
    abortReason: null,
    repairReason: null,
    legacyPairs: { active: 0, retired: 0, teardownPending: 0, teardownComplete: 0, purged: 0 },
    runtime: null,
    inventory: { blockers: [] },
    updatedAt: "2026-12-22T10:00:00Z",
    ...overrides,
  };
}

test("strict parsers reject extra keys, bad UUIDs, and missing fence fields", () => {
  const validPlan = {
    schemaVersion: 1,
    companyId: COMPANY,
    agentPrincipal: AGENT,
    computer: COMPUTER,
    incarnation: INCARNATION,
    image: "hermes:s2",
    homeRoot: "/srv/hermes",
    credentialBinding: "cred-1",
    initializeMissingFunding: true,
  };
  assert.ok(parseCompanyS2AdoptionPlanInput(validPlan));
  assert.equal(parseCompanyS2AdoptionPlanInput({ ...validPlan, startedBy: "spoof" }), null);
  assert.equal(parseCompanyS2AdoptionPlanInput({ ...validPlan, extraKey: 1 }), null);
  assert.equal(parseCompanyS2AdoptionPlanInput({ ...validPlan, companyId: "not-a-uuid" }), null);

  const freshFence = {
    evidenceId: "ev-fresh-1",
    drained: true,
    stopped: true,
    credentialsRevoked: true,
    storageFenced: true,
    freshHomeVerified: true,
    legacyHomeEmptyVerified: true,
    oldMasSessionRevokeReadbackVerified: true,
  };
  assert.ok(parseCompanyS2FenceEvidence(freshFence));
  assert.equal(parseCompanyS2FenceEvidence({ ...freshFence, oldMasSessionRevokeReadbackVerified: false }), null);
  assert.equal(parseCompanyS2FenceEvidence({ ...freshFence, extra: true }), null);

  const retainedFence = {
    evidenceId: "ev-ret-1",
    drained: true,
    stopped: true,
    credentialsRevoked: true,
    storageFenced: true,
    freshHomeVerified: true,
    legacyHomeFencedVerified: true,
    oldMasSessionRevokeReadbackVerified: true,
    retainedDigest: "a".repeat(64),
  };
  assert.ok(parseCompanyS2FenceEvidence(retainedFence));
  assert.equal(parseCompanyS2FenceEvidence({ ...retainedFence, retainedDigest: "bad" }), null);
  assert.ok(parseCompanyS2AdoptionCommitInput({
    schemaVersion: 1,
    companyId: COMPANY,
    agentPrincipal: AGENT,
    fence: retainedFence,
  }));
  assert.ok(parseCompanyS2AdoptionAbortInput({
    schemaVersion: 1,
    companyId: COMPANY,
    agentPrincipal: AGENT,
    reason: "pre-switch abort",
  }));
  assert.equal(parseCompanyS2AdoptionAbortInput({
    schemaVersion: 1,
    companyId: COMPANY,
    agentPrincipal: AGENT,
    reason: "pre-switch abort",
    evidence: { sessionId: "S1", revokeReadbackVerified: true },
  }), null);
  assert.ok(parseCompanyS2AdoptionFenceRepairInput({
    schemaVersion: 1,
    companyId: COMPANY,
    agentPrincipal: AGENT,
    action: "fence",
    reason: "host degraded",
  }));
  assert.equal(parseCompanyS2AdoptionFenceRepairInput({
    schemaVersion: 1,
    companyId: COMPANY,
    agentPrincipal: AGENT,
    action: "rollback",
    reason: "not allowed",
  }), null);
  assert.ok(parseCompanyS2AdoptionStatus(sampleStatus(), COMPANY));
  assert.equal(parseCompanyS2AdoptionStatus(sampleStatus({ extra: 1 }), COMPANY), null);
});

test("controller fails closed when disabled or given forged actor/company headers", async () => {
  const calls: string[] = [];
  const disabled = companyS2AdoptionController(async (name) => {
    calls.push(name);
    return true;
  }, () => false);
  const resDisabled = await disabled(req(`/status?companyId=${COMPANY}`, "GET"), ["status"]);
  assert.equal(resDisabled.status, 503);
  assert.equal(calls.length, 0);

  const enabled = companyS2AdoptionController(async (name) => {
    calls.push(name);
    return true;
  }, () => true);

  for (const header of ["x-atum-actor", "origin", "cookie", "x-atum-principal", "x-atum-company", "x-atum-payer"]) {
    const res = await enabled(req(`/status?companyId=${COMPANY}`, "GET", undefined, { [header]: "forged" }), ["status"]);
    assert.equal(res.status, 403, `header ${header} must be denied`);
  }
  assert.equal(calls.length, 0);
});

test("controller verifies controller credentials before read-only status & plan/switch/abort/repair", async () => {
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const handle = companyS2AdoptionController(async (entry, args) => {
    assert.equal(entry, "company_s2_adoption_controller");
    const name = String(args.p_operation);
    calls.push({ name, args });
    if (name === "company_s2_adoption_status") return sampleStatus({ held: true, mode: null, state: "unplanned" });
    if (name === "company_s2_adoption_funding_initialize") {
      return {
        schemaVersion: 1,
        companyId: COMPANY,
        initialized: true,
        changed: true,
        enabled: true,
        payerStopped: false,
        taskLimit: 1000,
        companyDailyLimitMicroProtons: 20000,
        requesterDailyLimitMicroProtons: 5000,
        revision: 2,
        walletBalanceMicroProtons: 0,
      };
    }
    if (name === "company_s2_adoption_plan") return sampleStatus({ state: "planned" });
    if (name === "company_s2_adoption_commit_switch") {
      return sampleStatus({
        state: "adopted",
        defaultChannelId: CHANNEL,
        defaultRoomId: "!default:atum.invalid",
        cutoverState: "serving",
        manifestAdmitted: true,
        ratelimitVerified: true,
        switchedAt: "2026-12-22T10:05:00Z",
      });
    }
    if (name === "company_s2_adoption_retire_pairs") {
      return {
        schemaVersion: 1,
        companyId: COMPANY,
        agentPrincipal: AGENT,
        total: 1,
        teardownPending: 0,
        teardownComplete: 1,
        receipts: [{ membershipIncarnation: INCARNATION, teardownState: "complete" }],
      };
    }
    throw new Error(`unexpected rpc ${name}`);
  }, () => true);

  const statusRes = await handle(req(`/status?companyId=${COMPANY}`, "GET"), ["status"]);
  assert.equal(statusRes.status, 200);
  const statusJson = await statusRes.json() as { profile: string; adoption: { held: boolean; state: string } };
  assert.equal(statusJson.profile, COMPANY_S2_ADOPTION_PROFILE);
  assert.equal(statusJson.adoption.held, true);
  assert.equal(calls[0]?.name, "company_s2_adoption_status");
  assert.deepEqual(calls[0]?.args, { p_controller: CONTROLLER, p_credential_digest: DIGEST, p_operation: "company_s2_adoption_status", p_args: { p_company: COMPANY, p_agent: null } });

  const fundingRes = await handle(req("/funding-init", "POST", { schemaVersion: 1, companyId: COMPANY }), ["funding-init"]);
  assert.equal(fundingRes.status, 200);
  const fundingJson = await fundingRes.json() as { funding: { walletBalanceMicroProtons: number; enabled: boolean } };
  assert.equal(fundingJson.funding.walletBalanceMicroProtons, 0);
  assert.equal(fundingJson.funding.enabled, true);

  const commitRes = await handle(req("/commit-switch", "POST", {
    schemaVersion: 1,
    companyId: COMPANY,
    agentPrincipal: AGENT,
    fence: {
      evidenceId: "ev-fresh-1",
      drained: true,
      stopped: true,
      credentialsRevoked: true,
      storageFenced: true,
      freshHomeVerified: true,
      legacyHomeEmptyVerified: true,
      oldMasSessionRevokeReadbackVerified: true,
    },
  }), ["commit-switch"]);
  assert.equal(commitRes.status, 200);
  const commitJson = await commitRes.json() as { adoption: { state: string; manifestAdmitted: boolean } };
  assert.equal(commitJson.adoption.state, "adopted");
  assert.equal(commitJson.adoption.manifestAdmitted, true);

  const retireRes = await handle(req("/retire-pairs", "POST", {
    schemaVersion: 1,
    companyId: COMPANY,
    agentPrincipal: AGENT,
  }), ["retire-pairs"]);
  assert.equal(retireRes.status, 200);
  const retireJson = await retireRes.json() as { retirements: { teardownComplete: number } };
  assert.equal(retireJson.retirements.teardownComplete, 1);
});

test("controller maps App Review hold to 403 rollout_held and post-switch abort to 409 conflict", async () => {
  const handle = companyS2AdoptionController(async (entry, args) => {
    assert.equal(entry, "company_s2_adoption_controller");
    const name = String(args.p_operation);
    if (name === "company_s2_adoption_plan") throw new Error("company_rollout_held");
    if (name === "company_s2_adoption_abort") throw new Error("company_adoption_already_switched");
    throw new Error("unexpected");
  }, () => true);

  const heldRes = await handle(req("/plan", "POST", {
    schemaVersion: 1,
    companyId: "c1c00001-0000-4000-8000-000000000001",
    agentPrincipal: AGENT,
    computer: COMPUTER,
    incarnation: INCARNATION,
    image: "hermes:s2",
    homeRoot: "/srv/hermes",
    credentialBinding: "cred-1",
  }), ["plan"]);
  assert.equal(heldRes.status, 403);
  assert.deepEqual(await heldRes.json(), { schemaVersion: 1, error: { code: "rollout_held" } });

  const abortRes = await handle(req("/abort", "POST", {
    schemaVersion: 1,
    companyId: COMPANY,
    agentPrincipal: AGENT,
    reason: "late abort attempt",
  }), ["abort"]);
  assert.equal(abortRes.status, 409);
  assert.deepEqual(await abortRes.json(), { schemaVersion: 1, error: { code: "conflict" } });
});

test("revokeRetainedLegacySessionWithReadback refuses unconfirmed MAS revocation", async () => {
  const rpcCalls: string[] = [];
  await assert.rejects(
    revokeRetainedLegacySessionWithReadback({
      companyId: COMPANY,
      agentPrincipal: AGENT,
      rpc: async (name) => {
        rpcCalls.push(name);
        if (name === "company_runtime_cutover_legacy_revoking") return { legacySessionId: "LEGACYSESS1" };
        throw new Error(`unexpected ${name}`);
      },
      mas: {
        session: async () => ({ revoked: true }),
        personalSessionStatus: async () => "active",
      },
    }),
    /unavailable/,
  );
  assert.deepEqual(rpcCalls, ["company_runtime_cutover_legacy_revoking"]);

  rpcCalls.length = 0;
  const ok = await revokeRetainedLegacySessionWithReadback({
    companyId: COMPANY,
    agentPrincipal: AGENT,
    rpc: async (name, args) => {
      rpcCalls.push(name);
      if (name === "company_runtime_cutover_legacy_revoking") return { legacySessionId: "LEGACYSESS2" };
      if (name === "company_runtime_cutover_legacy_revoked") {
        assert.deepEqual(args.p_evidence, { sessionId: "LEGACYSESS2", revokeReadbackVerified: true });
        return { state: "session_revoked" };
      }
      throw new Error(`unexpected ${name}`);
    },
    mas: {
      session: async () => ({ revoked: true }),
      personalSessionStatus: async () => "revoked",
    },
  });
  assert.deepEqual(ok, { sessionId: "LEGACYSESS2", cutoverState: "session_revoked" });
  assert.deepEqual(rpcCalls, [
    "company_runtime_cutover_legacy_revoking",
    "company_runtime_cutover_legacy_revoked",
  ]);
});

test("held or unassigned scope never reaches MAS, even on begin-switch", async () => {
  const actions: unknown[] = [];
  const handle = companyS2AdoptionController(async (_name, args) => {
    actions.push(args.p_operation);
    throw new Error("company_rollout_held");
  }, () => true, {
    async session() { actions.push("mas"); },
    async personalSessionStatus() { actions.push("readback"); return "active"; },
  });
  const result = await handle(req("/begin-switch", "POST", {
    schemaVersion: 1, companyId: COMPANY, agentPrincipal: AGENT,
  }), ["begin-switch"]);
  assert.equal(result.status, 403);
  assert.deepEqual(actions, ["company_s2_adoption_begin_switch"]);
});

test("a controller cannot change global host capacity or attest revocation on abort", async () => {
  const handle = companyS2AdoptionController(async () => assert.fail("unexpected RPC"), () => true);
  for (const action of ["host-capacity", "abort"]) {
    const result = await handle(req("/" + action, "POST", {
      schemaVersion: 1, companyId: COMPANY, agentPrincipal: AGENT,
      reason: "abort", evidence: { sessionId: "S1", revokeReadbackVerified: true },
    }), [action]);
    assert.equal(result.status, 400);
  }
});
