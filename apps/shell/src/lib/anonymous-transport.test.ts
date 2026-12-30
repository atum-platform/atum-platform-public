import assert from "node:assert/strict";
import test from "node:test";

import { anonymousMessageToChat, anonymousReplyToQuote, type AnonymousMessageWire } from "./anonymous-transport.ts";

const wire: AnonymousMessageWire = {
  id: "10000000-0000-4000-8000-000000000001",
  conversation_id: "20000000-0000-4000-8000-000000000001",
  sender_key: "p1",
  content: "hello",
  kind: "text",
  created_at: "2026-08-03T00:00:00.000Z",
  recalled_at: null,
  reply_to_message_id: null,
};

test("anonymous wire messages map self to the local viewer only", () => {
  const mapped = anonymousMessageToChat(wire, "viewer-user-id", "p1");
  assert.equal(mapped.sender_id, "viewer-user-id");
  assert.equal(mapped.sender_type, "human");
  assert.deepEqual(mapped.metadata, {});
  assert.equal("user_id" in mapped, false);
  assert.equal("sender_key" in mapped, false);
});

test("anonymous peer messages retain only their room-local sender key", () => {
  const mapped = anonymousMessageToChat(wire, "viewer-user-id", "p2");
  assert.equal(mapped.sender_id, "p1");
});

test("viewer-specific history is_self overrides sender-key inference", () => {
  const mapped = anonymousMessageToChat({ ...wire, is_self: false }, "viewer-user-id", "p1");
  assert.equal(mapped.sender_id, "p1");
});

test("anonymous reply previews retain only viewer-safe sender identity", () => {
  const quote = anonymousReplyToQuote({
    ...wire,
    reply_to_message_id: "30000000-0000-4000-8000-000000000001",
    reply: {
      id: "30000000-0000-4000-8000-000000000001",
      sender_key: "p2",
      is_self: false,
      content: "quoted",
      recalled_at: null,
    },
  }, "viewer-user-id", "p1");
  assert.deepEqual(quote, {
    id: "30000000-0000-4000-8000-000000000001",
    sender_id: "p2",
    content: "quoted",
    recalled_at: null,
  });
});
