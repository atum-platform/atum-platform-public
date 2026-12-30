import { readFileSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { describe, expect, it } from "vitest";
import {
  CONTACTS_LIMITS,
  CONTACTS_PROFILE,
  ContactConflictResponseSchema,
  ContactErrorResponseSchema,
  ContactFactEntrySchema,
  ContactFactsControllerRequestSchema,
  ContactFactsResponseSchema,
  ContactLimitReachedResponseSchema,
  ContactReadResponseSchema,
  ContactRemoveRequestSchema,
  ContactRemoveResponseSchema,
  ContactSaveRequestSchema,
  ContactSaveResponseSchema,
  ContactUpdateRequestSchema,
  ContactUpdateResponseSchema,
  ContactsListResponseSchema,
  HostContactsSourceSchema,
  isCanonicalContactText,
  sanitizeContactText,
} from "../src/contacts.js";
import {
  CompanyAIChannelRosterV2AbsentSchema,
  CompanyAIChannelRosterV2Schema,
} from "../src/company-ai.js";

const packRoot = path.resolve(
  path.dirname(fileURLToPath(import.meta.url)),
  "../../../spec/contacts/v1",
);

const contract = JSON.parse(readFileSync(path.join(packRoot, "contract.json"), "utf8")) as {
  contract_id: string;
  version: number;
  fixtures: Array<{ file: string; message: string; expect: "accept" | "reject"; violation?: string }>;
};

const schemas = {
  "contacts.list.response": ContactsListResponseSchema,
  "contacts.read.response": ContactReadResponseSchema,
  "contacts.save.request": ContactSaveRequestSchema,
  "contacts.save.response": ContactSaveResponseSchema,
  "contacts.update.request": ContactUpdateRequestSchema,
  "contacts.update.response": ContactUpdateResponseSchema,
  "contacts.remove.request": ContactRemoveRequestSchema,
  "contacts.remove.response": ContactRemoveResponseSchema,
  "contacts.conflict.response": ContactConflictResponseSchema,
  "contacts.limit_reached.response": ContactLimitReachedResponseSchema,
  "contacts.error.response": ContactErrorResponseSchema,
} as const;

describe("atum.contacts/1 protocol schemas and frozen fixtures", () => {
  it("matches the frozen pack identity and produces the exact accept/reject verdict on EVERY fixture", () => {
    expect(`${contract.contract_id}/${contract.version}`).toBe(CONTACTS_PROFILE);
    expect(contract.fixtures.length).toBe(34);

    for (const fixture of contract.fixtures) {
      const schema = schemas[fixture.message as keyof typeof schemas];
      expect(schema, `missing schema for ${fixture.message}`).toBeDefined();
      const body = JSON.parse(readFileSync(path.join(packRoot, fixture.file), "utf8"));
      const parsed = schema.safeParse(body);
      if (fixture.expect === "accept") {
        expect(parsed.success, `expected accept for ${fixture.file}`).toBe(true);
      } else {
        expect(parsed.success, `expected reject for ${fixture.file}`).toBe(false);
      }
    }
  });

  it("aligns canonical wire validation 1:1 on whitespace, NFC, and Unicode scalar-value bounds", () => {
    // Canonical accepted values: NFC composed Vietnamese, single-spaced, 61 emojis (61 <= 120 code points).
    expect(isCanonicalContactText("B\u00ecnh Nguy\u1ec5n", "alias")).toBe(true);
    expect(isCanonicalContactText("\u{1F600}".repeat(61), "alias")).toBe(true);
    expect(isCanonicalContactText("\u{1F600}".repeat(120), "alias")).toBe(true);
    expect(isCanonicalContactText("Line 1\n\nLine 2", "note")).toBe(true);
    expect(isCanonicalContactText("\u{1F600}".repeat(1000), "note")).toBe(true);

    // Rejected wire values: whitespace-only, untrimmed, double spaces, NFD decomposed, >120 code points, controls, bidi.
    expect(isCanonicalContactText("   ", "alias")).toBe(false);
    expect(isCanonicalContactText(" B\u00ecnh ", "alias")).toBe(false);
    expect(isCanonicalContactText("B\u00ecnh  Nguy\u1ec5n", "alias")).toBe(false);
    expect(isCanonicalContactText("Bi\u0300nh", "alias")).toBe(false);
    expect(isCanonicalContactText("\u{1F600}".repeat(121), "alias")).toBe(false);
    expect(isCanonicalContactText("a".repeat(CONTACTS_LIMITS.relationshipMaxCodePoints + 1), "relationship")).toBe(false);
    expect(isCanonicalContactText("a".repeat(CONTACTS_LIMITS.noteMaxCodePoints + 1), "note")).toBe(false);
    expect(isCanonicalContactText("Binh\nNext", "alias")).toBe(false);
    expect(isCanonicalContactText("friend\twork", "relationship")).toBe(false);
    expect(isCanonicalContactText("note\r\nline", "note")).toBe(false);
    expect(isCanonicalContactText("note\u0000nul", "note")).toBe(false);
    expect(isCanonicalContactText("B\u202einh", "alias")).toBe(false);
    expect(isCanonicalContactText("B\u2066inh", "note")).toBe(false);
    expect(isCanonicalContactText("line\u2028break", "note")).toBe(false);
  });

  it("provides sanitizeContactText helper to produce canonical wire text and rejects empty/non-canonical requests", () => {
    expect(sanitizeContactText("  Bi\u0300nh   Nguy\u00ea\u0303n  ", "alias")).toBe("B\u00ecnh Nguy\u1ec5n");
    expect(sanitizeContactText("  close\u00a0\u00a0friend  ", "relationship")).toBe("close friend");
    expect(sanitizeContactText("  Line 1   here \n  Line 2  \n", "note")).toBe("Line 1 here\nLine 2");
    expect(sanitizeContactText("   ", "alias")).toBeNull();
    expect(sanitizeContactText("\u{1F600}".repeat(61), "alias")).toBe("\u{1F600}".repeat(61));
    expect(sanitizeContactText("\u{1F600}".repeat(121), "alias")).toBeNull();

    // Non-NFC / untrimmed requests are rejected strictly on the wire (matching spec/contacts/v1).
    expect(
      ContactSaveRequestSchema.safeParse({
        schemaVersion: 1,
        expectedBookRevision: 0,
        subject: { matrixUser: "@binh:chat.example" },
        alias: "Bi\u0300nh",
      }).success,
    ).toBe(false);

    expect(
      ContactSaveRequestSchema.safeParse({
        schemaVersion: 1,
        expectedBookRevision: 0,
        subject: { matrixUser: "@binh:chat.example" },
        alias: "  B\u00ecnh  ",
      }).success,
    ).toBe(false);

    // 61-emoji alias accepted; 121-emoji alias rejected.
    expect(
      ContactSaveRequestSchema.safeParse({
        schemaVersion: 1,
        expectedBookRevision: 0,
        subject: { matrixUser: "@binh:chat.example" },
        alias: "\u{1F600}".repeat(61),
      }).success,
    ).toBe(true);
    expect(
      ContactSaveRequestSchema.safeParse({
        schemaVersion: 1,
        expectedBookRevision: 0,
        subject: { matrixUser: "@binh:chat.example" },
        alias: "\u{1F600}".repeat(121),
      }).success,
    ).toBe(false);

    // Explicit null clears a field on PATCH; empty PATCH rejected.
    const cleared = ContactUpdateRequestSchema.parse({
      schemaVersion: 1,
      expectedRevision: 1,
      note: null,
    });
    expect(cleared.note).toBeNull();
    expect(cleared.alias).toBeUndefined();
    expect(
      ContactUpdateRequestSchema.safeParse({
        schemaVersion: 1,
        expectedRevision: 1,
      }).success,
    ).toBe(false);
  });

  it("enforces strict Read A/B contactFacts and Read C/D channel-roster-v2 schemas (never allowing note)", () => {
    const uuid = "7c9e6679-7425-40de-944b-e07fc1f90ae7";

    // ContactFactsResponseSchema accepts active facts without note, rejects note or extra fields.
    expect(
      ContactFactsResponseSchema.safeParse({
        schemaVersion: 1,
        bookRevision: 2,
        contacts: [
          {
            matrixUser: "@binh:chat.example",
            alias: "B\u00ecnh",
            relationship: "friend",
            revision: 1,
          },
          {
            matrixUser: "@an:chat.example",
            alias: null,
            relationship: null,
            revision: 3,
          },
        ],
      }).success,
    ).toBe(true);

    expect(
      ContactFactEntrySchema.safeParse({
        matrixUser: "@binh:chat.example",
        alias: "B\u00ecnh",
        relationship: "friend",
        note: "never-allowed",
        revision: 1,
      }).success,
    ).toBe(false);

    expect(
      ContactFactsControllerRequestSchema.safeParse({
        executorId: uuid,
        operation: "contactFacts",
        seq: 1,
        leaseToken: uuid,
        invocationId: uuid,
        roomId: "!room:chat.example",
        eventId: "$event-1",
      }).success,
    ).toBe(true);
    expect(
      ContactFactsControllerRequestSchema.safeParse({
        executorId: uuid,
        operation: "contactFacts",
        seq: 1,
        leaseToken: uuid,
        invocationId: uuid,
        roomId: "!room:chat.example",
        eventId: "$event-1",
        extra: true,
      }).success,
    ).toBe(false);

    expect(
      HostContactsSourceSchema.safeParse({
        kind: "owner_turn",
        room: "!room:chat.example",
        event: "$event-1",
      }).success,
    ).toBe(true);
    expect(
      HostContactsSourceSchema.safeParse({
        kind: "schedule",
        room: "!room:chat.example",
        event: "$event-1",
      }).success,
    ).toBe(false);

    // CompanyAIChannelRosterV2Schema: humans carry channelLead, title, reportsTo; assistants keep v1 keys only.
    expect(
      CompanyAIChannelRosterV2Schema.safeParse({
        schemaVersion: 2,
        companyId: uuid,
        channelId: uuid,
        members: [
          {
            userId: "@alice:chat.example",
            handle: "alice",
            kind: "human",
            role: "owner",
            channelLead: false,
            title: "Founder",
            reportsTo: "@bob:chat.example",
          },
          {
            userId: "@bob:chat.example",
            handle: "bob",
            kind: "human",
            role: "admin",
            channelLead: true,
            title: "Engineering Manager",
            reportsTo: null,
          },
          {
            userId: "@cos:chat.example",
            handle: null,
            kind: "assistant",
            role: "company_cos",
          },
        ],
      }).success,
    ).toBe(true);

    // Assistant with human-only fields is rejected; v1 schemaVersion is rejected.
    expect(
      CompanyAIChannelRosterV2Schema.safeParse({
        schemaVersion: 2,
        companyId: uuid,
        channelId: uuid,
        members: [
          {
            userId: "@cos:chat.example",
            handle: null,
            kind: "assistant",
            role: "company_cos",
            channelLead: false,
          },
        ],
      }).success,
    ).toBe(false);
    expect(
      CompanyAIChannelRosterV2Schema.safeParse({
        schemaVersion: 1,
        companyId: uuid,
        channelId: uuid,
        members: [],
      }).success,
    ).toBe(false);
    expect(CompanyAIChannelRosterV2AbsentSchema.safeParse({ error: "roster_v2_absent" }).success).toBe(true);
  });
});
