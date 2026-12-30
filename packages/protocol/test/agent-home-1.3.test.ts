import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";
import {
  AGENT_HOME_REQUEUE_PROFILE,
  AGENT_REQUEUE_LIMIT,
  AGENT_REQUEUE_TOOLS_MAX,
  AgentRequeueRequestSchema,
  AgentRequeueResponseSchema,
  AgentResumeSchema,
} from "../src/agent-home.js";

type Fixture = { file: string; message?: string; machine?: string; expect: "accept" | "reject" };
const root = new URL("../../../spec/agent-home/v1.3/", import.meta.url);
const contract = JSON.parse(readFileSync(new URL("contract.json", root), "utf8")) as {
  contract_id: string; version: string; base: { contract: string }; parameters: Record<string, number>;
  amendments: { id: string; change: string }[]; fixtures: Fixture[];
};
const fixtures = contract.fixtures.filter(f => f.message).map(f => ({ ...f, value: JSON.parse(readFileSync(new URL(f.file, root), "utf8")) as unknown }));
const SCHEMAS = {
  "agent.requeue.request": AgentRequeueRequestSchema,
  "agent.requeue.response": AgentRequeueResponseSchema,
  "resume.facts": AgentResumeSchema,
} as const;

describe("agent-home/1.3 requeue", () => {
  it("is the profile the pack names, on top of agent-home/1.2", () => {
    expect(`${contract.contract_id}/${contract.version}`).toBe(AGENT_HOME_REQUEUE_PROFILE);
    expect(contract.base.contract).toBe("atum.agent-home/1.2");
  });

  it("states the same bounds as the schema (the pack and the types must agree)", () => {
    expect(contract.parameters).toEqual({ requeue_limit: AGENT_REQUEUE_LIMIT, resume_tools_max: AGENT_REQUEUE_TOOLS_MAX });
    expect(AGENT_REQUEUE_LIMIT).toBe(2);
    expect(AGENT_REQUEUE_TOOLS_MAX).toBe(12);
    const text = contract.amendments.map(a => a.change).join("\n");
    expect(text).toContain("at most 12 tool NAMES");
    expect(text).toContain("[A-Za-z0-9_.:/-]{1,64}");
    expect(text).toContain("at most twice");
  });

  it("covers every message the pack defines", () => {
    expect(new Set(fixtures.map(f => f.message))).toEqual(new Set(Object.keys(SCHEMAS)));
  });

  it.each(fixtures)("$file is $expect for $message exactly as the pack says", fixture => {
    const schema = SCHEMAS[fixture.message as keyof typeof SCHEMAS];
    expect(schema.safeParse(fixture.value).success).toBe(fixture.expect === "accept");
  });

  it("names a message or an occurrence, never both and never neither", () => {
    const request = fixtures.find(f => f.file.endsWith("fixtures/requeue.request.json"))!.value as Record<string, unknown>;
    expect(AgentRequeueRequestSchema.safeParse(request).success).toBe(true);
    expect(AgentRequeueRequestSchema.safeParse({ ...request, occurrenceId: request.invocationId }).success).toBe(false);
    const { invocationId: _dropped, ...none } = request;
    expect(AgentRequeueRequestSchema.safeParse(none).success).toBe(false);
  });
});
