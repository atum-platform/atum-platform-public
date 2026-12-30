import { describe, expect, it } from "vitest";
import { companyPrivateCosNative } from "../company-private-cos.ts";
import {
  COMPANY_S2_ADOPTION_PROFILE,
  companyS2AdoptionController,
  parseCompanyS2AdoptionStatus,
} from "../company-s2-adoption.ts";

const CONTROLLER = "67300000-0000-4000-8000-000000000011";
const COMPANY = "67300000-0000-4000-8000-000000000012";
const AGENT = "67300000-0000-4000-8000-000000000013";
const MEMBER = "67300000-0000-4000-8000-000000000014";
const INCARNATION = "67300000-0000-4000-8000-000000000015";
const OPERATION = "67300000-0000-4000-8000-000000000016";
const TOKEN = "B".repeat(43);

describe("S2 company adoption controller & frozen v1.0.12 wire compatibility", () => {
  it("preserves frozen v1.0.12 private-cos GET/POST shapes while mapping mid-adoption freeze cleanly", async () => {
    const actor = { issuer: "https://issuer.invalid", subject: "SUB", principal: MEMBER };

    // Frozen wire 1.3 ensure during freeze -> 409 conflict (PT409), never a broken shape.
    const frozenHandle = companyPrivateCosNative(async () => {
      throw Object.assign(new Error("matrix_request_conflict"), { code: "PT409" });
    }, () => true);

    const freezeRes = await frozenHandle(
      actor,
      new Request(`https://atum.invalid/api/matrix/v1/companies/${COMPANY}/private-cos`, {
        method: "POST",
        headers: {
          "content-type": "application/json",
          "Atum-Company-Wire": "1.3",
        },
        body: JSON.stringify({
          schemaVersion: 1,
          requestId: OPERATION,
          action: "ensure",
          trigger: "dm_open",
        }),
      }),
      { action: "private-cos-ensure", companyId: COMPANY },
    );
    expect(freezeRes.status).toBe(409);
    expect(await freezeRes.json()).toEqual({ schemaVersion: 1, error: { code: "conflict" } });

    // Post-switch wire 1.3 ensure -> exact 202 preparing receipt with fresh incarnation (zero legacy pair dependency).
    const adoptedHandle = companyPrivateCosNative(async () => ({
      schemaVersion: 2,
      profile: "atum.company-private-cos/1.1",
      state: "preparing",
      pair: {
        companyPrincipal: COMPANY,
        memberPrincipal: MEMBER,
        membershipIncarnation: INCARNATION,
      },
      greetingState: "pending",
      operationId: OPERATION,
    }), () => true);

    const ensureRes = await adoptedHandle(
      actor,
      new Request(`https://atum.invalid/api/matrix/v1/companies/${COMPANY}/private-cos`, {
        method: "POST",
        headers: {
          "content-type": "application/json",
          "Atum-Company-Wire": "1.3",
        },
        body: JSON.stringify({
          schemaVersion: 1,
          requestId: OPERATION,
          action: "ensure",
          trigger: "dm_open",
        }),
      }),
      { action: "private-cos-ensure", companyId: COMPANY },
    );
    expect(ensureRes.status).toBe(202);
    expect(await ensureRes.json()).toEqual({
      schemaVersion: 2,
      profile: "atum.company-private-cos/1.1",
      state: "preparing",
      pair: {
        companyPrincipal: COMPANY,
        memberPrincipal: MEMBER,
        membershipIncarnation: INCARNATION,
      },
      greetingState: "pending",
      operationId: OPERATION,
    });
  });

  it("executes full adoption controller status/freeze/drain/begin-switch/fence-repair contract strictly", async () => {
    const rpcCalls: string[] = [];
    const base = {
      schemaVersion: 1,
      companyId: COMPANY,
      agentPrincipal: AGENT,
      executorId: "67300000-0000-4000-8000-000000000017",
      held: false,
      mode: "retained",
      state: "freezing",
      modelAlias: "nguyet-thuc",
      defaultChannelId: "67300000-0000-4000-8000-000000000018",
      defaultRoomId: "!default:atum.invalid",
      targetComputer: "67300000-0000-4000-8000-000000000019",
      targetIncarnation: "67300000-0000-4000-8000-000000000020",
      fundingInitialized: true,
      fundingSnapshot: { present: true, enabled: true, payerStopped: false },
      cutoverState: "prepared",
      manifestAdmitted: false,
      ratelimitVerified: true,
      switchedAt: null,
      abortedAt: null,
      abortReason: null,
      repairReason: null,
      legacyPairs: { active: 1, retired: 0, teardownPending: 0, teardownComplete: 0, purged: 0 },
      runtime: { runtime: "controller", state: "active", desired: "stopped" },
      inventory: { blockers: [] },
      updatedAt: "2026-12-22T10:10:00Z",
    };

    const handler = companyS2AdoptionController(async (entry, args) => {
      expect(entry).toBe("company_s2_adoption_controller");
      const name = String(args.p_operation);
      rpcCalls.push(name);
      if (name === "company_runtime_cutover_legacy_revoking") return { legacySessionId: "SESSION" };
      if (name === "company_runtime_cutover_legacy_revoked") {
        expect(args.p_args).toMatchObject({ p_evidence: { sessionId: "SESSION", revokeReadbackVerified: true } });
        return { state: "session_revoked" };
      }
      if (name === "company_s2_adoption_freeze") return base;
      if (name === "company_s2_adoption_drain") return { ...base, state: "drained", cutoverState: "quiesced" };
      if (name === "company_s2_adoption_begin_switch") return { ...base, state: "switching", cutoverState: "begun" };
      if (name === "company_s2_adoption_fence_repair") {
        return {
          ...base,
          state: "repair_required",
          cutoverState: "serving",
          manifestAdmitted: true,
          switchedAt: "2026-12-22T10:12:00Z",
          repairReason: "host_unhealthy",
        };
      }
      throw new Error(`unexpected ${name}`);
    }, () => true, {
      async session(action, binding) {
        expect(action).toBe("revoke");
        expect(binding).toEqual({ sessionId: "SESSION" });
      },
      async personalSessionStatus() { return "revoked"; },
    });

    const post = (action: string, payload: unknown) => handler(
      new Request(`https://atum.invalid/${action}`, {
        method: "POST",
        headers: {
          "content-type": "application/json",
          "x-atum-controller": CONTROLLER,
          authorization: `Bearer ${TOKEN}`,
        },
        body: JSON.stringify(payload),
      }),
      [action],
    );

    const r1 = await post("freeze", { schemaVersion: 1, companyId: COMPANY, agentPrincipal: AGENT });
    expect(r1.status).toBe(200);
    const j1 = await r1.json();
    expect(j1.profile).toBe(COMPANY_S2_ADOPTION_PROFILE);
    expect(parseCompanyS2AdoptionStatus(j1.adoption, COMPANY)?.state).toBe("freezing");

    const r2 = await post("drain", { schemaVersion: 1, companyId: COMPANY, agentPrincipal: AGENT });
    expect(r2.status).toBe(200);
    expect((await r2.json()).adoption.state).toBe("drained");

    const r3 = await post("begin-switch", { schemaVersion: 1, companyId: COMPANY, agentPrincipal: AGENT });
    expect(r3.status).toBe(200);
    expect((await r3.json()).adoption.state).toBe("switching");

    const r4 = await post("fence-repair", {
      schemaVersion: 1,
      companyId: COMPANY,
      agentPrincipal: AGENT,
      action: "fence",
      reason: "host_unhealthy",
    });
    expect(r4.status).toBe(200);
    expect((await r4.json()).adoption.state).toBe("repair_required");

    // Reject unknown action and extra keys fail-closed with 400.
    const rBadAction = await post("bulk-flip", { schemaVersion: 1, companyId: COMPANY, agentPrincipal: AGENT });
    expect(rBadAction.status).toBe(400);
    const rExtraKey = await post("freeze", { schemaVersion: 1, companyId: COMPANY, agentPrincipal: AGENT, force: true });
    expect(rExtraKey.status).toBe(400);

    expect(rpcCalls).toEqual([
      "company_s2_adoption_freeze",
      "company_s2_adoption_drain",
      "company_s2_adoption_begin_switch",
      "company_runtime_cutover_legacy_revoking",
      "company_runtime_cutover_legacy_revoked",
      "company_s2_adoption_fence_repair",
    ]);
  });
});
