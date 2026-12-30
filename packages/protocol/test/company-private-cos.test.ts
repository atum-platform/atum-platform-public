import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";
import {
  COMPANY_PRIVATE_COS_CAPABILITY,
  COMPANY_PRIVATE_COS_ASYNC_PROFILE,
  COMPANY_PRIVATE_COS_INTEGRATION_PROFILE,
  COMPANY_PRIVATE_COS_LOCALE_PROFILE,
  COMPANY_PRIVATE_COS_EXECUTION_CAPABILITY,
  COMPANY_PRIVATE_COS_FUNDING_KIND,
  COMPANY_PRIVATE_COS_PROFILE,
  COMPANY_PRIVATE_COS_PURGE_AFTER_DAYS,
  COMPANY_PRIVATE_COS_RETENTION_NOTICE,
  CompanyPrivateCosAdminSpendSchema,
  CompanyPrivateCosAdmissionDeniedSchema,
  CompanyPrivateCosAllowanceReservationSchema,
  CompanyPrivateCosBudgetRequestSchema,
  CompanyPrivateCosBudgetResponseSchema,
  CompanyPrivateCosCapabilitySchema,
  CompanyPrivateCosCapabilityV1Schema,
  CompanyPrivateCosCapabilityV11Schema,
  CompanyPrivateCosCapabilityV12Schema,
  CompanyPrivateCosCapabilityV13Schema,
  CompanyPrivateCosEnsureRequestSchema,
  CompanyPrivateCosEnsureAcceptedSchema,
  CompanyPrivateCosEnsureResponseSchema,
  CompanyPrivateCosExecutorProfileSchema,
  CompanyPrivateCosGreetingRecordSchema,
  CompanyPrivateCosHomeDescriptorSchema,
  CompanyPrivateCosOwnerReceiptSchema,
  CompanyPrivateCosUnfundedStopReceiptSchema,
  CompanyPrivateCosPurgeReceiptSchema,
  CompanyPrivateCosRejoinRecordSchema,
  CompanyPrivateCosRetirementRecordSchema,
  CompanyPrivateCosViewSchema,
  CompanyPrivateCosWorkPageSchema,
} from "../src/company-private-cos.js";

const root = new URL("../../../spec/company-private-cos/v1/", import.meta.url);
const rootV11 = new URL("../../../spec/company-private-cos/v1.1/", import.meta.url);
const rootV12 = new URL("../../../spec/company-private-cos/v1.2/", import.meta.url);
const rootV13 = new URL("../../../spec/company-private-cos/v1.3/", import.meta.url);
const read = (file: string): unknown => JSON.parse(readFileSync(new URL(file, root), "utf8"));
const readV11 = (file: string): unknown => JSON.parse(readFileSync(new URL(file, rootV11), "utf8"));
const readV12 = (file: string): unknown => JSON.parse(readFileSync(new URL(file, rootV12), "utf8"));
const readV13 = (file: string): unknown => JSON.parse(readFileSync(new URL(file, rootV13), "utf8"));
const contract = read("contract.json") as {
  fixtures: Array<{ file: string; message?: string; expect: "accept" | "reject" }>;
};
const contractV11 = readV11("contract.json") as {
  controller_routes: string[];
  private_room_bootstrap: { classification: string; room_type: string;
    marker: { type: string; state_key: string }; policy: Record<string, unknown> };
};

const schemas: Record<string, { safeParse(value: unknown): { success: boolean } }> = {
  "capability.response": CompanyPrivateCosCapabilityV1Schema,
  "view.response": CompanyPrivateCosViewSchema,
  "ensure.request": CompanyPrivateCosEnsureRequestSchema,
  "ensure.response": CompanyPrivateCosEnsureResponseSchema,
  "greeting.record": CompanyPrivateCosGreetingRecordSchema,
  "home.descriptor": CompanyPrivateCosHomeDescriptorSchema,
  "executor.profile": CompanyPrivateCosExecutorProfileSchema,
  "retirement.record": CompanyPrivateCosRetirementRecordSchema,
  "rejoin.record": CompanyPrivateCosRejoinRecordSchema,
  "purge.receipt": CompanyPrivateCosPurgeReceiptSchema,
  "allowance.reservation": CompanyPrivateCosAllowanceReservationSchema,
  "admission.denied": CompanyPrivateCosAdmissionDeniedSchema,
  "owner-receipt.response": CompanyPrivateCosOwnerReceiptSchema,
  "admin-spend.response": CompanyPrivateCosAdminSpendSchema,
};

describe("atum.company-private-cos/1", () => {
  it("freezes the T5 capability and owner decisions", () => {
    expect(COMPANY_PRIVATE_COS_PROFILE).toBe("atum.company-private-cos/1");
    expect(COMPANY_PRIVATE_COS_CAPABILITY).toBe("company.private-cos");
    expect(COMPANY_PRIVATE_COS_EXECUTION_CAPABILITY).toBe("company_private_cos");
    expect(COMPANY_PRIVATE_COS_FUNDING_KIND).toBe("company_wallet");
    expect(COMPANY_PRIVATE_COS_PURGE_AFTER_DAYS).toBe(30);
    expect(COMPANY_PRIVATE_COS_RETENTION_NOTICE).toBe(
      "Your private Chief of Staff is retired when you leave. After the 30-day retention period, its private home and memory are erased automatically, and backup copies are removed as they expire. We record completion only after we verify every copy is gone.");
    expect(CompanyPrivateCosCapabilityV1Schema.parse(read("fixtures/capability.response.json")))
      .toMatchObject({ teamDmPosition: 2, lazyCreation: true, separatePrice: false, userExport: false });
  });

  it("matches every message fixture with the strict TypeScript schemas", () => {
    for (const fixture of contract.fixtures) {
      if (!fixture.message) continue;
      const schema = schemas[fixture.message];
      expect(schema, fixture.message).toBeDefined();
      expect(schema!.safeParse(read(fixture.file)).success, fixture.file)
        .toBe(fixture.expect === "accept");
    }
  });

  it("provisions only on an admitted open or first company visit", () => {
    expect(CompanyPrivateCosViewSchema.parse(read("fixtures/lazy-first-open.uncreated.response.json")))
      .not.toHaveProperty("binding");
    expect(CompanyPrivateCosEnsureRequestSchema.safeParse(read("fixtures/lazy-first-open.ensure.request.json")).success)
      .toBe(true);
    expect(CompanyPrivateCosEnsureRequestSchema.safeParse(read("fixtures/lazy-sidebar-render.ensure.request.json")).success)
      .toBe(false);
    const request = read("fixtures/lazy-first-open.ensure.request.json") as object;
    for (const key of ["memberPrincipal", "payer", "roomId", "homeId", "agentPrincipal", "executorId"]) {
      expect(CompanyPrivateCosEnsureRequestSchema.safeParse({ ...request, [key]: "forged" }).success, key).toBe(false);
    }
  });

  it("publishes the deterministic greeting once", () => {
    expect(CompanyPrivateCosGreetingRecordSchema.safeParse(read("fixtures/greeting-once.record.json")).success).toBe(true);
    expect(CompanyPrivateCosGreetingRecordSchema.safeParse(read("fixtures/greeting-duplicate.record.json")).success).toBe(false);
  });

  it("revokes immediately, never resurrects, and purges private content after 30 days", () => {
    const retired = CompanyPrivateCosRetirementRecordSchema.parse(read("fixtures/member-leave.retired.json"));
    expect(retired).toMatchObject({ access: "denied", sessions: "revoked", schedules: "disabled", restoreOnRejoin: false });
    expect(CompanyPrivateCosRetirementRecordSchema.safeParse(read("fixtures/member-leave-31-days.retired.json")).success)
      .toBe(false);
    expect(CompanyPrivateCosRejoinRecordSchema.safeParse(read("fixtures/rejoin-fresh-incarnation.record.json")).success)
      .toBe(true);
    expect(CompanyPrivateCosRejoinRecordSchema.safeParse(read("fixtures/rejoin-restores-old-incarnation.record.json")).success)
      .toBe(false);
    const purge = CompanyPrivateCosPurgeReceiptSchema.parse(read("fixtures/purge-30-days.receipt.json"));
    expect(purge).toMatchObject({ homeState: "deleted", memoryState: "deleted", userExport: "none", financeReceipts: "retained_separately" });
    expect(CompanyPrivateCosPurgeReceiptSchema.safeParse(read("fixtures/purge-31-days.receipt.json")).success)
      .toBe(false);
  });

  it("admits only the restricted native Hermes company-wallet profile", () => {
    expect(CompanyPrivateCosExecutorProfileSchema.safeParse(read("fixtures/restricted-native-hermes.profile.json")).success)
      .toBe(true);
    expect(CompanyPrivateCosExecutorProfileSchema.safeParse(read("fixtures/restricted-personal-grant.profile.json")).success)
      .toBe(false);
    expect(CompanyPrivateCosAllowanceReservationSchema.safeParse(read("fixtures/allowance-company-wallet.reservation.json")).success)
      .toBe(true);
    expect(CompanyPrivateCosAllowanceReservationSchema.safeParse(read("fixtures/allowance-member-wallet.reservation.json")).success)
      .toBe(false);
  });

  it("fails closed before another member can open the private home", () => {
    const denial = CompanyPrivateCosAdmissionDeniedSchema.parse(read("fixtures/cross-member-isolation.refusal.json"));
    expect(denial).toMatchObject({ decision: "denied", homeOpened: false, modelStarted: false, grantIssued: false });
    expect(CompanyPrivateCosAdmissionDeniedSchema.safeParse(read("fixtures/cross-member-same-owner.refusal.json")).success)
      .toBe(false);
  });

  it("keeps owner receipts separate from content-free admin finance aggregates", () => {
    expect(CompanyPrivateCosOwnerReceiptSchema.safeParse(read("fixtures/owner-run.receipt.json")).success).toBe(true);
    expect(CompanyPrivateCosAdminSpendSchema.safeParse(read("fixtures/admin-spend.aggregate.json")).success).toBe(true);
    expect(CompanyPrivateCosAdminSpendSchema.safeParse(read("fixtures/admin-spend-content-leak.aggregate.json")).success)
      .toBe(false);
  });

  it("freezes the 0.7.78 platform budget and controller work shapes", () => {
    const memberPrincipal = "37700000-0000-4000-8000-000000000001";
    const companyPrincipal = "37700000-0000-4000-8000-000000000002";
    expect(CompanyPrivateCosBudgetRequestSchema.safeParse({ schemaVersion: 1,
      requestId: "37700000-0000-4000-8000-000000000003", memberPrincipal,
      expectedRevision: 1, allowanceMicroProtons: 5_000_000 }).success).toBe(true);
    expect(CompanyPrivateCosBudgetResponseSchema.safeParse({ schemaVersion: 1,
      companyPrincipal, memberPrincipal, allowanceMicroProtons: 5_000_000, revision: 2 }).success).toBe(true);
    expect(CompanyPrivateCosWorkPageSchema.safeParse({ schemaVersion: 1, items: [], purge: [],
      nextCursor: null }).success).toBe(true);
    expect(CompanyPrivateCosWorkPageSchema.safeParse({ schemaVersion: 2, items: [], teardown: [],
      purge: [], nextCursor: null }).success).toBe(true);
    expect(CompanyPrivateCosBudgetRequestSchema.safeParse({ schemaVersion: 1,
      requestId: "37700000-0000-4000-8000-000000000003", memberPrincipal,
      expectedRevision: 1, allowanceMicroProtons: 0 }).success).toBe(false);
  });

  it("versions asynchronous ensure instead of violating frozen v1", () => {
    const pair = { companyPrincipal: "37700000-0000-4000-8000-000000000001",
      memberPrincipal: "37700000-0000-4000-8000-000000000002",
      membershipIncarnation: "37700000-0000-4000-8000-000000000003" };
    const accepted = { schemaVersion: 2, profile: COMPANY_PRIVATE_COS_ASYNC_PROFILE,
      state: "preparing", pair, greetingState: "pending",
      operationId: "37700000-0000-4000-8000-000000000004" };
    expect(CompanyPrivateCosEnsureAcceptedSchema.safeParse(accepted).success).toBe(true);
    expect(CompanyPrivateCosEnsureResponseSchema.safeParse(accepted).success).toBe(false);
  });

  it("advertises negotiated 1.1 support without changing frozen v1", () => {
    const capability = CompanyPrivateCosCapabilityV11Schema.parse(readV11("fixtures/capability.response.json"));
    expect(capability.supportedProfiles).toEqual([
      "atum.company-private-cos/1", "atum.company-private-cos/1.1",
    ]);
    expect(capability.wire).toEqual({ header: "Atum-Company-Wire", value: "1.1" });
    expect(CompanyPrivateCosCapabilitySchema.safeParse(capability).success).toBe(false);
    expect(CompanyPrivateCosCapabilityV1Schema.safeParse(capability).success).toBe(false);
  });

  it("freezes the integrated 1.2 capability and greeting seams", () => {
    const capability = CompanyPrivateCosCapabilityV12Schema.parse(readV12("fixtures/capability.response.json"));
    expect(capability).toMatchObject({ profile: COMPANY_PRIVATE_COS_INTEGRATION_PROFILE,
      roomType: "io.atum.assistant", roomName: "Chief of Staff", roomEncrypted: false,
      greetingVersion: 2 });
    expect(CompanyPrivateCosCapabilitySchema.safeParse(capability).success).toBe(false);
    for (const [claimFile, contentFile, kind] of [
      ["fixtures/greeting.claim.json", "fixtures/greeting.matrix-content.json", "company_board"],
      ["fixtures/greeting.claim.card.json", "fixtures/greeting.matrix-content.card.json", "company_board_card"],
    ] as const) {
      const claim = readV12(claimFile) as Record<string, any>;
      expect(claim.mention.userId).toBe("@member:atum.example");
      expect(claim.agentPill).toMatchObject({ label: "@Chief of Staff",
        href: "https://matrix.to/#/@private-cos:atum.example" });
      expect(claim.link.kind).toBe(kind);
      const content = readV12(contentFile) as Record<string, any>;
      expect(content["m.mentions"].user_ids).toEqual(["@member:atum.example"]);
      expect(content.body).toContain(`${claim.link.title}: ${claim.link.url}`);
      expect(content.formatted_body).toContain("https://matrix.to/#/@private-cos:atum.example");
      expect(content.formatted_body).toContain(`<a href=\"${claim.link.url}\">${claim.link.title}</a>`);
    }
  });

  it("freezes optional locale and recovery semantics in 1.3", () => {
    const capability = CompanyPrivateCosCapabilityV13Schema.parse(readV13("fixtures/capability.response.json"));
    expect(capability).toMatchObject({ profile: COMPANY_PRIVATE_COS_LOCALE_PROFILE, ensureLocale: true });
    expect(CompanyPrivateCosCapabilitySchema.safeParse(capability).success).toBe(true);
    expect(CompanyPrivateCosEnsureRequestSchema.safeParse(readV13("fixtures/ensure-locale.request.json")).success)
      .toBe(true);
    expect(CompanyPrivateCosEnsureRequestSchema.safeParse({
      ...(readV13("fixtures/ensure-locale.request.json") as object), locale: "fr",
    }).success).toBe(false);
    const attempt = readV13("fixtures/room-attempt.json") as Record<string, any>;
    expect(attempt.marker.content.attemptId).toBe(attempt.attemptId);
  });

  it("freezes private room bootstrap onto the hosted room manager", () => {
    expect(contractV11.controller_routes).toContain(
      "POST /api/matrix/v1/cloud/controller/company-private-cos/executors/{executorId}/room-plan");
    expect(contractV11.private_room_bootstrap).toMatchObject({
      classification: "company_private_cos", room_type: "io.atum.assistant",
      marker: { type: "io.atum.company_private_cos", state_key: "" },
      policy: { room_version: "11", preset: "private_chat", direct: true, encrypted: true,
        history_visibility: "joined", join_rule: "invite", guest_access: "forbidden",
        manager_power: 100, participant_power: 0, invite_power: 100, manager_leaves: true,
        power_levels: { users: { manager: 100, member: 0, agent: 0 }, users_default: 0,
          events_default: 0, state_default: 100, invite: 100, kick: 100, ban: 100, redact: 100,
          events: { "m.room.join_rules": 100, "m.room.power_levels": 100,
            "m.room.history_visibility": 100, "m.room.encryption": 100,
            "m.room.guest_access": 100, "m.room.name": 100, "m.room.avatar": 100,
            "m.room.topic": 100, "io.atum.company_private_cos": 100,
            "m.room.server_acl": 100, "m.room.tombstone": 100 } } },
    });
  });

  it("represents queued unfunded Stop without fabricating a reservation", () => {
    const receipt = CompanyPrivateCosUnfundedStopReceiptSchema.parse({
      schemaVersion: 2, profile: "atum.company-private-cos/1.1",
      runId: "37700000-0000-4000-8000-000000000001",
      taskId: "37700000-0000-4000-8000-000000000001",
      pair: { companyPrincipal: "37700000-0000-4000-8000-000000000002",
        memberPrincipal: "37700000-0000-4000-8000-000000000003",
        membershipIncarnation: "37700000-0000-4000-8000-000000000004" },
      executorId: "37700000-0000-4000-8000-000000000005",
      contextEpoch: 1, homeGeneration: 1, authorityEpoch: 1,
      state: "stopped", verifiedEventId: "$queued-unfunded",
      funding: { state: "not_reserved", reservationId: null,
        reservedMicroProtons: 0, settledMicroProtons: 0 },
      homeCommitId: null, outboxTransactionId: null, publishedEventId: null, sourceLinks: [],
    });
    expect(receipt.funding).toEqual({ state: "not_reserved", reservationId: null,
      reservedMicroProtons: 0, settledMicroProtons: 0 });
  });
});
