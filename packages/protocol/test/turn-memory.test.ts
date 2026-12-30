import { describe, expect, it } from "vitest";

import {
  HostMemoryDecisionSchema,
  ProviderMemoryEnvelopeSchema,
  TurnMemoryRequestSchema,
  TurnMemoryV2RequestSchema,
  canonicalJson,
  parseCanonicalFrame,
} from "../src/index.js";
import { parseTurnMemoryRequest, parseTurnMemoryV2Request } from "../src/adapter.js";

const turnId = "34125847-7f5e-4052-a848-ce40cc43abdd";
const contextId = "6de16989-10d8-4d16-94bf-421f2e640553";
const entryId = "23ecef00-3d3b-41ef-9e44-802dca41dc14";
const entry = {
  entry_id: entryId,
  content: "I have a cardiology appointment next Tuesday.",
  category: "health",
  sensitivity: "sensitive",
  source: { specialist: "moon", kind: "user_stated", date: "2026-08-09" },
  grant_version: 3,
} as const;
const supplied = { state: "supplied", context_id: contextId, entries: [entry] } as const;
const notSupplied = { state: "not_supplied", context_id: contextId, entries: [] } as const;
const request = {
  profile: "atum.turn-memory/1",
  turn_id: turnId,
  conversation_id: "f98e05c5-d0f1-476b-82c2-99199cafbb45",
  subject: {
    subject_id: "ps_andy_01J4M2X7Q9",
    installation_id: "a9fca0df-8f12-4a14-a82a-e68bfdd7e701",
    locale: "vi-VN",
    display_name: "Minh",
  },
  message: { text: "Help me prepare.", attachments: [] },
  context: {
    channel: "atum",
    client: "web",
    capabilities: { version: 1, enabled: [] },
    memory: supplied,
    handoff: null,
  },
} as const;

describe("turn-memory", () => {
  it("accepts the additive pairwise Turn profile without changing protocol v0", () => {
    expect(TurnMemoryRequestSchema.parse(request).subject.subject_id).toBe("ps_andy_01J4M2X7Q9");
    expect(TurnMemoryRequestSchema.safeParse({ ...request, subject: { ...request.subject, subject_id: turnId } }).success).toBe(false);
    expect(TurnMemoryRequestSchema.safeParse({ ...request, user: { id: turnId } }).success).toBe(false);
  });

  it("allows only the four declared canary categories and requires sensitive health/concern", () => {
    expect(ProviderMemoryEnvelopeSchema.safeParse(supplied).success).toBe(true);
    expect(ProviderMemoryEnvelopeSchema.safeParse({ ...supplied, entries: [{ ...entry, category: "career" }] }).success).toBe(false);
    expect(ProviderMemoryEnvelopeSchema.safeParse({ ...supplied, entries: [{ ...entry, sensitivity: "normal" }] }).success).toBe(false);
    expect(ProviderMemoryEnvelopeSchema.safeParse({ ...supplied, entries: [{ ...entry, category: "concern" }] }).success).toBe(true);
  });

  it("makes not_supplied one strict empty provider shape", () => {
    expect(canonicalJson(ProviderMemoryEnvelopeSchema.parse(notSupplied))).toBe(canonicalJson(notSupplied));
    expect(ProviderMemoryEnvelopeSchema.safeParse({ ...notSupplied, reason: "revoked" }).success).toBe(false);
    expect(ProviderMemoryEnvelopeSchema.safeParse({ ...notSupplied, entries: [entry] }).success).toBe(false);
  });

  it("bounds supplied memory at eight unique entries and 16 KiB of canonical entry bytes", () => {
    expect(ProviderMemoryEnvelopeSchema.safeParse({ ...supplied, entries: Array(8).fill(entry) }).success).toBe(false);
    const distinct = Array.from({ length: 8 }, (_, index) => ({
      ...entry,
      entry_id: `00000000-0000-4000-8000-${String(index).padStart(12, "0")}`,
    }));
    expect(ProviderMemoryEnvelopeSchema.safeParse({ ...supplied, entries: distinct }).success).toBe(true);
    expect(ProviderMemoryEnvelopeSchema.safeParse({
      ...supplied,
      entries: distinct.map((value) => ({ ...value, content: "x".repeat(2_000) })),
    }).success).toBe(false);
  });

  it("keeps host-only outcome truth strict, aligned, and separate from provider bytes", () => {
    const decision = {
      turn_id: turnId,
      app_id: "6f0904bc-d934-4b4a-950f-68b115227c78",
      outcome: "supplied",
      attempted: true,
      selected_entry_ids: [entryId],
      grant_versions: [3],
      recorded_at: "2026-08-09T10:00:00Z",
    } as const;
    expect(HostMemoryDecisionSchema.safeParse(decision).success).toBe(true);
    expect(HostMemoryDecisionSchema.safeParse({ ...decision, grant_versions: [] }).success).toBe(false);
    expect(HostMemoryDecisionSchema.safeParse({ ...decision, recorded_at: "2026-08-09" }).success).toBe(false);
    expect(ProviderMemoryEnvelopeSchema.safeParse({ ...notSupplied, outcome: "revoked" }).success).toBe(false);
  });

  it("rejects a partial or noncanonical frame atomically instead of treating it as empty", () => {
    const bytes = canonicalJson(request);
    expect(TurnMemoryRequestSchema.safeParse(parseCanonicalFrame(bytes)).success).toBe(true);
    expect(() => parseCanonicalFrame(bytes.slice(0, -1))).toThrow();
    expect(() => parseCanonicalFrame(`${bytes} `)).toThrow(/canonical/u);
  });

  it("gives adapters a typed parser without changing the protocol-v0 parser", async () => {
    const valid = await parseTurnMemoryRequest(new Request("https://andy.example/api/atum/turn", {
      method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify(request),
    }));
    expect(valid.success).toBe(true);
    const skewed = await parseTurnMemoryRequest(new Request("https://andy.example/api/atum/turn", {
      method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify({ ...request, profile: "atum.turn-memory/0" }),
    }));
    expect(skewed.success).toBe(false);
    if (!skewed.success) expect(skewed.error.error).toBe("invalid_turn_memory");
  });

  it("requires exactly the authority-specific v2 subject fields", () => {
    const guest = {
      ...request,
      profile: "atum.turn-memory/2",
      subject: { ...request.subject, authority: "guest" },
    } as const;
    const linked = {
      ...guest,
      subject: { ...request.subject, authority: "linked", link_epoch: 7 },
    } as const;
    expect(TurnMemoryV2RequestSchema.safeParse(guest).success).toBe(true);
    expect(TurnMemoryV2RequestSchema.safeParse(linked).success).toBe(true);
    expect(TurnMemoryV2RequestSchema.safeParse({
      ...guest,
      subject: { ...guest.subject, link_epoch: 1 },
    }).success).toBe(false);
    expect(TurnMemoryV2RequestSchema.safeParse({
      ...linked,
      subject: { ...request.subject, authority: "linked" },
    }).success).toBe(false);
    expect(TurnMemoryV2RequestSchema.safeParse({
      ...linked,
      subject: { ...linked.subject, link_epoch: 0 },
    }).success).toBe(false);
    expect(TurnMemoryRequestSchema.safeParse(guest).success).toBe(false);
  });

  it("parses v2 independently and keeps the v1 parser closed", async () => {
    const guest = {
      ...request,
      profile: "atum.turn-memory/2",
      subject: { ...request.subject, authority: "guest" },
    } as const;
    const v2 = await parseTurnMemoryV2Request(new Request("https://skinexa.example/api/atum/turn", {
      method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify(guest),
    }));
    expect(v2.success).toBe(true);
    const v1 = await parseTurnMemoryRequest(new Request("https://skinexa.example/api/atum/turn", {
      method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify(guest),
    }));
    expect(v1.success).toBe(false);
  });
});
