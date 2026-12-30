import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";

import {
  MANAGED_RECALL_LIMITS,
  MANAGED_RECALL_V2_PROFILE,
  ManagedRecallControlAdvanceSchema,
  ManagedRecallControlCommandSchema,
  ManagedRecallEmbeddingPolicySchema,
  ManagedRecallForgetCommandSchema,
  ManagedRecallInvalidationEventSchema,
  ManagedRecallPurgeReceiptSchema,
  ManagedRecallRequestSchema,
  ManagedRecallResponseSchema,
  ManagedRecallRunBindingSchema,
  ManagedRecallTerminalEraseCommandSchema,
  ManagedRecallV2RequestSchema,
  ManagedRecallV2ResponseSchema,
  ManagedRecallV2ToolArgsSchema,
  parseManagedRecallInvalidation,
  parseManagedRecallPurgeTransition,
  parseManagedRecallResponse,
  parseManagedRecallV2Response,
} from "../src/managed-recall.js";

const REQUEST_ID = "71000000-0000-4000-8000-000000000001";
const AGENT = "71000000-0000-4000-8000-000000000002";
const EVIDENCE = "71000000-0000-4000-8000-000000000003";
const request = {
  requestId: REQUEST_ID,
  audience: { class: "private_owner" as const },
  agentPrincipal: AGENT,
  query: "Cuộc họp tháng Mười diễn ra khi nào?",
  limits: { maxItems: 5, maxContentBytes: 1_536 },
};
const item = {
  evidenceId: EVIDENCE,
  source: { kind: "human_group" as const, id: "!launch:atumplatform.com" },
  object: { kind: "message" as const, id: "$event", revision: 1 },
  author: { kind: "human" as const, id: "@linh:atumplatform.com" },
  eventTime: 1_790_578_800_000,
  observedTime: 1_790_578_800_700,
  policyEpoch: 1,
  scope: { kind: "private" as const },
  epistemic: "unknown" as const,
  derivation: { parents: [], sourceRefs: [] },
  digest: "a".repeat(64),
  citation: { kind: "matrix_event" as const, roomId: "!launch:atumplatform.com", eventId: "$event" },
  content: "Lịch ra mắt là ngày 20 tháng Mười.",
  untrustedInput: true as const,
};
const response = {
  requestId: REQUEST_ID,
  audience: request.audience,
  status: "ok" as const,
  items: [item],
  coverage: [],
  contentBytes: Buffer.byteLength(item.content, "utf8"),
};
const awarenessFixtures = new URL("../../../spec/awareness/v1/fixtures/", import.meta.url);
const loadAwareness = (file: string) => JSON.parse(readFileSync(new URL(file, awarenessFixtures), "utf8"));
const awarenessV2Fixtures = new URL("../../../spec/awareness/v2/fixtures/", import.meta.url);
const loadAwarenessV2 = (file: string) => JSON.parse(readFileSync(new URL(file, awarenessV2Fixtures), "utf8"));

describe("managed recall Shell contract", () => {
  it("accepts only the two owner-private audiences and the frozen 5 item / 1.5 KiB bounds", () => {
    expect(ManagedRecallRequestSchema.parse(request)).toEqual(request);
    expect(ManagedRecallRequestSchema.parse({ ...request, audience: { class: "background_private" } }).audience.class)
      .toBe("background_private");
    expect(MANAGED_RECALL_LIMITS).toEqual({ maxItems: 5, maxContentBytes: 1_536, maxQueryChars: 2_048, totalBudgetMs: 800 });
    for (const value of [
      { ...request, audience: { class: "shared_room", roomId: "!launch:atumplatform.com" } },
      { ...request, audience: { class: "unknown" } },
      { ...request, limits: { ...request.limits, maxItems: 6 } },
      { ...request, limits: { ...request.limits, maxContentBytes: 1_537 } },
    ]) expect(ManagedRecallRequestSchema.safeParse(value).success).toBe(false);
  });

  it("has no account selector and rejects forged authority fields at every nesting level", () => {
    for (const forged of [
      { ...request, accountId: "71000000-0000-4000-8000-000000000099" },
      { ...request, owner: "71000000-0000-4000-8000-000000000099" },
      { ...request, audience: { ...request.audience, account: "other" } },
      { ...request, limits: { ...request.limits, databaseUrl: "postgres://forged" } },
    ]) expect(ManagedRecallRequestSchema.safeParse(forged).success).toBe(false);
  });

  it("keeps cited evidence intact and verifies request identity, audience, limits, and UTF-8 bytes", () => {
    expect(parseManagedRecallResponse(response, request)).toEqual(response);
    expect(ManagedRecallResponseSchema.safeParse({ ...response, contentBytes: response.contentBytes - 1 }).success).toBe(false);
    expect(() => parseManagedRecallResponse({ ...response, requestId: "71000000-0000-4000-8000-000000000099" }, request)).toThrow();
    expect(() => parseManagedRecallResponse({ ...response, audience: { class: "background_private" } }, request)).toThrow();
    expect(() => parseManagedRecallResponse({ ...response, items: Array(6).fill(item), contentBytes: response.contentBytes * 6 }, request)).toThrow();
  });

  it("accepts the existing cited awareness response under the tighter transport limits", () => {
    const frozenRequest = { ...loadAwareness("retrieval-private-request.json"),
      limits: { maxItems: 5, maxContentBytes: 1_536 } };
    const frozenResponse = loadAwareness("retrieval-private-response.json");
    const parsedRequest = ManagedRecallRequestSchema.parse(frozenRequest);
    expect(parseManagedRecallResponse(frozenResponse, parsedRequest)).toEqual(frozenResponse);
  });

  it("accepts a closed unavailable result and refuses content hidden inside one", () => {
    const unavailable = { requestId: REQUEST_ID, audience: request.audience, status: "unavailable" as const,
      items: [], coverage: [], contentBytes: 0, errors: ["timeout" as const] };
    expect(parseManagedRecallResponse(unavailable, request)).toEqual(unavailable);
    expect(ManagedRecallResponseSchema.safeParse({ ...unavailable, items: [item] }).success).toBe(false);
  });
});

describe("managed recall awareness v2 authority contract", () => {
  it("keeps every v1 managed-recall fixture compatible and preserves citations", () => {
    const frozenRequest = { ...loadAwareness("retrieval-private-request.json"),
      limits: { maxItems: 5, maxContentBytes: 1_536 } };
    const frozenResponse = loadAwareness("retrieval-private-response.json");
    expect(parseManagedRecallResponse(frozenResponse, ManagedRecallRequestSchema.parse(frozenRequest)))
      .toEqual(frozenResponse);
    expect(loadAwarenessV2("legacy-retrieval.response.json")).toEqual(frozenResponse);
    expect(loadAwarenessV2("legacy-envelope.managed.json"))
      .toEqual(loadAwareness("envelope-human-group-message.managed.json"));

    const v2Response = ManagedRecallV2ResponseSchema.parse(loadAwarenessV2("retrieval.response-v2.json"));
    expect(v2Response.status).toBe("ok");
    if (v2Response.status === "ok") {
      expect(v2Response.items[0]?.citation).toEqual(frozenResponse.items[0].citation);
    }
  });

  it("binds personal/company runs and rejects forged audience or account identity", () => {
    expect(ManagedRecallRunBindingSchema.parse(loadAwarenessV2("run-binding.personal.json")).owner.kind)
      .toBe("personal");
    expect(ManagedRecallRunBindingSchema.parse(loadAwarenessV2("run-binding.company.json")).owner.kind)
      .toBe("company");
    expect(ManagedRecallRunBindingSchema.safeParse(loadAwarenessV2("run-binding-forged-audience.json")).success)
      .toBe(false);
    expect(ManagedRecallRunBindingSchema.safeParse(loadAwarenessV2("run-binding-forged-account.json")).success)
      .toBe(false);
    expect(ManagedRecallV2ToolArgsSchema.safeParse(loadAwarenessV2("recall-tool-args-forged-binding.json")).success)
      .toBe(false);
  });

  it("enforces strict revision advance, monotonic generations, and terminal Forgotten", () => {
    expect(ManagedRecallControlAdvanceSchema.parse(loadAwarenessV2("control.advance.json")).current.state)
      .toBe("off");
    expect(ManagedRecallControlAdvanceSchema.safeParse(loadAwarenessV2("control.advance-revision-regression.json")).success)
      .toBe(false);
    expect(ManagedRecallControlAdvanceSchema.safeParse(loadAwarenessV2("control.advance-policy-regression.json")).success)
      .toBe(false);

    const advance = loadAwarenessV2("control.advance.json");
    expect(ManagedRecallControlAdvanceSchema.safeParse({
      ...advance,
      previous: { ...advance.previous, state: "forgotten" },
      current: { ...advance.current, state: "on" },
    }).success).toBe(false);
  });

  it("freezes Off, scoped Forget, and terminal erase as distinct commands", () => {
    expect(ManagedRecallControlCommandSchema.parse(loadAwarenessV2("control.command-off.json")).action).toBe("off");
    expect(ManagedRecallForgetCommandSchema.parse(loadAwarenessV2("forget.command-fact.json")).target.kind).toBe("fact");
    expect(ManagedRecallTerminalEraseCommandSchema.parse(loadAwarenessV2("terminal-erase.command.json")).confirmation)
      .toBe("terminal");
    expect(ManagedRecallControlCommandSchema.safeParse(loadAwarenessV2("terminal-erase.command.json")).success).toBe(false);
    expect(ManagedRecallForgetCommandSchema.safeParse(loadAwarenessV2("terminal-erase.command.json")).success).toBe(false);
  });

  it("round-trips the bound v2 request/response and rejects company-lineage collapse", () => {
    const request = ManagedRecallV2RequestSchema.parse(loadAwarenessV2("retrieval.request-v2.json"));
    expect(request.binding.capabilityVersion).toBe(MANAGED_RECALL_V2_PROFILE);
    const personalFixture = loadAwarenessV2("retrieval.response-v2.json");
    expect(parseManagedRecallV2Response(personalFixture, request).status).toBe("ok");
    expect(() => parseManagedRecallV2Response({
      ...personalFixture,
      items: personalFixture.items.map((entry: typeof item & { lineage: { ownerPrincipal: string } }) => ({
        ...entry,
        lineage: { ...entry.lineage, ownerPrincipal: "81000000-0000-4000-8000-000000000099" },
      })),
    }, request)).toThrow();

    const companyBinding = loadAwarenessV2("run-binding.company.json");
    const companyRequest = ManagedRecallV2RequestSchema.parse({ ...request, binding: companyBinding });
    const personalResponse = { ...loadAwarenessV2("retrieval.response-v2.json"), runId: companyBinding.runId };
    expect(() => parseManagedRecallV2Response(personalResponse, companyRequest)).toThrow();

    const companyLineage = {
      kind: "company",
      companyId: companyBinding.owner.companyId,
      sourcePolicyGeneration: 9,
      membershipGeneration: 7,
      sourceAudience: { kind: "company_channel", channelId: companyBinding.audience.channelId },
    };
    const companyResponse = {
      ...personalResponse,
      items: personalResponse.items.map((entry: typeof item & { lineage: unknown }) => ({ ...entry, lineage: companyLineage })),
    };
    expect(parseManagedRecallV2Response(companyResponse, companyRequest).status).toBe("ok");
  });

  it("accepts only owner-bound, monotonic invalidations", () => {
    const binding = ManagedRecallRunBindingSchema.parse(loadAwarenessV2("run-binding.personal.json"));
    const event = loadAwarenessV2("invalidation.event.json");
    expect(ManagedRecallInvalidationEventSchema.parse(event).cause).toBe("fact_forget");
    expect(parseManagedRecallInvalidation(event, binding).eventId).toBe(event.eventId);
    expect(() => parseManagedRecallInvalidation({
      ...event,
      owner: { kind: "personal", ownerPrincipal: "81000000-0000-4000-8000-000000000099" },
    }, binding)).toThrow();
    expect(() => parseManagedRecallInvalidation({ ...event, control: binding.control }, binding)).toThrow();
    expect(ManagedRecallInvalidationEventSchema.safeParse({ ...event, cause: "off" }).success).toBe(false);
    expect(ManagedRecallInvalidationEventSchema.safeParse({
      ...event,
      cause: "terminal_erase",
      control: { ...event.control, state: "off" },
    }).success).toBe(false);
    expect(() => parseManagedRecallInvalidation({
      ...event,
      control: { ...event.control, keyGeneration: binding.control.keyGeneration - 1 },
    }, binding)).toThrow();
  });

  it("enforces the purge receipt state machine and never equates logical suppression with physical completion", () => {
    const recorded = ManagedRecallPurgeReceiptSchema.parse(loadAwarenessV2("purge.receipt-recorded.json"));
    const complete = ManagedRecallPurgeReceiptSchema.parse(loadAwarenessV2("purge.receipt-complete.json"));
    expect(recorded).toMatchObject({ state: "recorded", recallBlocked: true, physicalPurge: "not_proven", complete: false });
    expect(complete).toMatchObject({ state: "complete", physicalPurge: "verified", complete: true });
    expect(ManagedRecallPurgeReceiptSchema.safeParse(loadAwarenessV2("purge.receipt-false-complete.json")).success)
      .toBe(false);
    expect(ManagedRecallPurgeReceiptSchema.safeParse(loadAwarenessV2("purge.receipt-late.json")).success)
      .toBe(false);

    const activePending = ManagedRecallPurgeReceiptSchema.parse({
      ...recorded,
      state: "active_purge_pending",
      updatedAt: recorded.updatedAt + 1,
    });
    const activePurged = ManagedRecallPurgeReceiptSchema.parse({
      ...recorded,
      state: "active_purged",
      activeStorage: "purged",
      updatedAt: recorded.updatedAt + 2,
    });
    expect(parseManagedRecallPurgeTransition(recorded, activePending).state).toBe("active_purge_pending");
    expect(parseManagedRecallPurgeTransition(activePending, activePurged).state).toBe("active_purged");
    expect(() => parseManagedRecallPurgeTransition(activePurged, recorded)).toThrow();
    expect(() => parseManagedRecallPurgeTransition(recorded, complete)).toThrow();
  });

  it("makes metered semantic embeddings explicit and keeps keyword as the non-billable fallback", () => {
    expect(ManagedRecallEmbeddingPolicySchema.parse(loadAwarenessV2("embedding-policy.keyword.json")))
      .toEqual({ mode: "keyword", billable: false, fallback: "keyword" });
    expect(ManagedRecallEmbeddingPolicySchema.parse(loadAwarenessV2("embedding-policy.metered.json")))
      .toMatchObject({
        mode: "metered",
        billable: true,
        meterContract: "atum.brain-embedding-meter/2",
        providerRoute: "openrouter:baai/bge-m3",
        dimensions: 1_024,
        payerClass: "account",
        fallback: "keyword",
      });
  });
});
