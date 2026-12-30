import { readFileSync } from "node:fs";

import { describe, expect, it } from "vitest";

import { CompanyAIFileRefSchema } from "../src/company-ai.js";
import {
  COMPANY_BOARD_PRIORITIES_V11,
  COMPANY_BOARD_PROFILE_V11,
  CompanyBoardActivityPageV11Schema,
  CompanyBoardActivityRequestV11Schema,
  CompanyBoardCardSchema,
  CompanyBoardCardV11Schema,
  CompanyBoardChecklistV11Schema,
  CompanyBoardCommandResultV11Schema,
  CompanyBoardCommandV11Schema,
  CompanyBoardEvidenceRequestV11Schema,
  CompanyBoardListRequestV11Schema,
  CompanyBoardNotificationCommitRequestV11Schema,
  CompanyBoardNotificationCommitResponseV11Schema,
  CompanyBoardNotificationWorkPageV11Schema,
  CompanyBoardPageV11Schema,
  CompanyBoardReminderCommitRequestV11Schema,
  CompanyBoardReminderCommitResponseSchema,
  CompanyBoardReminderWorkPageV11Schema,
  CompanyBoardSearchPageV11Schema,
  CompanyBoardSearchRequestV11Schema,
} from "../src/company-board.js";

const root = new URL("../../../spec/company-board/v1.1/", import.meta.url);
const v1Root = new URL("../../../spec/company-board/v1/", import.meta.url);
const read = (name: string, at = root): unknown =>
  JSON.parse(readFileSync(new URL(`fixtures/${name}`, at), "utf8"));
const contract = JSON.parse(readFileSync(new URL("contract.json", root), "utf8")) as {
  fixtures: Array<{ file: string; message: string; expect: "accept" | "reject" }>;
};
const schemas: Record<string, { safeParse(value: unknown): { success: boolean } }> = {
  "activity.request": CompanyBoardActivityRequestV11Schema,
  "activity.response": CompanyBoardActivityPageV11Schema,
  "card.response": CompanyBoardCardV11Schema,
  "checklist-add.request": CompanyBoardCommandV11Schema,
  "command.request": CompanyBoardCommandV11Schema,
  "command.response": CompanyBoardCommandResultV11Schema,
  "evidence.request": CompanyBoardEvidenceRequestV11Schema,
  "list.request": CompanyBoardListRequestV11Schema,
  "notification-commit.request": CompanyBoardNotificationCommitRequestV11Schema,
  "notification-commit.response": CompanyBoardNotificationCommitResponseV11Schema,
  "notification-work.response": CompanyBoardNotificationWorkPageV11Schema,
  "page.response": CompanyBoardPageV11Schema,
  "priority-patch.request": CompanyBoardCommandV11Schema,
  "reminder-commit.request": CompanyBoardReminderCommitRequestV11Schema,
  "reminder-commit.response": CompanyBoardReminderCommitResponseSchema,
  "reminder-work.response": CompanyBoardReminderWorkPageV11Schema,
  "search.request": CompanyBoardSearchRequestV11Schema,
  "search.response": CompanyBoardSearchPageV11Schema,
};

describe("atum.company-board/1.1", () => {
  it("keeps /1 pinned and requires explicit 1.1 parsing for enriched cards", () => {
    expect(COMPANY_BOARD_PROFILE_V11).toBe("atum.company-board/1.1");
    expect(readFileSync(new URL("PINNED-SHA256", v1Root), "utf8").trim()).toBe(
      "d66554aea988a777e0b2aafae0485937a656949ed0c2a402cb7fa7fd6704ced4",
    );
    expect(CompanyBoardCardV11Schema.safeParse(read("card.response.json")).success).toBe(true);
    expect(CompanyBoardCardSchema.safeParse(read("card.response.json")).success).toBe(false);
    expect(CompanyBoardCardV11Schema.safeParse(read("card-human.response.json", v1Root)).success).toBe(false);
  });

  it("matches every accepted and rejected 1.1 fixture with the runtime schemas", () => {
    for (const entry of contract.fixtures) {
      const schema = schemas[entry.message];
      expect(schema, entry.message).toBeDefined();
      expect(schema!.safeParse(read(entry.file.replace("fixtures/", ""))).success, entry.file)
        .toBe(entry.expect === "accept");
    }
  });

  it("uses the fixed audit priority set and bounded ordered checklist items", () => {
    expect(COMPANY_BOARD_PRIORITIES_V11).toEqual(["low", "normal", "high", "urgent"]);
    const card = CompanyBoardCardV11Schema.parse(read("card.response.json"));
    expect(card.priority).toBe("high");
    expect(card.checklist.map(item => item.order)).toEqual([0, 1]);
    expect(card.checklist[0]).toMatchObject({ done: true, completedAt: "2026-10-29T02:01:00Z" });

    const allDone = card.checklist.map(item => ({
      ...item,
      done: true,
      completedBy: item.completedBy ?? card.updatedBy,
      completedAt: item.completedAt ?? card.updatedAt,
    }));
    expect(CompanyBoardCardV11Schema.parse({ ...card, checklist: allDone }).status).toBe("to_do");
    expect(CompanyBoardChecklistV11Schema.safeParse([
      ...card.checklist,
      { ...card.checklist[1], itemId: card.checklist[0]!.itemId, order: 2 },
    ]).success).toBe(false);
    expect(CompanyBoardChecklistV11Schema.safeParse([
      { ...card.checklist[0], done: true, completedBy: null, completedAt: null },
    ]).success).toBe(false);
    expect(CompanyBoardChecklistV11Schema.safeParse(Array.from({ length: 51 }, (_, order) => ({
      itemId: `77000000-0000-4000-8000-${String(order).padStart(12, "0")}`,
      text: `Item ${order}`,
      done: false,
      order,
      completedBy: null,
      completedAt: null,
    }))).success).toBe(false);
  });

  it("returns bounded cursor search matches without snippets or hidden counts", () => {
    const request = CompanyBoardSearchRequestV11Schema.parse(read("search.request.json"));
    const page = CompanyBoardSearchPageV11Schema.parse(read("search.response.json"));
    expect(request.fields).toEqual(["title", "description", "checklist_text"]);
    expect(page.results[0]!.matchedFields).toEqual(["title", "description", "checklist_text"]);
    expect(page.nextCursor).toBe("cGFnZToz");
    expect("snippet" in page.results[0]!).toBe(false);
    expect("hiddenCount" in page).toBe(false);
    expect(CompanyBoardSearchRequestV11Schema.safeParse({ ...request, query: "x".repeat(161) }).success)
      .toBe(false);
  });

  it("reuses the protected Company AI file ref and exposes no public fallback", () => {
    const card = CompanyBoardCardV11Schema.parse(read("card.response.json"));
    const file = card.attachments[0]!.file;
    expect(CompanyAIFileRefSchema.parse(file)).toEqual(file);
    expect(file).toMatchObject({
      v: 2,
      audience: { kind: "channel", visibility: "private" },
    });
    expect("url" in file).toBe(false);
    expect("downloadUrl" in file).toBe(false);
  });

  it("pages cited field-level history and binds Undo to one currently valid event", () => {
    const page = CompanyBoardActivityPageV11Schema.parse(read("activity.response.json"));
    const event = page.events[0]!;
    expect(event.actor.kind).toBe("human");
    expect(event.sourceCitations[0]!.kind).toBe("board_event");
    expect(event.changes[0]).toMatchObject({
      field: "checklist",
      before: { field: "checklist" },
      after: { field: "checklist" },
    });
    expect(event.undo).toEqual({
      state: "available",
      targetEventId: event.eventId,
      expectedCardRevision: 5,
    });
    expect(CompanyBoardCommandV11Schema.parse(read("undo.request.json"))).toMatchObject({
      operation: "undo",
      targetEventId: event.eventId,
      expectedCardRevision: 5,
    });
  });

  it("returns an explicit recoverable stale-revision conflict", () => {
    const conflict = CompanyBoardCommandResultV11Schema.parse(read("stale-conflict.response.json"));
    expect(conflict).toMatchObject({
      state: "conflict",
      reason: "stale_card_revision",
      expectedCardRevision: 5,
      currentCardRevision: 6,
      currentCard: { revision: 6 },
    });
    expect(CompanyBoardCommandResultV11Schema.safeParse(read("stale-conflict-invalid.response.json")).success)
      .toBe(false);
  });

  it("delivers one claimed attention item per recipient on the reminder/outbox seam", () => {
    const page = CompanyBoardNotificationWorkPageV11Schema.parse(read("notification-work.response.json"));
    const item = page.items[0]!;
    expect(item.recipient.memberRef).toBe(item.target.memberRef);
    expect(item.trigger).toEqual({
      kind: "assignment",
      ownerMemberRef: item.recipient.memberRef,
    });
    expect(item.claim.leaseToken.length).toBeGreaterThanOrEqual(32);

    const mismatched = {
      ...item,
      target: { ...item.target, memberRef: "BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB" },
    };
    expect(CompanyBoardNotificationWorkPageV11Schema.safeParse({ ...page, items: [mismatched] }).success)
      .toBe(false);
  });

  it("preserves claimed reminder work and commit fencing in the coherent profile", () => {
    const page = CompanyBoardReminderWorkPageV11Schema.parse(read("reminder-work.response.json"));
    const commit = CompanyBoardReminderCommitRequestV11Schema.parse(read("reminder-commit.request.json"));
    expect(page.items[0]!.timeZone).toBe("Asia/Ho_Chi_Minh");
    expect(page.items[0]!.recipients[0]!.matrixUserId).toBe("@mai:atum.example");
    expect(commit.claimToken).toBe(page.items[0]!.claim.leaseToken);
    expect(CompanyBoardReminderWorkPageV11Schema.safeParse(read("reminder-work.response.json", v1Root)).success)
      .toBe(false);
  });
});
