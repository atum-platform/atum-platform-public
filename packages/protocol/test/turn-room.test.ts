import { describe, expect, it } from "vitest";

import groupSpecialistFixtures from "../../../spec/group-specialists/v1/fixtures.json";
import {
  TurnRoomRequestSchema,
  TurnSharedGroupRequestSchema,
  parseTurnRoomRequest,
} from "../src/index.js";

const fixture = groupSpecialistFixtures.provider_request;

describe("turn-room", () => {
  it("parses the frozen provider fixture identically", () => {
    expect(TurnRoomRequestSchema.parse(fixture)).toEqual(fixture);
    expect(parseTurnRoomRequest(fixture)).toEqual(fixture);
  });

  it("requires the closed profile and UUID-shaped room, turn, and installation identities", () => {
    expect(TurnRoomRequestSchema.safeParse({ ...fixture, profile: "atum.turn-room/0" }).success).toBe(false);
    expect(TurnRoomRequestSchema.safeParse({ ...fixture, turn_id: "turn-1" }).success).toBe(false);
    expect(TurnRoomRequestSchema.safeParse({ ...fixture, conversation_id: "room-1" }).success).toBe(false);
    expect(TurnRoomRequestSchema.safeParse({
      ...fixture,
      subject: { ...fixture.subject, installation_id: "installation-1" },
    }).success).toBe(false);
  });

  it("requires the room link revision without widening legacy subjects", () => {
    const { link_epoch: _epoch, ...withoutEpoch } = fixture.subject;
    expect(TurnRoomRequestSchema.safeParse({ ...fixture, subject: withoutEpoch }).success).toBe(false);
    for (const link_epoch of [0, -1, 1.5, 2_147_483_648, "1"]) {
      expect(TurnRoomRequestSchema.safeParse({ ...fixture, subject: { ...fixture.subject, link_epoch } }).success).toBe(false);
    }
  });

  it("counts invocation and explicit quote text by Unicode code point", () => {
    expect(TurnRoomRequestSchema.safeParse({
      ...fixture,
      invocation: { ...fixture.invocation, text: "😀".repeat(20_000) },
    }).success).toBe(true);
    expect(TurnRoomRequestSchema.safeParse({
      ...fixture,
      invocation: { ...fixture.invocation, text: "😀".repeat(20_001) },
    }).success).toBe(false);
    expect(TurnRoomRequestSchema.safeParse({
      ...fixture,
      quote: { text: "🌙".repeat(4_000) },
    }).success).toBe(true);
    expect(TurnRoomRequestSchema.safeParse({
      ...fixture,
      quote: { text: "🌙".repeat(4_001) },
    }).success).toBe(false);
  });

  it("requires a nullable explicit quote and never accepts implicit quote metadata", () => {
    expect(TurnRoomRequestSchema.safeParse({ ...fixture, quote: null }).success).toBe(true);
    const { quote: _quote, ...withoutQuote } = fixture;
    expect(TurnRoomRequestSchema.safeParse(withoutQuote).success).toBe(false);
    expect(TurnRoomRequestSchema.safeParse({
      ...fixture,
      quote: { ...fixture.quote!, message_id: fixture.turn_id },
    }).success).toBe(false);
  });

  it("accepts only the exact empty capability set", () => {
    expect(TurnRoomRequestSchema.safeParse({
      ...fixture,
      context: { ...fixture.context, capabilities: { version: 1, enabled: ["response.streaming"] } },
    }).success).toBe(false);
    expect(TurnRoomRequestSchema.safeParse({
      ...fixture,
      context: { ...fixture.context, capabilities: { version: 2, enabled: [] } },
    }).success).toBe(false);
  });

  it("rejects private data at every envelope boundary", () => {
    const privateDataCases = [
      { ...fixture, memory: { entries: [] } },
      { ...fixture, subject: { ...fixture.subject, user_id: fixture.turn_id } },
      { ...fixture, invocation: { ...fixture.invocation, attachments: [] } },
      { ...fixture, quote: { ...fixture.quote!, source_message_id: fixture.turn_id } },
      { ...fixture, context: { ...fixture.context, history: [] } },
      { ...fixture, context: { ...fixture.context, room: { ...fixture.context.room, membership_epoch: 1 } } },
      { ...fixture, context: { ...fixture.context, capabilities: { version: 1, enabled: [], memory: true } } },
    ];
    for (const value of privateDataCases) {
      expect(TurnRoomRequestSchema.safeParse(value).success).toBe(false);
    }
  });
});


describe("shared-group room v2", () => {
  const message = {
    id: fixture.turn_id, version: 1,
    speaker: { kind: "user", id: "sp_group_member", display_name: "Sam" },
    text: "Meet by the river?",
  };
  const shared = {
    ...fixture, profile: "atum.turn-room/2",
    context: { ...fixture.context, room: {
      policy: "shared_group",
      history: { messages: [message], watermark: message.id, truncated: false },
    } },
  };
  const withHistory = (history: unknown) => ({
    ...shared, context: { ...shared.context, room: { ...shared.context.room, history } },
  });

  it("retains canonical speaker data without widening room v1", () => {
    expect(TurnSharedGroupRequestSchema.parse(shared)).toEqual(shared);
    expect(TurnRoomRequestSchema.safeParse(shared).success).toBe(false);
    expect(TurnSharedGroupRequestSchema.safeParse(fixture).success).toBe(false);
  });

  it("requires distinct messages and a watermark naming the last message", () => {
    for (const history of [
      { ...shared.context.room.history, messages: [] },
      { ...shared.context.room.history, watermark: fixture.conversation_id },
      { ...shared.context.room.history, messages: [message, message] },
      { ...shared.context.room.history, messages: [{ ...message, version: 0 }] },
    ]) expect(TurnSharedGroupRequestSchema.safeParse(withHistory(history)).success).toBe(false);
  });

  it("enforces the serialized Unicode history budget", () => {
    const history = { ...shared.context.room.history, messages: [{ ...message, text: "🌙".repeat(5_000) }] };
    expect(TurnSharedGroupRequestSchema.safeParse(withHistory(history)).success).toBe(true);
    history.messages[0]!.text = "🌙".repeat(6_000);
    expect(TurnSharedGroupRequestSchema.safeParse(withHistory(history)).success).toBe(false);
  });

  it("rejects private context and account tools at the shared boundary", () => {
    for (const input of [
      { ...shared, memory: [] },
      withHistory({ ...shared.context.room.history, private_history: [] }),
      withHistory({ ...shared.context.room.history, messages: [{ ...message, owner_user_id: fixture.turn_id }] }),
      { ...shared, context: { ...shared.context, capabilities: { version: 1, enabled: ["actions"] } } },
    ]) expect(TurnSharedGroupRequestSchema.safeParse(input).success).toBe(false);
  });
});
