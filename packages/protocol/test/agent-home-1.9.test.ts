import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";
import {
  AGENT_HOME_OCCURRENCE_OUTCOME_PROFILE,
  AgentOccurrenceOutcomeCommitRequestSchema,
} from "../src/agent-home.js";

const root = new URL("../../../spec/agent-home/v1.9/", import.meta.url);
const contract = JSON.parse(readFileSync(new URL("contract.json", root), "utf8")) as {
  contract_id: string;
  version: string;
};
const read = (name: string) => JSON.parse(readFileSync(new URL(`fixtures/${name}.json`, root), "utf8"));

describe("agent-home/1.9 occurrence outcome", () => {
  it("is the additive negotiated minor and binds receipt disposition to commit outcome", () => {
    expect(`${contract.contract_id}/${contract.version}`).toBe(AGENT_HOME_OCCURRENCE_OUTCOME_PROFILE);
    expect(AgentOccurrenceOutcomeCommitRequestSchema.safeParse(read("commit-occurrence-outcome.request")).success).toBe(true);
    expect(AgentOccurrenceOutcomeCommitRequestSchema.safeParse(read("commit-occurrence-silent-outcome.request")).success).toBe(true);
    expect(AgentOccurrenceOutcomeCommitRequestSchema.safeParse(read("commit-occurrence-outcome-unknown-code.request")).success).toBe(false);
  });
});
