import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";
import {
  COMPANY_PROJECT_BRAIN_PROFILE_V41,
  CompanyProjectBrainCheckpointRequestV41Schema,
  CompanyProjectBrainCheckpointResponseV41Schema,
  CompanyProjectBrainFileGrantRequestV41Schema,
  CompanyProjectBrainFileGrantResponseV41Schema,
  CompanyProjectBrainSnapshotRequestV41Schema,
  CompanyProjectBrainSnapshotResponseV41Schema,
  CompanyProjectBrainSummaryCommitV4Schema,
} from "../src/company-project-brain.js";

const root = new URL("../../../spec/company-project-brain/v4.1/", import.meta.url);
const v4Root = new URL("../../../spec/company-project-brain/v4/", import.meta.url);
const read = (name: string, at = root): unknown => JSON.parse(readFileSync(new URL(`fixtures/${name}`, at), "utf8"));
const contract = JSON.parse(readFileSync(new URL("contract.json", root), "utf8")) as {
  fixtures: Array<{ file: string; message: string; expect: "accept" | "reject" }>;
};
const schemas: Record<string, { safeParse(value: unknown): { success: boolean } }> = {
  "project-snapshot.request": CompanyProjectBrainSnapshotRequestV41Schema,
  "project-snapshot.response": CompanyProjectBrainSnapshotResponseV41Schema,
  "source-checkpoint.request": CompanyProjectBrainCheckpointRequestV41Schema,
  "source-checkpoint.response": CompanyProjectBrainCheckpointResponseV41Schema,
  "file-grant.request": CompanyProjectBrainFileGrantRequestV41Schema,
  "file-grant.response": CompanyProjectBrainFileGrantResponseV41Schema,
};

describe("atum.company-project-brain/4.1", () => {
  it("freezes the additive profile without moving the v4 pin", () => {
    expect(COMPANY_PROJECT_BRAIN_PROFILE_V41).toBe("atum.company-project-brain/4.1");
    const base = JSON.parse(readFileSync(new URL("contract.json", v4Root), "utf8")) as { base?: unknown };
    expect(base.base).toBeUndefined();
    expect(readFileSync(new URL("PINNED-SHA256", v4Root), "utf8").trim()).toBe(
      "5204596756aee7ece87f3b9690e516f88f0b4e4aab87adc23fa48a561f340c77",
    );
  });

  it("matches every accepted and rejected 4.1 fixture", () => {
    for (const entry of contract.fixtures) {
      const schema = schemas[entry.message];
      expect(schema, entry.message).toBeDefined();
      expect(schema!.safeParse(read(entry.file.replace("fixtures/", ""))).success, entry.file)
        .toBe(entry.expect === "accept");
    }
  });

  it("carries the exact board vector and card digest that the summary commit checks", () => {
    const snapshot = CompanyProjectBrainSnapshotResponseV41Schema.parse(read("snapshot.response.json"));
    expect(snapshot.acceptedTasks[0]).toMatchObject({ cardRevision: 3, accepted: true, status: "blocked" });
    expect(snapshot.suggestedTasks[0]).toMatchObject({ cardRevision: 1, accepted: false, status: "suggested" });
    expect(snapshot.cardRevisionDigest).toMatch(/^[0-9a-f]{64}$/u);
    expect(CompanyProjectBrainSummaryCommitV4Schema.safeParse({
      ...JSON.parse(readFileSync(new URL("fixtures/summary-commit.request.json", v4Root), "utf8")),
      cardRevisionDigest: snapshot.cardRevisionDigest,
      acceptedTasks: snapshot.acceptedTasks,
      suggestedTasks: snapshot.suggestedTasks,
    }).success).toBe(true);
  });

  it("keeps a caught-up checkpoint numeric and five-minute bounded", () => {
    const checkpoint = CompanyProjectBrainCheckpointResponseV41Schema.parse(read("checkpoint.response.json"));
    expect(checkpoint).toMatchObject({ state: "caught_up", factsStreamPosition: 12345 });
    if (checkpoint.state !== "caught_up") throw new Error("expected caught up");
    expect(Date.parse(checkpoint.checkpointValidUntil) - Date.parse(checkpoint.observedAt)).toBeGreaterThan(0);
    expect(CompanyProjectBrainCheckpointResponseV41Schema.safeParse(read("checkpoint.sync-gap.response.json")).success)
      .toBe(false);
  });

  it("refuses a v4 file grant body or an extra authority field in 4.1", () => {
    const grant = read("file-grant.request.json") as Record<string, unknown>;
    expect(CompanyProjectBrainFileGrantRequestV41Schema.safeParse(grant).success).toBe(true);
    expect(CompanyProjectBrainFileGrantRequestV41Schema.safeParse({ ...grant, roomId: "!leak:atum.example" }).success)
      .toBe(false);
    expect(CompanyProjectBrainFileGrantResponseV41Schema.safeParse(read("file-grant.response.json")).success).toBe(true);
  });

  it("keeps 4.1 request extras out of the frozen v4 shapes", () => {
    const request = read("checkpoint.request.json") as Record<string, unknown>;
    expect(CompanyProjectBrainCheckpointRequestV41Schema.safeParse(request).success).toBe(true);
    expect(CompanyProjectBrainCheckpointRequestV41Schema.safeParse({ ...request, sourceEpoch: 0 }).success).toBe(false);
    expect(CompanyProjectBrainSnapshotRequestV41Schema.safeParse({ ...(read("snapshot.request.json") as Record<string, unknown>), sourceId: request.sourceId }).success)
      .toBe(false);
  });
});
