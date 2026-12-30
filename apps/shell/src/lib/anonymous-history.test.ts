import assert from "node:assert/strict";
import test from "node:test";

import { projectAnonymousHistory, type AnonymousHistoryRow } from "./anonymous-history.ts";

function row(id: string, createdAt: string): AnonymousHistoryRow {
  return {
    id,
    conversation_id: "10000000-0000-4000-8000-000000000001",
    sender_key: "p1",
    is_self: false,
    content: id,
    kind: "text",
    created_at: createdAt,
    recalled_at: null,
    reply_to_message_id: null,
    reply_sender_key: null,
    reply_is_self: null,
    reply_content: null,
    reply_recalled_at: null,
  };
}

test("history projection converts database-descending pages to client-ascending order", () => {
  const messages = projectAnonymousHistory([
    row("newer", "2026-08-03T00:01:00.000Z"),
    row("older", "2026-08-03T00:00:00.000Z"),
  ]);
  assert.deepEqual(messages.map((message) => message.id), ["older", "newer"]);
});

test("history projection is an exact identity-free allowlist with safe reply context", () => {
  const messages = projectAnonymousHistory([{
    ...row("reply", "2026-08-03T00:01:00.000Z"),
    reply_to_message_id: "original",
    reply_sender_key: "p2",
    reply_is_self: true,
    reply_content: "quoted",
  }]);
  assert.deepEqual(Object.keys(messages[0]!).sort(), [
    "content", "conversation_id", "created_at", "id", "is_self", "kind",
    "recalled_at", "reply", "reply_to_message_id", "sender_key",
  ]);
  assert.deepEqual(messages[0]!.reply, {
    id: "original",
    sender_key: "p2",
    is_self: true,
    content: "quoted",
    recalled_at: null,
  });
});
