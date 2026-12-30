import { describe, expect, it } from "vitest";

import { TurnAdvisoryRequestSchema, parseTurnAdvisoryRequest } from "../src/index.js";

const id = (value: string) => `93000000-0000-4000-8000-${value}`;
const fixture = {
  profile: "atum.turn-advisory/1", turn_id: id("000000000001"), conversation_id: id("000000000002"),
  subject: { installation_id: id("000000000003"), subject_id: "ps_AdvisorySubject0001", locale: "en", display_name: "Owner", link_epoch: 1 },
  request: { message_id: id("000000000004"), text: "Help us decide", locale: "en" }, round: { id: id("000000000005"), slot: 1 },
  context: {
    channel: "atum", client: "desktop", mode: "private_advisory", audience_revision: 1,
    advisor: { kind: "specialist", id: "moon" }, context_revision: 1, invalidations: [],
    messages: [{ id: id("000000000004"), version: 1, sequence: 1, speaker: { kind: "owner", id: id("000000000006") }, text: "Help us decide" }],
    watermark: { sequence: 1, message_id: id("000000000004") }, capabilities: { version: 1, enabled: [] },
  },
} as const;

describe("turn-advisory", () => {
  it("parses the closed private-advisory envelope", () => {
    expect(TurnAdvisoryRequestSchema.parse(fixture)).toEqual(fixture);
    expect(parseTurnAdvisoryRequest(fixture)).toEqual(fixture);
  });
  it("keeps private data and malformed capability fields unrepresentable", () => {
    for (const value of [
      { ...fixture, context: { ...fixture.context, memory: { entries: [] } } },
      { ...fixture, context: { ...fixture.context, capabilities: { version: 2, enabled: [] } } },
      { ...fixture, context: { ...fixture.context, advisor: { kind: "specialist", id: "Moon" } } },
      { ...fixture, request: { ...fixture.request, attachments: [] } },
    ]) expect(TurnAdvisoryRequestSchema.safeParse(value).success).toBe(false);
  });
  it("requires ordered provenance and a tail watermark", () => {
    expect(TurnAdvisoryRequestSchema.safeParse({
      ...fixture, context: { ...fixture.context, messages: [...fixture.context.messages, { ...fixture.context.messages[0], id: id("000000000007"), sequence: 1 }], watermark: { sequence: 1, message_id: id("000000000007") } },
    }).success).toBe(false);
    expect(TurnAdvisoryRequestSchema.safeParse({ ...fixture, context: { ...fixture.context, watermark: { sequence: 2, message_id: id("000000000007") } } }).success).toBe(false);
  });
});
