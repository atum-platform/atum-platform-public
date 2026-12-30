import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";
import {
  AGENT_HOME_CAPS,
  AGENT_HOME_LIVENESS_PROFILE,
  AGENT_QUEUE_LIMITS,
  AgentClaimHeartbeatRequestSchema,
  AgentClaimLivenessVectorsSchema,
  HomeManifestSchema,
} from "../src/agent-home.js";

type Fixture = { file: string; message?: string; expect: "accept" | "reject" };
const root = new URL("../../../spec/agent-home/v1.5/", import.meta.url);
const contract = JSON.parse(readFileSync(new URL("contract.json", root), "utf8")) as {
  contract_id: string;
  version: string;
  base: { contract: string };
  parameters: Record<string, number>;
  hydration: { caps: { bytes: number } };
  fixtures: Fixture[];
};
const fixtures = contract.fixtures.map(fixture => ({
  ...fixture,
  value: JSON.parse(readFileSync(new URL(fixture.file, root), "utf8")) as unknown,
}));

describe("agent-home/1.5 limits and claim liveness", () => {
  it("mirrors the additive profile and its single cap sources", () => {
    expect(`${contract.contract_id}/${contract.version}`).toBe(AGENT_HOME_LIVENESS_PROFILE);
    expect(contract.base.contract).toBe("atum.agent-home/1.4");
    expect(contract.parameters.home_max_bytes).toBe(AGENT_HOME_CAPS.maxBytes);
    expect(contract.hydration.caps.bytes).toBe(AGENT_HOME_CAPS.maxBytes);
    expect(contract.parameters.claim_ms).toBe(AGENT_QUEUE_LIMITS.claimMs);
    expect(contract.parameters.claim_heartbeat_ms).toBe(AGENT_QUEUE_LIMITS.claimHeartbeatMs);
  });

  it.each(fixtures.filter(f => f.message === "claim.heartbeat.request"))(
    "$file is $expect for the heartbeat request",
    fixture => expect(AgentClaimHeartbeatRequestSchema.safeParse(fixture.value).success).toBe(fixture.expect === "accept"),
  );

  it("carries the liveness decision table exactly", () => {
    const fixture = fixtures.find(f => f.message === "claim.liveness.vectors")!;
    expect(AgentClaimLivenessVectorsSchema.parse(fixture.value).vectors).toEqual([
      { holder: "live", heartbeat: "accepted", state: "dispatched", result: "rearmed_same_fence", boundMs: 120_000 },
      { holder: "silent", heartbeat: "absent", state: "dispatched", result: "recoverable_after_claim_ms", boundMs: 120_000 },
      { holder: "legacy", heartbeat: "absent", state: "dispatched", result: "unchanged", boundMs: 120_000 },
    ]);
  });

  it.each(fixtures.filter(f => /home-file-(?:over-)?2-gib/.test(f.file)))(
    "$file is $expect at the widened manifest-file boundary",
    fixture => expect(HomeManifestSchema.safeParse(fixture.value).success).toBe(fixture.expect === "accept"),
  );
});
