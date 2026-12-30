import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";
import {
  AGENT_HOME_SILENT_DELIVERY_PROFILE,
  AgentCommitRequestSchema,
  AgentCommitResponseSchema,
} from "../src/agent-home.js";

type Fixture = { file: string; message?: string; expect: "accept" | "reject" };
const root = new URL("../../../spec/agent-home/v1.8/", import.meta.url);
const contract = JSON.parse(readFileSync(new URL("contract.json", root), "utf8")) as {
  contract_id: string;
  version: string;
  base: { contract: string };
  amendments: { change: string }[];
  fixtures: Fixture[];
};
const fixtures = contract.fixtures
  .filter(fixture => fixture.message === "agent.commit.request" || fixture.message === "agent.commit.response")
  .map(fixture => ({
    ...fixture,
    value: JSON.parse(readFileSync(new URL(fixture.file, root), "utf8")) as unknown,
  }));
// The owner/agent prefix of an outbox body key is contextual authority enforced
// by cloud_agent_outbox_ref_valid, not a property the standalone Zod shape can
// derive from agent.commit.request. The focused SQL proof covers that boundary.
const shapeFixtures = fixtures.filter(fixture => !fixture.file.endsWith("body-key-elsewhere.request.json"));

describe("agent-home/1.8 silent occurrence delivery", () => {
  it("is the additive negotiated profile over agent-home/1.7", () => {
    expect(`${contract.contract_id}/${contract.version}`).toBe(AGENT_HOME_SILENT_DELIVERY_PROFILE);
    expect(contract.base.contract).toBe("atum.agent-home/1.7");
  });

  it.each(shapeFixtures)("$file is $expect for $message", fixture => {
    const schema = fixture.message === "agent.commit.request" ? AgentCommitRequestSchema : AgentCommitResponseSchema;
    expect(schema.safeParse(fixture.value).success).toBe(fixture.expect === "accept");
  });

  it("keeps delivered forms strict and makes silent occurrence-only", () => {
    const silent = fixtures.find(fixture => fixture.file.endsWith("commit-occurrence-silent.request.json"))!.value as Record<string, unknown>;
    expect(AgentCommitRequestSchema.safeParse(silent).success).toBe(true);
    expect(AgentCommitRequestSchema.safeParse({ ...silent, extra: true }).success).toBe(false);
    expect(AgentCommitRequestSchema.safeParse({ ...silent, delivery: "delivered" }).success).toBe(false);
  });

  it("states atomic no-outbox completion, replay conflict, and answered billing", () => {
    const text = contract.amendments.map(amendment => amendment.change).join("\n");
    expect(text).toContain("without creating an outbox row");
    expect(text).toContain("changing delivered versus silent conflicts");
    expect(text).toContain("Billing remains answered");
  });
});
