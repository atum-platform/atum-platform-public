import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";
import {
  COMPANY_BOARD_COLUMNS,
  COMPANY_BOARD_COLUMN_LABELS,
  CompanyBoardCapabilitiesSchema,
  CompanyBoardCardSchema,
  CompanyBoardCommandResponseSchema,
  CompanyBoardCommandSchema,
  CompanyBoardEvidenceRequestSchema,
  CompanyBoardEvidenceResponseSchema,
  CompanyBoardListRequestSchema,
  CompanyBoardMutationEventSchema,
  CompanyBoardPageSchema,
  CompanyBoardReminderCommitRequestSchema,
  CompanyBoardReminderCommitResponseSchema,
  CompanyBoardReminderWorkPageSchema,
  CompanyBoardViewSchema,
  CompanyBoardWorkPageSchema,
  companyBoardReminderEligible,
} from "../src/company-board.js";
import { CompanyAIViewSchema } from "../src/company-ai.js";

const root = new URL("../../../spec/company-board/v1/", import.meta.url);
const read = (name: string): unknown => JSON.parse(readFileSync(new URL(`fixtures/${name}`, root), "utf8"));
const contract = JSON.parse(readFileSync(new URL("contract.json", root), "utf8")) as {
  fixtures: Array<{ file: string; message: string; expect: "accept" | "reject" }>;
};
const schemas: Record<string, { safeParse(value: unknown): { success: boolean } }> = {
  "board.response": CompanyBoardViewSchema,
  "page.response": CompanyBoardPageSchema,
  "list.request": CompanyBoardListRequestSchema,
  "card.response": CompanyBoardCardSchema,
  "command.request": CompanyBoardCommandSchema,
  "command.response": CompanyBoardCommandResponseSchema,
  "mutation.event": CompanyBoardMutationEventSchema,
  "work.response": CompanyBoardWorkPageSchema,
  "evidence.request": CompanyBoardEvidenceRequestSchema,
  "evidence.response": CompanyBoardEvidenceResponseSchema,
  "reminder-work.response": CompanyBoardReminderWorkPageSchema,
  "reminder-commit.request": CompanyBoardReminderCommitRequestSchema,
  "reminder-commit.response": CompanyBoardReminderCommitResponseSchema,
  "capabilities.document": CompanyBoardCapabilitiesSchema,
  "reminder-eligibility.vectors": { safeParse: value => ({ success: typeof value === "object" && value !== null }) },
};

describe("atum.company-board/1", () => {
  it("freezes one ordered five-column board", () => {
    expect(COMPANY_BOARD_COLUMNS).toEqual(["suggested", "to_do", "in_progress", "blocked", "done"]);
    expect(COMPANY_BOARD_COLUMN_LABELS).toEqual({
      suggested: "Suggested", to_do: "To do", in_progress: "In progress", blocked: "Blocked", done: "Done",
    });
    expect(CompanyBoardViewSchema.parse(read("board.response.json")).columns).toEqual(COMPANY_BOARD_COLUMNS);
  });

  it("matches every accepted and rejected frozen fixture", () => {
    for (const entry of contract.fixtures) {
      const schema = schemas[entry.message];
      expect(schema, entry.message).toBeDefined();
      expect(schema!.safeParse(read(entry.file.replace("fixtures/", ""))).success, entry.file)
        .toBe(entry.expect === "accept");
    }
  });

  it("keeps Suggested nonbinding and Accept explicit", () => {
    const suggestion = CompanyBoardCardSchema.parse(read("card-cos-suggested.response.json"));
    expect(suggestion).toMatchObject({ status: "suggested", accepted: false, origin: "cos", canAccept: true });
    expect(CompanyBoardCommandSchema.parse(read("accept.request.json"))).toMatchObject({ operation: "accept", status: "to_do" });
  });

  it("records field provenance and refuses a sibling-channel citation", () => {
    const suggestion = CompanyBoardCardSchema.parse(read("card-cos-suggested.response.json"));
    expect(suggestion.fieldProvenance.title.references[0]).toMatchObject({ kind: "channel", channelId: suggestion.conversation!.channelId });
    expect(CompanyBoardCardSchema.safeParse(read("card-sibling-leak.response.json")).success).toBe(false);
  });

  it("keeps native authority fields server-derived", () => {
    expect(CompanyBoardCommandSchema.safeParse(read("command-authority.request.json")).success).toBe(false);
    expect(CompanyBoardEvidenceRequestSchema.safeParse(read("evidence-authority.request.json")).success).toBe(false);
  });

  it("requires an assignee or owner/admin human signal to mark Done", () => {
    const done = CompanyBoardMutationEventSchema.parse(read("mutation-done.event.json"));
    expect(done.completionAuthority).toMatchObject({ kind: "assignee", signal: { kind: "matrix_event" } });
    expect(done.origin).toBe("cos");
    expect(CompanyBoardMutationEventSchema.safeParse(read("mutation-done-without-human.event.json")).success).toBe(false);
  });

  it("represents Undo as an append-only compensating mutation", () => {
    const undo = CompanyBoardMutationEventSchema.parse(read("mutation-undo.event.json"));
    expect(undo.operation).toBe("undo");
    expect(undo.compensatesEventId).not.toBeNull();
    expect(undo.changes).toHaveLength(1);
  });

  it("allows only due and one overdue reminder for accepted unfinished cards", () => {
    const source = CompanyBoardCardSchema.parse(read("card-human.response.json"));
    const vectors = (read("reminder-eligibility.vectors.json") as {
      vectors: Array<{ name: string; accepted: boolean; status: typeof source.status; archived: boolean; hasDue: boolean; eligible: boolean }>;
    }).vectors;
    for (const vector of vectors) {
      const card = { ...source, accepted: vector.accepted, status: vector.status, archived: vector.archived,
        due: vector.hasDue ? source.due : null };
      expect(companyBoardReminderEligible(card), vector.name).toBe(vector.eligible);
    }
    expect(CompanyBoardReminderWorkPageSchema.parse(read("reminder-work.response.json")).items.map(item => item.reminderKind))
      .toEqual(["due", "overdue"]);
  });

  it("is a new strict consumer surface rather than a Company AI view extension", () => {
    const board = read("board.response.json"), ai = {
      schemaVersion: 1, companyId: "77000000-0000-4000-8000-000000000001",
      agent: { principal: "77000000-0000-4000-8000-000000000014", userId: "@cos:atum.example", displayName: "Chief of Staff" },
      enabled: true, revision: 1, state: "ready", canManage: true,
    };
    expect(CompanyAIViewSchema.safeParse(board).success).toBe(false);
    expect(CompanyBoardViewSchema.safeParse(ai).success).toBe(false);
  });
});
