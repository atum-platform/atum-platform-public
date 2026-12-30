import { describe, expect, it, vi } from "vitest";

import {
  runCompanyAIIdentityRecovery,
  type CompanyAIIdentityRecoveryInput,
} from "../company-ai-identity-recovery.ts";

const input: CompanyAIIdentityRecoveryInput = {
  operator: "op:minh",
  requestId: "38800000-0000-4000-8000-000000000001",
  companyId: "d6e07954-be2e-42d0-bcda-7b9efe7e02ce",
  agentPrincipal: "d4c70fee-4f95-4471-8cbe-0263afcd4d41",
  executorId: "54d27d1a-3666-4a09-a505-09fd586ed279",
  reason: "owner report 2026-11-02",
};

const issuer = "https://mas.recovery.invalid/";
const args = {
  p_operator: input.operator,
  p_request: input.requestId,
  p_company: input.companyId,
  p_agent: input.agentPrincipal,
  p_executor: input.executorId,
  p_reason: input.reason,
};

const preconditions = {
  agentState: "attention",
  executorState: "revoked",
  enrollmentState: "revoked",
  trustState: "recovery_needed",
  leaseState: "expired",
  unresolvedSessionOperation: false,
  revokedOperation: true,
  bindingExact: true,
};

const plan = {
  schemaVersion: 1,
  state: "eligible",
  companyId: input.companyId,
  agentPrincipal: input.agentPrincipal,
  executorId: input.executorId,
  assignmentEpoch: 3,
  leaseGeneration: 5,
  preconditions,
  retained: { home: true, homeEpoch: 1, custodyRows: 1, identity: true },
  result: null,
  _issuer: issuer,
  _masUser: "RECOVERYMAS",
  _matrixUser: "@chief-of-staff:recovery.invalid",
  _sessionId: "RECOVERYSESSION",
};

const result = {
  schemaVersion: 1,
  companyId: input.companyId,
  agentPrincipal: input.agentPrincipal,
  executorId: input.executorId,
  assignmentEpoch: 4,
  leaseGeneration: 6,
  state: "preparing",
  retainedIdentity: true,
  retainedHome: true,
  retainedCustodyRows: 1,
  replayed: false,
};

function mas(options: { status?: "active" | "locked" | "deactivated"; matrixUser?: string;
  session?: "active" | "revoked" } = {}) {
  return {
    userStatus: vi.fn(async () => options.status ?? "active" as const),
    userMatrixId: vi.fn(async () => options.matrixUser ?? plan._matrixUser),
    personalSessionStatus: vi.fn(async () => options.session ?? "revoked" as const),
  };
}

describe("Company AI identity recovery operator adapter", () => {
  it("derives all provider preconditions during dry-run and performs no recovery RPC", async () => {
    const authority = mas();
    const rpc = vi.fn(async (name: string) => {
      if (name === "company_ai_identity_recovery_plan") return plan;
      throw new Error("effect called");
    });

    const report = await runCompanyAIIdentityRecovery({ input, apply: false, issuer, mas: authority, rpc });

    expect(report).toMatchObject({ ok: true, state: "dry_run", assignmentEpoch: 3,
      provider: { identity: "active", matrixBinding: "matches", session: "revoked" } });
    expect(rpc).toHaveBeenCalledOnce();
    expect(rpc).toHaveBeenCalledWith("company_ai_identity_recovery_plan", args);
    expect(authority.userStatus).toHaveBeenCalledWith({ issuer, masUser: plan._masUser });
    expect(authority.userMatrixId).toHaveBeenCalledWith({ issuer, masUser: plan._masUser });
    expect(authority.personalSessionStatus).toHaveBeenCalledWith(plan._sessionId);
  });

  it("checks MAS first, then applies only the exact operator request without caller provider flags", async () => {
    const events: string[] = [];
    const authority = {
      userStatus: vi.fn(async () => { events.push("mas.identity"); return "active" as const; }),
      userMatrixId: vi.fn(async () => { events.push("mas.binding"); return plan._matrixUser; }),
      personalSessionStatus: vi.fn(async () => { events.push("mas.session"); return "revoked" as const; }),
    };
    const rpc = vi.fn(async (name: string, received: Record<string, unknown>) => {
      events.push(`rpc.${name}`);
      expect(received).toEqual(args);
      expect(received).not.toHaveProperty("providerIdentityActive");
      expect(received).not.toHaveProperty("providerSessionRevoked");
      return name === "company_ai_identity_recovery_plan" ? plan : result;
    });

    const report = await runCompanyAIIdentityRecovery({ input, apply: true, issuer, mas: authority, rpc });

    expect(report).toMatchObject({ ok: true, state: "applied", assignmentEpoch: 4, leaseGeneration: 6 });
    expect(events).toEqual(["rpc.company_ai_identity_recovery_plan", "mas.identity", "mas.binding",
      "mas.session", "rpc.company_ai_identity_recover"]);
  });

  it("refuses an active old provider session without calling the effect RPC", async () => {
    const authority = mas({ session: "active" });
    const rpc = vi.fn(async () => plan);

    const report = await runCompanyAIIdentityRecovery({ input, apply: true, issuer, mas: authority, rpc });

    expect(report).toMatchObject({ ok: false, state: "refused", code: "provider_session_not_revoked" });
    expect(rpc).toHaveBeenCalledOnce();
  });

  it("refuses inactive or mismatched service identity before reading the session", async () => {
    const inactive = mas({ status: "locked" });
    const rpc = vi.fn(async () => plan);
    await expect(runCompanyAIIdentityRecovery({ input, apply: true, issuer, mas: inactive, rpc }))
      .resolves.toMatchObject({ ok: false, code: "provider_identity_inactive" });
    expect(inactive.personalSessionStatus).not.toHaveBeenCalled();

    const mismatched = mas({ matrixUser: "@different:recovery.invalid" });
    await expect(runCompanyAIIdentityRecovery({ input, apply: true, issuer, mas: mismatched, rpc }))
      .resolves.toMatchObject({ ok: false, code: "provider_identity_mismatch" });
    expect(mismatched.personalSessionStatus).not.toHaveBeenCalled();
  });

  it("replays the durable receipt without re-trusting live provider state", async () => {
    const replayPlan = { ...plan, state: "replayed", assignmentEpoch: 4, leaseGeneration: 6,
      preconditions: { ...preconditions, agentState: "preparing", executorState: "creating",
        enrollmentState: "provisioning", trustState: "pending", leaseState: "absent" },
      result: { ...result, replayed: true }, _issuer: null, _masUser: null, _matrixUser: null, _sessionId: null };
    const authority = mas();
    const rpc = vi.fn(async (name: string) => name === "company_ai_identity_recovery_plan"
      ? replayPlan : { ...result, replayed: true });

    const report = await runCompanyAIIdentityRecovery({ input, apply: true, issuer, mas: authority, rpc });

    expect(report).toMatchObject({ ok: true, state: "replayed", assignmentEpoch: 4 });
    expect(authority.userStatus).not.toHaveBeenCalled();
    expect(authority.userMatrixId).not.toHaveBeenCalled();
    expect(authority.personalSessionStatus).not.toHaveBeenCalled();
    expect(rpc).toHaveBeenCalledTimes(2);
  });

  it("prints database refusal preconditions without touching MAS", async () => {
    const refused = { ...plan, state: "refused", preconditions: { ...preconditions, leaseState: "live" },
      _issuer: null, _masUser: null, _matrixUser: null, _sessionId: null };
    const authority = mas();
    const rpc = vi.fn(async () => refused);

    const report = await runCompanyAIIdentityRecovery({ input, apply: false, issuer, mas: authority, rpc });

    expect(report).toMatchObject({ ok: false, state: "refused", code: "database_preconditions",
      preconditions: { leaseState: "live" } });
    expect(authority.userStatus).not.toHaveBeenCalled();
  });
});
