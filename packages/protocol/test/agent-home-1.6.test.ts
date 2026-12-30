import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";
import {
  AGENT_HOME_REQUEUE_BY_AGE_PROFILE,
  AGENT_NONE_REQUEUE_ATTEMPT_MAX,
  AGENT_NONE_REQUEUE_WINDOWS_MS,
  AgentRequeueByAgeResponseSchema,
  AgentRequeueRequestSchema,
  AgentResumeByAgeSchema,
} from "../src/agent-home.js";

type Fixture = { file: string; message?: string; expect: "accept" | "reject" };
const root = new URL("../../../spec/agent-home/v1.6/", import.meta.url);
const contract = JSON.parse(readFileSync(new URL("contract.json", root), "utf8")) as {
  contract_id: string;
  version: string;
  base: { contract: string };
  parameters: Record<string, number>;
  amendments: { change: string }[];
  fixtures: Fixture[];
};
const fixtures = contract.fixtures.filter(f => f.message).map(f => ({
  ...f,
  value: JSON.parse(readFileSync(new URL(f.file, root), "utf8")) as unknown,
}));
const SCHEMAS = {
  "agent.requeue.request": AgentRequeueRequestSchema,
  "agent.requeue.response": AgentRequeueByAgeResponseSchema,
  "resume.facts": AgentResumeByAgeSchema,
} as const;

describe("agent-home/1.6 effect-none requeue by age", () => {
  it("is the additive profile on top of agent-home/1.3", () => {
    expect(`${contract.contract_id}/${contract.version}`).toBe(AGENT_HOME_REQUEUE_BY_AGE_PROFILE);
    expect(contract.base.contract).toBe("atum.agent-home/1.3");
  });

  it("pins the wire envelope and the two client age windows", () => {
    expect(contract.parameters.none_requeue_attempt_max).toBe(AGENT_NONE_REQUEUE_ATTEMPT_MAX);
    expect(contract.parameters.chat_none_retry_window_ms).toBe(AGENT_NONE_REQUEUE_WINDOWS_MS.chat);
    expect(contract.parameters.occurrence_none_retry_window_ms).toBe(AGENT_NONE_REQUEUE_WINDOWS_MS.occurrence);
    const text = contract.amendments.map(a => a.change).join("\n");
    expect(text).toContain("30 minutes");
    expect(text).toContain("5 minutes");
    expect(text).toContain("read_only and side_effect_possible retain 1.3's total-attempt fence");
  });

  it.each(fixtures)("$file is $expect for $message exactly as the pack says", fixture => {
    const schema = SCHEMAS[fixture.message as keyof typeof SCHEMAS];
    expect(schema.safeParse(fixture.value).success).toBe(fixture.expect === "accept");
  });

  it("widens attempts without widening the request", () => {
    expect(AgentRequeueByAgeResponseSchema.safeParse({ seq: 1, state: "queued", attempt: 3 }).success).toBe(true);
    expect(AgentRequeueByAgeResponseSchema.safeParse({ seq: 1, state: "queued", attempt: 101 }).success).toBe(false);
  });
});
