import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";
import { z } from "zod";
import { AgentCommitRequestSchema } from "../src/agent-home.js";
import {
  COMPANY_AI_CAPABILITY_PROFILE,
  COMPANY_AI_DISPLAY_NAME,
  COMPANY_AI_PROFILE,
  CompanyAIAssignmentWorkPageSchema,
  CompanyAIAgentRequestSchema,
  CompanyAIAgentResponseSchema,
  CompanyAIAgentTakeResponseSchema,
  CompanyAICapabilityProfileSchema,
  CompanyAIChannelMembersSchema,
  CompanyAIConfigureRequestSchema,
  CompanyAIContextRequestSchema,
  CompanyAIContextResponseSchema,
  CompanyAICustodyRequestSchema,
  CompanyAICustodyResponseSchema,
  CompanyAIFileRefV2Schema,
  CompanyAIIntakeRequestSchema,
  CompanyAIIntakeResponseSchema,
  CompanyAIInvocationRequestSchema,
  CompanyAIInvocationResponseSchema,
  CompanyAILeaseRequestSchema,
  CompanyAILeaseResponseSchema,
  CompanyAIMembershipReconciledRequestSchema,
  CompanyAIMembershipReconciledResponseSchema,
  CompanyAIMembershipWorkPageSchema,
  CompanyAIOutboxBodySchema,
  CompanyAIOwnerSchema,
  CompanyAISessionRequestSchema,
  CompanyAISessionResponseSchema,
  CompanyAIPublishCheckRequestSchema,
  CompanyAIPublishCheckResponseSchema,
  CompanyAITaskStopRequestSchema,
  CompanyAITaskStopResponseSchema,
  CompanyAIViewSchema,
  CompanyAIVerifiedEventSchema,
} from "../src/company-ai.js";

const root = new URL("../../../spec/company-ai/v1/", import.meta.url);
const personalHomeRoot = new URL("../../../spec/agent-home/v1.8/", import.meta.url);
const fixture = (name: string): unknown => JSON.parse(readFileSync(new URL(`fixtures/${name}`, root), "utf8"));
const contract = JSON.parse(readFileSync(new URL("contract.json", root), "utf8")) as {
  fixtures: Array<{ file: string; message: string; expect: "accept" | "reject" }>;
};

const schemas: Record<string, { safeParse(value: unknown): { success: boolean } }> = {
  "agent.request": CompanyAIAgentRequestSchema,
  "agent.response": CompanyAIAgentResponseSchema,
  "ai-view.response": CompanyAIViewSchema,
  "configure.request": CompanyAIConfigureRequestSchema,
  "stop.request": CompanyAITaskStopRequestSchema,
  "stop.response": CompanyAITaskStopResponseSchema,
  "assignment-work.response": CompanyAIAssignmentWorkPageSchema,
  "lease.request": CompanyAILeaseRequestSchema,
  "lease.response": CompanyAILeaseResponseSchema,
  "session.request": CompanyAISessionRequestSchema,
  "session.response": CompanyAISessionResponseSchema,
  "custody.request": CompanyAICustodyRequestSchema,
  "custody.response": CompanyAICustodyResponseSchema,
  "membership-work.response": CompanyAIMembershipWorkPageSchema,
  "channel-members.response": CompanyAIChannelMembersSchema,
  "membership-reconciled.request": CompanyAIMembershipReconciledRequestSchema,
  "membership-reconciled.response": CompanyAIMembershipReconciledResponseSchema,
  "intake.request": CompanyAIIntakeRequestSchema,
  "intake.response": CompanyAIIntakeResponseSchema,
  "invocation.request": CompanyAIInvocationRequestSchema,
  "invocation.response": CompanyAIInvocationResponseSchema,
  "verified-event.internal": CompanyAIVerifiedEventSchema,
  "context.request": CompanyAIContextRequestSchema,
  "context.response": CompanyAIContextResponseSchema,
  "outbox.body": CompanyAIOutboxBodySchema,
  "publish-check.request": CompanyAIPublishCheckRequestSchema,
  "publish-check.response": CompanyAIPublishCheckResponseSchema,
  "capability.profile": CompanyAICapabilityProfileSchema,
};

describe("atum.company-ai/1", () => {
  it("freezes one visible Chief of Staff and a no-tools answer profile", () => {
    expect(COMPANY_AI_PROFILE).toBe("atum.company-ai/1");
    expect(COMPANY_AI_DISPLAY_NAME).toBe("Chief of Staff");
    expect(COMPANY_AI_CAPABILITY_PROFILE).toBe("company_cited_answer");
    expect(CompanyAICapabilityProfileSchema.parse(fixture("capability-profile.json"))).toEqual({
      profile: "atum.company-ai/1", capabilityProfile: "company_cited_answer", tools: [],
    });
  });

  it("matches every frozen fixture with strict TypeScript schemas", () => {
    for (const entry of contract.fixtures) {
      const schema = schemas[entry.message];
      expect(schema, entry.message).toBeDefined();
      expect(schema!.safeParse(fixture(entry.file.replace("fixtures/", ""))).success, entry.file)
        .toBe(entry.expect === "accept");
    }
  });

  it("keeps the company owner branch disjoint from a personal owner", () => {
    const company = (fixture("assignment-work.response.json") as any).items[0].owner;
    const personal = (fixture("assignment-personal-owner.response.json") as any).items[0].owner;
    const legacyPersonalOwner = z.object({ kind: z.literal("personal"), ownerUserId: z.string() }).strict();
    expect(CompanyAIOwnerSchema.safeParse(company).success).toBe(true);
    expect(legacyPersonalOwner.safeParse(company).success).toBe(false);
    expect(legacyPersonalOwner.safeParse(personal).success).toBe(true);
    expect(CompanyAIOwnerSchema.safeParse(personal).success).toBe(false);
  });

  it("lets intake name only the canonical event and executor", () => {
    const input = fixture("intake.request.json");
    expect(CompanyAIIntakeRequestSchema.parse(input)).toEqual(input);
    for (const key of ["requesterPrincipal", "payer", "companyId", "channelId", "threadRootEventId", "verifiedEvent"]) {
      expect(CompanyAIIntakeRequestSchema.safeParse({ ...(input as object), [key]: "forged" }).success, key).toBe(false);
    }
  });

  it("acknowledges observed membership without accepting a desired roster", () => {
    expect(CompanyAIMembershipReconciledRequestSchema.safeParse(fixture("membership-reconciled.request.json")).success).toBe(true);
    expect(CompanyAIMembershipReconciledRequestSchema.safeParse(fixture("membership-desired-authority.request.json")).success).toBe(false);
  });

  it("keeps channel-target files exact and refuses conversation-target knowledge", () => {
    const valid = {
      v: 2, company_id: "75000000-0000-4000-8000-000000000001",
      audience: { kind: "channel", channel_id: "75000000-0000-4000-8000-000000000010", visibility: "private" },
      file_id: "75000000-0000-4000-8000-000000000030", revision: 1, name: "brief.md",
      content_type: "text/markdown", size: 10, sha256: "a".repeat(64),
    };
    expect(CompanyAIFileRefV2Schema.safeParse(valid).success).toBe(true);
    expect(CompanyAIFileRefV2Schema.safeParse({
      ...valid, audience: { kind: "conversation", conversation_id: "75000000-0000-4000-8000-000000000099" },
    }).success).toBe(false);
  });

  it("withholds non-current context as-of values and keeps sealed outbox destinations derived", () => {
    const context = fixture("context.response.json") as any;
    expect(CompanyAIContextResponseSchema.safeParse(context).success).toBe(true);
    expect(CompanyAIContextResponseSchema.safeParse({
      ...context, coverage: { state: "stale", asOf: context.coverage.asOf, gaps: ["source_stale"] },
    }).success).toBe(false);
    const outbox = fixture("outbox-body.json") as any;
    expect(CompanyAIOutboxBodySchema.safeParse({ ...outbox, roomId: "!forged:atum.example" }).success).toBe(false);
  });

  it("keeps company queue commits disjoint from real agent-home/1.8 Personal and silent delivery", () => {
    const personalSilent = JSON.parse(readFileSync(new URL(
      "fixtures/commit-occurrence-silent.request.json", personalHomeRoot), "utf8"));
    const personalDelivered = JSON.parse(readFileSync(new URL("fixtures/commit.request.json", personalHomeRoot), "utf8"));
    const personalTake = JSON.parse(readFileSync(new URL("fixtures/take.request.json", personalHomeRoot), "utf8"));
    const companyCommit = fixture("agent-commit.request.json");
    expect(AgentCommitRequestSchema.safeParse(personalSilent).success).toBe(true);
    expect(AgentCommitRequestSchema.safeParse(personalDelivered).success).toBe(true);
    expect(CompanyAIAgentRequestSchema.safeParse(personalSilent).success).toBe(false);
    expect(CompanyAIAgentRequestSchema.safeParse(personalDelivered).success).toBe(false);
    expect(CompanyAIAgentRequestSchema.safeParse(personalTake).success).toBe(false);
    expect(CompanyAIAgentRequestSchema.safeParse(companyCommit).success).toBe(true);
    expect(AgentCommitRequestSchema.safeParse(companyCommit).success).toBe(false);
    expect(CompanyAIAgentRequestSchema.safeParse(fixture("agent-commit-silent.request.json")).success).toBe(false);
  });

  it("reports a recoverable stale identity in the same order as the seq list", () => {
    const stale = fixture("agent-take-stale.response.json") as any;
    expect(CompanyAIAgentTakeResponseSchema.parse(stale)).toEqual(stale);
    expect(CompanyAIAgentTakeResponseSchema.safeParse({ ...stale, stale: [41, 42] }).success).toBe(false);
    expect(CompanyAIAgentTakeResponseSchema.safeParse({ ...stale,
      staleItems: [{ ...stale.staleItems[0], state: "unknown" }] }).success).toBe(false);
    expect(CompanyAIAgentTakeResponseSchema.safeParse({ ...stale,
      staleItems: [{ ...stale.staleItems[0], seq: 42 }] }).success).toBe(false);
    expect(CompanyAIAgentTakeResponseSchema.safeParse({ ...stale,
      staleItems: [{ ...stale.staleItems[0], hold: "yes" }] }).success).toBe(false);
  });

  it("recovers a stale taken row by adopting or releasing it, never by guessing", () => {
    const adopt = fixture("agent-recover-adopt.request.json") as any;
    const release = fixture("agent-recover-release.request.json") as any;
    expect(CompanyAIAgentRequestSchema.safeParse(adopt).success).toBe(true);
    expect(CompanyAIAgentRequestSchema.safeParse(release).success).toBe(true);
    expect(CompanyAIAgentRequestSchema.safeParse({ ...adopt, action: "settle" }).success).toBe(false);
    expect(CompanyAIAgentRequestSchema.safeParse({ ...adopt, hold: true }).success).toBe(false);
    expect(CompanyAIAgentResponseSchema.safeParse(fixture("agent-recover-adopt.response.json")).success).toBe(true);
    const settled = fixture("agent-recover-release.response.json") as any;
    expect(CompanyAIAgentResponseSchema.safeParse(settled).success).toBe(true);
    expect(CompanyAIAgentResponseSchema.safeParse({ ...settled, state: "dispatched" }).success).toBe(false);
    expect(CompanyAIAgentResponseSchema.safeParse({ ...settled, releasedMicroProtons: -1 }).success).toBe(false);
  });

  it("freezes task-derived invocation and body-free publication refusals", () => {
    expect(CompanyAIInvocationRequestSchema.safeParse(fixture("invocation-dispatch.request.json")).success).toBe(true);
    expect(CompanyAIInvocationResponseSchema.safeParse(fixture("invocation-dispatched.response.json")).success).toBe(true);
    expect(CompanyAIPublishCheckRequestSchema.safeParse(fixture("publish-check-forged-room.request.json")).success).toBe(false);
    for (const name of ["publish-check-scope-mismatch.response.json", "publish-check-correction-mismatch.response.json"]) {
      const result = CompanyAIPublishCheckResponseSchema.parse(fixture(name));
      expect(result).toMatchObject({ verdict: "withhold", state: "body_free_terminal", retry: "none" });
      expect(result).not.toHaveProperty("roomId");
      expect(result).not.toHaveProperty("text");
    }
  });
});


it("keeps legacy completion compatible and preserves bounded native attempts", () => {
  const body = { schemaVersion: 1, operation: "complete", taskId: "75000000-0000-4000-8000-000000000001",
    invocationId: "75000000-0000-4000-8000-000000000002", outcome: "uncertain", usage: { computeSeconds: 0 } };
  expect(CompanyAIInvocationRequestSchema.parse(body)).toEqual(body);
  for (const nativeAttempt of [0, 1, 100]) {
    expect(CompanyAIInvocationRequestSchema.parse({ ...body, nativeAttempt })).toEqual({ ...body, nativeAttempt });
  }
  for (const nativeAttempt of [null, "1", -1, 101, 0.5]) {
    expect(CompanyAIInvocationRequestSchema.safeParse({ ...body, nativeAttempt }).success).toBe(false);
  }
});
