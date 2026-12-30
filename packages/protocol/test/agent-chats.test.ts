import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";

import {
  AGENT_CHATS_LIMITS_V1,
  AgentChatsErrorResponseSchema,
  AgentChatsListResponseSchema,
  AgentChatsReadResponseSchema,
  AgentChatsRequestSchema,
  AgentChatsSearchResponseSchema,
} from "../src/agent-chats.js";

const pack = new URL("../../../spec/agent-chats/v1/", import.meta.url);
const load = (file: string) => JSON.parse(readFileSync(new URL(file, pack), "utf8"));

interface Fixture { file: string; message: string; expect: "accept" | "reject" }
const contract = load("contract.json") as { fixtures: Fixture[]; parameters: Record<string, number> };

const schemas = {
  "chats.list.request": AgentChatsRequestSchema,
  "chats.read.request": AgentChatsRequestSchema,
  "chats.search.request": AgentChatsRequestSchema,
  "chats.list.response": AgentChatsListResponseSchema,
  "chats.read.response": AgentChatsReadResponseSchema,
  "chats.search.response": AgentChatsSearchResponseSchema,
  "chats.error.response": AgentChatsErrorResponseSchema,
};

describe("agent-chats consumer conformance", () => {
  for (const fixture of contract.fixtures) {
    it(`${fixture.expect}: ${fixture.file}`, () => {
      const schema = schemas[fixture.message as keyof typeof schemas];
      expect(schema, `no mirror for ${fixture.message}`).toBeDefined();
      const value = load(fixture.file);
      // The read-request slot also carries a "send" probe: the union has no such operation.
      expect(schema.safeParse(value).success).toBe(fixture.expect === "accept");
    });
  }

  it("keeps the declared bounds aligned with the protocol mirror", () => {
    const l = AGENT_CHATS_LIMITS_V1;
    expect(contract.parameters).toMatchObject({
      list_limit_max: l.listMax, read_limit_max: l.readMax, search_limit_max: l.searchMax,
      since_max_ms: l.sinceMaxMs, query_max_chars: l.queryMaxChars, text_max_chars: l.textMaxChars,
      preview_max_chars: l.previewMaxChars, snippet_max_chars: l.snippetMaxChars,
      members_max: l.membersMax, response_max_bytes: l.responseMaxBytes, rate_per_minute: l.ratePerMinute,
    });
  });

  it("has no send, join, redact or react operation", () => {
    for (const op of ["send", "join", "redact", "react", "receipt"]) {
      expect(AgentChatsRequestSchema.safeParse({ op, id: "!a:b" }).success).toBe(false);
    }
  });
});
