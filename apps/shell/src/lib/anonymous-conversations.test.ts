import assert from "node:assert/strict";
import test from "node:test";
import {
  serializeAnonymousConversation,
  serializeAnonymousMessage,
  type AnonymousMessageSource,
} from "./anonymous-conversations.ts";

const aliceId = "11111111-1111-4111-8111-111111111111";
const bobId = "22222222-2222-4222-8222-222222222222";
const conversationId = "33333333-3333-4333-8333-333333333333";
const participants = [
  { user_id: aliceId, anon_key: "p1" },
  { user_id: bobId, anon_key: "p2" },
];

function source(overrides: Partial<AnonymousMessageSource> = {}): AnonymousMessageSource {
  return {
    id: "44444444-4444-4444-8444-444444444444",
    conversation_id: conversationId,
    sender_type: "user",
    sender_id: bobId,
    content: "Hello",
    kind: "text",
    payload: null,
    metadata: {
      locale: "vi",
      assistant_of: bobId,
      handle: "secret-handle",
      avatar: "https://identity.example/avatar.png",
      display_name: "Real Person",
    },
    created_at: "2026-08-03T01:00:00.000Z",
    recalled_at: null,
    reply_to_message_id: null,
    forwarded_from_message_id: null,
    ...overrides,
  };
}

test("anonymous message serialization is an exact identity-free allowlist", () => {
  const serialized = serializeAnonymousMessage(source(), aliceId, participants);
  assert.deepEqual(Object.keys(serialized).sort(), [
    "content",
    "conversation_id",
    "created_at",
    "id",
    "is_self",
    "kind",
    "recalled_at",
    "reply_to_message_id",
    "sender_key",
  ]);
  assert.equal(serialized.sender_key, "p2");
  assert.equal(serialized.is_self, false);

  const wire = JSON.stringify(serialized);
  for (const forbidden of [aliceId, bobId, "secret-handle", "identity.example", "Real Person", "assistant_of", "sender_id", "user_id"]) {
    assert.equal(wire.includes(forbidden), false, `wire projection must omit ${forbidden}`);
  }
});

test("anonymous conversation serialization filters the viewer's cleared history", () => {
  const serialized = serializeAnonymousConversation({
    conversation: {
      id: conversationId,
      mode: "anonymous",
      policy_id: "anonymous.match.v1",
      created_at: "2026-08-03T00:00:00.000Z",
      updated_at: "2026-08-03T03:00:00.000Z",
    },
    viewerUserId: aliceId,
    participants,
    messages: [
      source({ id: "55555555-5555-4555-8555-555555555555", created_at: "2026-08-03T01:00:00.000Z" }),
      source({ id: "66666666-6666-4666-8666-666666666666", sender_id: aliceId, created_at: "2026-08-03T03:00:00.000Z" }),
    ],
    viewerState: {
      muted_at: "2026-08-03T02:00:00.000Z",
      cleared_at: "2026-08-03T02:00:00.000Z",
      blocked_by_viewer: true,
      has_any_block: true,
    },
  });

  assert.equal(serialized.messages.length, 1);
  assert.equal(serialized.messages[0]!.is_self, true);
  assert.deepEqual(serialized.state, {
    muted: true,
    cleared_at: "2026-08-03T02:00:00.000Z",
    blocked_by_me: true,
    can_send: false,
  });
  assert.equal(JSON.stringify(serialized).includes(bobId), false);
});

test("anonymous serializer fails closed on AI, payload, or missing pseudonyms", () => {
  assert.throws(() => serializeAnonymousMessage(source({ sender_type: "assistant" }), aliceId, participants), /invalid_anonymous_message/);
  assert.throws(() => serializeAnonymousMessage(source({ payload: { url: "https://private.example" } }), aliceId, participants), /invalid_anonymous_message/);
  assert.throws(() => serializeAnonymousMessage(source(), aliceId, [{ user_id: aliceId, anon_key: "p1" }]), /invalid_anonymous_participant/);
});
