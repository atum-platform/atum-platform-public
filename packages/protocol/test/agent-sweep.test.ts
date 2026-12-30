import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";
import {
  AGENT_SWEEP_LIMITS,
  AGENT_SWEEP_V11_LIMITS,
  AGENT_SWEEP_PROFILE,
  AGENT_SWEEP_PROFILE_V11,
  AGENT_SWEEP_PROFILE_V2,
  AGENT_SWEEP_SETTING_PROFILE,
  FOLLOWUP_SWEEP_RESULT_PROFILE,
  AgentSweepClaimRequestSchema,
  AgentSweepClaimRequestV11Schema,
  AgentSweepDispatchRequestV11Schema,
  AgentSweepAnyClaimResponseSchema,
  AgentSweepAnyDispatchResponseSchema,
  AgentSweepAnySettlementResponseSchema,
  AgentSweepClaimResponseSchema,
  AgentSweepCloudExecutorRequestSchema,
  AgentSweepDispatchRequestSchema,
  AgentSweepDispatchResponseSchema,
  AgentSweepNativeExecutorEnvelopeSchema,
  AgentSweepNativeClaimEnvelopeV11Schema,
  AgentSweepNativeActiveEnvelopeV11Schema,
  AgentSweepNativeReleaseEnvelopeV11Schema,
  AgentSweepAnyReleaseResponseSchema,
  AgentSweepReleaseRequestV11Schema,
  AgentSweepClaimRequestV2Schema,
  AgentSweepDispatchRequestV2Schema,
  AgentSweepClaimResponseV2Schema,
  AgentSweepDispatchResponseV2Schema,
  AgentSweepSettleRequestV2Schema,
  AgentSweepSettlementResponseV2Schema,
  AgentSweepReleaseRequestV2Schema,
  AgentSweepReleaseResponseV2Schema,
  AgentSweepNativeClaimEnvelopeV2Schema,
  AgentSweepNativeActiveEnvelopeV2Schema,
  AgentSweepNativeReleaseEnvelopeV2Schema,
  AgentSweepSettlementAdmissionCheckV2Schema,
  AgentSweepLegacyProjectionV2Schema,
  migrateLegacySourceWatermarks,
  projectLegacySourceWatermarks,
  AgentSweepSettingSnapshotSchema,
  AgentSweepSettingWriteSchema,
  AgentSweepSettleRequestSchema,
  AgentSweepSettleRequestV11Schema,
  AgentSweepSettlementResponseSchema,
  FollowupSweepResultSchema,
} from "../src/agent-sweep.js";

const root = new URL("../../../spec/agent-sweep/v1/", import.meta.url);
const fixture = (name: string): unknown => JSON.parse(readFileSync(new URL(`fixtures/${name}.json`, root), "utf8"));
const rootV11 = new URL("../../../spec/agent-sweep/v1.1/", import.meta.url);
const fixtureV11 = (name: string): unknown => JSON.parse(readFileSync(new URL(`fixtures/${name}.json`, rootV11), "utf8"));
const rootV2 = new URL("../../../spec/agent-sweep/v2/", import.meta.url);
const fixtureV2 = (name: string): unknown => JSON.parse(readFileSync(new URL(`fixtures/${name}.json`, rootV2), "utf8"));

describe("agent sweep v1 protocol", () => {
  it("freezes the three profiles and small background limits", () => {
    expect(AGENT_SWEEP_PROFILE).toBe("atum.agent-sweep/1");
    expect(AGENT_SWEEP_SETTING_PROFILE).toBe("atum.agent-sweep-setting/1");
    expect(FOLLOWUP_SWEEP_RESULT_PROFILE).toBe("atum.followup-sweep-result/1");
    expect(AGENT_SWEEP_LIMITS).toEqual(expect.objectContaining({
      activeComputeSeconds: 120,
      inputTokens: 8_000,
      outputTokens: 1_000,
      sourceChecksPerLocalDay: 12,
      modelAttemptsPerLocalDay: 8,
      everydayModel: "nguyet-thuc",
    }));
  });

  it("parses owner settings and rejects identity or model injection", () => {
    expect(AgentSweepSettingSnapshotSchema.parse(fixture("setting.snapshot"))).toEqual(fixture("setting.snapshot"));
    expect(AgentSweepSettingWriteSchema.parse(fixture("setting.write"))).toEqual(fixture("setting.write"));
    for (const injected of [
      { ...fixture("setting.write") as object, owner: "11111111-1111-4111-8111-111111111111" },
      { ...fixture("setting.write") as object, model: "expensive" },
      { ...fixture("setting.write") as object, agentPrincipal: "11111111-1111-4111-8111-111111111111" },
    ]) expect(AgentSweepSettingWriteSchema.safeParse(injected).success).toBe(false);
  });

  it("parses claim/defer/claimed and keeps caller scheduling fields closed", () => {
    expect(AgentSweepClaimRequestSchema.parse(fixture("claim.request"))).toEqual(fixture("claim.request"));
    expect(AgentSweepClaimResponseSchema.parse(fixture("claim.claimed"))).toEqual(fixture("claim.claimed"));
    expect(AgentSweepClaimResponseSchema.parse(fixture("claim.defer"))).toEqual(fixture("claim.defer"));
    for (const key of ["prompt", "title", "intervalMs", "roomId", "owner", "agentPrincipal"]) {
      expect(AgentSweepClaimRequestSchema.safeParse({ ...fixture("claim.request") as object, [key]: "injected" }).success).toBe(false);
    }
  });

  it("uses strict tagged cloud and native dispatch authorizations", () => {
    expect(AgentSweepDispatchRequestSchema.parse(fixture("dispatch.request"))).toEqual(fixture("dispatch.request"));
    expect(AgentSweepDispatchResponseSchema.parse(fixture("dispatch.cloud-managed"))).toEqual(fixture("dispatch.cloud-managed"));
    expect(AgentSweepDispatchResponseSchema.parse(fixture("dispatch.cloud-google"))).toEqual(fixture("dispatch.cloud-google"));
    expect(AgentSweepDispatchResponseSchema.parse(fixture("dispatch.native"))).toEqual(fixture("dispatch.native"));
    expect(AgentSweepDispatchResponseSchema.parse(fixture("dispatch.native-google"))).toEqual(fixture("dispatch.native-google"));
    const overBudget = structuredClone(fixture("dispatch.cloud-managed")) as any;
    overBudget.authorization.grant.maxTurnMicroProtons = overBudget.authorization.budget.ceilingMicroProtons + 1;
    expect(AgentSweepDispatchResponseSchema.safeParse(overBudget).success).toBe(false);
  });

  it("enforces honest terminal dispositions and zero-attempt usage", () => {
    for (const name of ["settle.silent", "settle.offer", "settle.none"] as const) {
      expect(AgentSweepSettleRequestSchema.parse(fixture(name))).toEqual(fixture(name));
      expect(AgentSweepCloudExecutorRequestSchema.parse(fixture(name))).toEqual(fixture(name));
    }
    const fakeSilence = { ...(fixture("settle.silent") as object), outcome: "failed" };
    expect(AgentSweepSettleRequestSchema.safeParse(fakeSilence).success).toBe(false);
    const fakeOffer = { ...(fixture("settle.offer") as object), outbox: null };
    expect(AgentSweepSettleRequestSchema.safeParse(fakeOffer).success).toBe(false);
    const noAttemptUsage = structuredClone(fixture("settle.silent")) as any;
    noAttemptUsage.usage.modelAttempts = 0;
    noAttemptUsage.usage.inputTokens = 1;
    expect(AgentSweepSettleRequestSchema.safeParse(noAttemptUsage).success).toBe(false);
  });

  it("parses settlement receipts and classifier results", () => {
    expect(AgentSweepSettlementResponseSchema.parse(fixture("settlement.silent"))).toEqual(fixture("settlement.silent"));
    expect(AgentSweepSettlementResponseSchema.parse(fixture("settlement.offer"))).toEqual(fixture("settlement.offer"));
    expect(FollowupSweepResultSchema.parse(fixture("result.silent"))).toEqual(fixture("result.silent"));
    expect(FollowupSweepResultSchema.parse(fixture("result.offer"))).toEqual(fixture("result.offer"));
    const long = structuredClone(fixture("result.offer")) as any;
    long.text = "x".repeat(501);
    expect(FollowupSweepResultSchema.safeParse(long).success).toBe(false);
  });

  it("binds native signed active work to the occurrence job", () => {
    expect(AgentSweepNativeExecutorEnvelopeSchema.parse(fixture("native.dispatch-envelope")))
      .toEqual(fixture("native.dispatch-envelope"));
    const forged = structuredClone(fixture("native.dispatch-envelope")) as any;
    forged.fence.operation.id = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
    expect(AgentSweepNativeExecutorEnvelopeSchema.safeParse(forged).success).toBe(false);
  });

  it("negotiates v1.1 warm-up identity and budgets without changing frozen v1", () => {
    expect(AGENT_SWEEP_PROFILE_V11).toBe("atum.agent-sweep/1.1");
    expect(AgentSweepClaimRequestV11Schema.parse(fixtureV11("claim.request"))).toEqual(fixtureV11("claim.request"));
    expect(AgentSweepClaimRequestSchema.safeParse(fixtureV11("claim.request")).success).toBe(false);
    expect(AgentSweepAnyClaimResponseSchema.parse(fixtureV11("claim.normal"))).toEqual(fixtureV11("claim.normal"));
    expect(AgentSweepAnyClaimResponseSchema.parse(fixtureV11("claim.warmup"))).toEqual(fixtureV11("claim.warmup"));
    expect(AgentSweepAnyDispatchResponseSchema.parse(fixtureV11("dispatch.warmup")))
      .toEqual(fixtureV11("dispatch.warmup"));
    expect(AgentSweepSettleRequestV11Schema.parse(fixtureV11("settle.warmup-offer")))
      .toEqual(fixtureV11("settle.warmup-offer"));
    expect(AgentSweepAnySettlementResponseSchema.parse(fixtureV11("settlement.warmup-offer")))
      .toEqual(fixtureV11("settlement.warmup-offer"));
    const shortBudget = structuredClone(fixtureV11("dispatch.warmup")) as any;
    shortBudget.authorization.budget.computeSeconds = 120;
    expect(AgentSweepAnyDispatchResponseSchema.safeParse(shortBudget).success).toBe(false);
    expect(AgentSweepAnyClaimResponseSchema.parse(fixture("claim.claimed"))).toEqual(fixture("claim.claimed"));
    expect(AGENT_SWEEP_V11_LIMITS.warmupReleaseLimit).toBe(2);
    expect(AGENT_SWEEP_V11_LIMITS.warmupReleaseBackoffMs).toBe(120_000);
  });

  it("agrees with every v1.1 pack fixture for the complete shape set", () => {
    const schemas = {
      "setting.snapshot": AgentSweepSettingSnapshotSchema,
      "setting.write": AgentSweepSettingWriteSchema,
      "claim": AgentSweepClaimRequestV11Schema,
      "claim.response": AgentSweepAnyClaimResponseSchema,
      "dispatch": AgentSweepDispatchRequestV11Schema,
      "dispatch.response": AgentSweepAnyDispatchResponseSchema,
      "settle": AgentSweepSettleRequestV11Schema,
      "settlement": AgentSweepAnySettlementResponseSchema,
      "release": AgentSweepReleaseRequestV11Schema,
      "release.response": AgentSweepAnyReleaseResponseSchema,
      "classifier.result": FollowupSweepResultSchema,
      "native.claim-envelope": AgentSweepNativeClaimEnvelopeV11Schema,
      "native.active-envelope": AgentSweepNativeActiveEnvelopeV11Schema,
      "native.release-envelope": AgentSweepNativeReleaseEnvelopeV11Schema,
    } as const;
    const contract = JSON.parse(readFileSync(new URL("contract.json", rootV11), "utf8"));
    for (const entry of contract.fixtures as Array<Record<string, string>>) {
      if (entry.machine) continue;
      const schema = schemas[entry.message as keyof typeof schemas];
      const file = entry.file as string;
      expect(schema, file).toBeDefined();
      const body = JSON.parse(readFileSync(new URL(file, rootV11), "utf8"));
      expect(schema.safeParse(body).success, `${file} ${entry.expect}`).toBe(entry.expect === "accept");
    }
  });

  it("models nudge release retry and retirement without a settlement", () => {
    expect(AgentSweepReleaseRequestV11Schema.parse(fixtureV11("release.request")))
      .toEqual(fixtureV11("release.request"));
    expect(AgentSweepAnyReleaseResponseSchema.parse(fixtureV11("release.released")))
      .toEqual(fixtureV11("release.released"));
    expect(AgentSweepAnyReleaseResponseSchema.parse(fixtureV11("release.retired")))
      .toEqual(fixtureV11("release.retired"));
    expect(AgentSweepNativeReleaseEnvelopeV11Schema.parse(fixtureV11("native.release-envelope")))
      .toEqual(fixtureV11("native.release-envelope"));
    const overBound = structuredClone(fixtureV11("release.released")) as any;
    overBound.releaseCount = 3;
    expect(AgentSweepAnyReleaseResponseSchema.safeParse(overBound).success).toBe(false);
    const publishedRetirement = structuredClone(fixtureV11("release.retired")) as any;
    publishedRetirement.publication = { state: "admitted", outboxId: (fixtureV11("release.retired") as any).receiptId };
    expect(AgentSweepAnyReleaseResponseSchema.safeParse(publishedRetirement).success).toBe(false);
    const normalRelease = { ...(fixtureV11("release.request") as object), occurrenceKind: "followup_sweep" };
    expect(AgentSweepReleaseRequestV11Schema.safeParse(normalRelease).success).toBe(false);
    const unmeteredUsage = structuredClone(fixtureV11("release.request")) as any;
    unmeteredUsage.usage.modelAttempts = 0;
    expect(AgentSweepReleaseRequestV11Schema.safeParse(unmeteredUsage).success).toBe(false);
  });

  it("negotiates v2 without widening the frozen legacy watermark shape", () => {
    expect(AGENT_SWEEP_PROFILE_V2).toBe("atum.agent-sweep/2");
    expect(AgentSweepClaimRequestV2Schema.parse(fixtureV2("claim.request"))).toEqual(fixtureV2("claim.request"));
    expect(AgentSweepClaimRequestSchema.safeParse(fixtureV2("claim.request")).success).toBe(false);
    expect(AgentSweepClaimRequestV11Schema.safeParse(fixtureV2("claim.request")).success).toBe(false);
    expect(AgentSweepAnyClaimResponseSchema.parse(fixtureV2("claim.normal"))).toEqual(fixtureV2("claim.normal"));
    const projection = AgentSweepLegacyProjectionV2Schema.parse(fixtureV2("legacy.projection"));
    expect(Object.keys(projection.legacySourceWatermarks)).toEqual([
      "googleMail", "googleCalendar", "atumChats", "conversation", "memory",
    ]);
    expect(projection.legacySourceWatermarks).toEqual(projectLegacySourceWatermarks(projection.sourceCursors));
    expect(projection.legacySourceWatermarks).not.toHaveProperty("googleDrive");
    expect(projection.legacySourceWatermarks).not.toHaveProperty("app:550e8400-e29b-41d4-a716-446655440000:chat");
  });

  it("agrees with every v2 pack fixture for the complete negotiated shape set", () => {
    const schemas = {
      "setting.snapshot": AgentSweepSettingSnapshotSchema,
      "setting.write": AgentSweepSettingWriteSchema,
      claim: AgentSweepClaimRequestV2Schema,
      "claim.response": AgentSweepClaimResponseV2Schema,
      dispatch: AgentSweepDispatchRequestV2Schema,
      "dispatch.response": AgentSweepDispatchResponseV2Schema,
      settle: AgentSweepSettleRequestV2Schema,
      settlement: AgentSweepSettlementResponseV2Schema,
      release: AgentSweepReleaseRequestV2Schema,
      "release.response": AgentSweepReleaseResponseV2Schema,
      "classifier.result": FollowupSweepResultSchema,
      "native.claim-envelope": AgentSweepNativeClaimEnvelopeV2Schema,
      "native.active-envelope": AgentSweepNativeActiveEnvelopeV2Schema,
      "native.release-envelope": AgentSweepNativeReleaseEnvelopeV2Schema,
      "settlement.admission-check": AgentSweepSettlementAdmissionCheckV2Schema,
      "legacy.projection": AgentSweepLegacyProjectionV2Schema,
    } as const;
    const contract = JSON.parse(readFileSync(new URL("contract.json", rootV2), "utf8"));
    for (const entry of contract.fixtures as Array<Record<string, string>>) {
      if (entry.machine) continue;
      const schema = schemas[entry.message as keyof typeof schemas];
      const body = JSON.parse(readFileSync(new URL(entry.file!, rootV2), "utf8"));
      expect(schema, entry.file).toBeDefined();
      expect(schema.safeParse(body).success, `${entry.file} ${entry.expect}`).toBe(entry.expect === "accept");
    }
  });

  it("round-trips an unknown admitted source through settle, replay and the next claim", () => {
    const check = AgentSweepSettlementAdmissionCheckV2Schema.parse(fixtureV2("settlement.admission-check"));
    const next = AgentSweepClaimResponseV2Schema.parse(fixtureV2("claim.next-after-settlement"));
    expect(check.profile).toBe(AGENT_SWEEP_PROFILE_V2);
    expect(check.settlement.scan.cursorDeltas["app:550e8400-e29b-41d4-a716-446655440000:chat"])
      .toBe("opaque:room:event_01");
    expect(next).toMatchObject({
      decision: "claimed",
      sourceCursors: {
        "app:550e8400-e29b-41d4-a716-446655440000:chat": "opaque:room:event_01",
      },
    });
    expect(AgentSweepSettlementAdmissionCheckV2Schema.parse(JSON.parse(JSON.stringify(check)))).toEqual(check);
  });

  it("migrates non-null legacy bytes and treats legacy nulls as absent cursors", () => {
    const projection = AgentSweepLegacyProjectionV2Schema.parse(fixtureV2("legacy.projection"));
    const migrated = migrateLegacySourceWatermarks(projection.legacySourceWatermarks);
    expect(migrated).toEqual({
      google_mail: "legacy:mail",
      google_calendar: "legacy:mixed-calendar-drive",
      atum_chats: "legacy:chats",
      conversation: "legacy:conversation",
    });
    expect(migrated).not.toHaveProperty("memory");
    expect(migrated).not.toHaveProperty("google_drive");
  });
});
