import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";
import {
  AGENT_SWEEP_PROFILE_V21,
  AgentSweepSettleRequestV21Schema,
  AgentSweepSettlementResponseV21Schema,
} from "../src/agent-sweep.js";

const root = new URL("../../../spec/agent-sweep/v2.1/", import.meta.url);
const read = (name: string) => JSON.parse(readFileSync(new URL(`fixtures/${name}.json`, root), "utf8"));

describe("agent-sweep/2.1 occurrence outcome", () => {
  it("requires the typed receipt while keeping the predecessor profile separate", () => {
    const settle = read("settle.normal-none");
    expect(settle.profile).toBe(AGENT_SWEEP_PROFILE_V21);
    expect(AgentSweepSettleRequestV21Schema.safeParse(settle).success).toBe(true);
    const { occurrenceOutcome: _outcome, ...legacyShape } = settle;
    expect(AgentSweepSettleRequestV21Schema.safeParse(legacyShape).success).toBe(false);
    expect(AgentSweepSettleRequestV21Schema.safeParse({
      ...settle,
      occurrenceOutcome: { ...settle.occurrenceOutcome, disposition: "uncertain" },
    }).success).toBe(false);
  });

  it("returns the persisted receipt on settlement", () => {
    const value = read("settlement.normal-none");
    expect(AgentSweepSettlementResponseV21Schema.parse(value).occurrenceOutcome)
      .toMatchObject({ stage: "preflight", code: "preflight_failed", disposition: "failed" });
  });
});
