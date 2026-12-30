import { readFileSync } from "node:fs";
import { describe, it, expect } from "vitest";
import { AgentSweepRecoveryRequestSchema, AgentSweepRecoveryResponseSchema } from "../src/agent-sweep.js";
const fixture = (name: string) => JSON.parse(readFileSync(new URL(`../../../spec/agent-sweep-recovery/v1/fixtures/${name}.json`, import.meta.url), "utf8"));
describe("native sweep recovery", () => {
  it("accepts fresh-home discovery and fired immutable admission", () => {
    AgentSweepRecoveryRequestSchema.parse(fixture("recover.request"));
    AgentSweepRecoveryResponseSchema.parse(fixture("recover.claimed"));
  });
  it("rejects caller-injected authority and non-fired bindings", () => {
    expect(AgentSweepRecoveryRequestSchema.safeParse({...fixture("recover.request"), agentPrincipal: "forged"}).success).toBe(false);
    const response = fixture("recover.claimed"); response.recovery.fire.arm.state = "armed";
    expect(AgentSweepRecoveryResponseSchema.safeParse(response).success).toBe(false);
  });
});
