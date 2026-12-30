import assert from "node:assert/strict";
import test from "node:test";

import {
  conversationCreationResponse,
  conversationRequestFingerprint,
} from "./conversation-provider.ts";

const firstUser = "10000000-0000-4000-8000-000000000001";
const secondUser = "20000000-0000-4000-8000-000000000002";
const conversationId = "30000000-0000-4000-8000-000000000003";
const request = {
  protocol: 0 as const,
  idempotency_key: "match-001",
  external_ref: { type: "match.mutual", id: "moon-match-001" },
  participants: [{ user_id: firstUser }, { user_id: secondUser }],
  mode: "anonymous" as const,
  policy_id: "anonymous.match.v1",
  metadata: { occurred_at: "2026-08-03T00:00:00.000Z" },
};

test("fingerprint is stable across participant ordering and event timestamps", () => {
  const first = conversationRequestFingerprint("00000000-0000-4000-8000-000000000002", request);
  const replay = conversationRequestFingerprint("00000000-0000-4000-8000-000000000002", {
    ...request,
    participants: [...request.participants].reverse(),
    metadata: { occurred_at: "2026-08-03T00:01:00.000Z" },
  });
  assert.match(first, /^[0-9a-f]{64}$/);
  assert.equal(replay, first);
});

test("response is strict, URL-free, and marks replay state", () => {
  const response = conversationCreationResponse(request, {
    result_status: "replayed",
    result_event_id: "40000000-0000-4000-8000-000000000004",
    result_conversation_id: conversationId,
    result_created_at: "2026-08-03T00:00:01.000Z",
    result_retry_after_seconds: null,
  });
  assert.deepEqual(response, {
    protocol: 0,
    conversation_id: conversationId,
    external_ref: request.external_ref,
    mode: "anonymous",
    policy_id: "anonymous.match.v1",
    created_at: "2026-08-03T00:00:01.000Z",
    replayed: true,
  });
  assert.equal("deep_link" in response, false);
});
