import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";
import {
  AGENT_SOURCE_GATES_MAX_ROUTE_BYTES,
  AGENT_SOURCE_GATES_PROFILE,
  AgentSourceGateSnapshotSchema,
  AgentSourceGateWriteConflictSchema,
  AgentSourceGateWriteSchema,
} from "../src/agent-source-gates.js";

const root = new URL("../../../spec/agent-source-gates/v1/", import.meta.url);
const fixture = (relative: string): unknown => JSON.parse(readFileSync(new URL(relative, root), "utf8"));

describe("agent source gates v1 protocol", () => {
  it("freezes the profile and route bound", () => {
    expect(AGENT_SOURCE_GATES_PROFILE).toBe("atum.agent-source-gates/1");
    expect(AGENT_SOURCE_GATES_MAX_ROUTE_BYTES).toBe(4_096);
  });

  it("agrees with every pinned pack fixture", () => {
    const schemas = {
      "gate.snapshot": AgentSourceGateSnapshotSchema,
      "gate.write": AgentSourceGateWriteSchema,
      "gate.write-conflict": AgentSourceGateWriteConflictSchema,
    } as const;
    const contract = fixture("contract.json") as { fixtures: Array<{
      file: string; message: keyof typeof schemas; expect: "accept" | "reject";
    }> };
    for (const entry of contract.fixtures) {
      expect(schemas[entry.message].safeParse(fixture(entry.file)).success, `${entry.file} ${entry.expect}`)
        .toBe(entry.expect === "accept");
    }
  });

  it("rejects unknown gate keys instead of silently enabling them", () => {
    expect(AgentSourceGateSnapshotSchema.safeParse(fixture("fixtures/snapshot-unknown-gate-rejected.json")).success)
      .toBe(false);
    expect(AgentSourceGateWriteSchema.safeParse(fixture("fixtures/write-unknown-gate-rejected.json")).success)
      .toBe(false);
  });

  it("carries a stale expected-revision conflict with the current snapshot", () => {
    expect(AgentSourceGateWriteConflictSchema.parse(fixture("fixtures/write-stale-revision-conflict.json")))
      .toMatchObject({ error: "revision_conflict", current: { revision: 8,
        gates: { google: false, team_spaces: false } } });
  });
});
