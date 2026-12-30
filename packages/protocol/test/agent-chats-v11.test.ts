import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";
import {
  AGENT_CHATS_LIMITS,
  AGENT_CHATS_LIMITS_V1,
  AGENT_CHATS_PROFILE,
  AGENT_CHATS_PROFILE_V1,
  AgentChatsListResponseSchema,
} from "../src/agent-chats.js";

const root = new URL("../../../spec/agent-chats/v1.1/", import.meta.url);
const v1Root = new URL("../../../spec/agent-chats/v1/", import.meta.url);
const read = (file: string, base = root): unknown => JSON.parse(readFileSync(new URL(file, base), "utf8"));

describe("atum.agent-chats/1.1", () => {
  it("keeps the v1 pin/profile and widens only the since window", () => {
    expect(AGENT_CHATS_PROFILE_V1).toBe("atum.agent-chats/1");
    expect(AGENT_CHATS_PROFILE).toBe("atum.agent-chats/1.1");
    expect(AGENT_CHATS_LIMITS_V1.sinceMaxMs).toBe(60 * 86_400_000);
    expect(AGENT_CHATS_LIMITS.sinceMaxMs).toBe(365 * 86_400_000);
    expect({ ...AGENT_CHATS_LIMITS, sinceMaxMs: AGENT_CHATS_LIMITS_V1.sinceMaxMs })
      .toEqual(AGENT_CHATS_LIMITS_V1);
    expect(readFileSync(new URL("PINNED-SHA256", v1Root), "utf8").trim())
      .toBe("453afcdb53746b919592ee3edcb3c1a360da273ea46243427c8a19cdd45ed173");
  });

  it("accepts labelled company rooms and unchanged personal rooms", () => {
    expect(AgentChatsListResponseSchema.safeParse(read("fixtures/list.response.company.json")).success).toBe(true);
    expect(AgentChatsListResponseSchema.safeParse(read("fixtures/list.response.personal.json")).success).toBe(true);
    expect(AgentChatsListResponseSchema.safeParse(read("fixtures/list.response.space-invalid.json")).success).toBe(false);
  });

  it("does not let a personal room acquire a loose or malformed space object", () => {
    const personal = read("fixtures/list.response.personal.json") as { rooms: Array<Record<string, unknown>> };
    expect(AgentChatsListResponseSchema.safeParse({ ...personal, rooms: [{ ...personal.rooms[0],
      space: { kind: "company", companyId: "not-a-uuid", name: "Studio" } }] }).success).toBe(false);
  });
});
