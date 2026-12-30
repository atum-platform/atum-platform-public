// @vitest-environment node
import { beforeEach, describe, expect, it, vi } from "vitest";

const userId = "33333333-3333-4333-8333-333333333333";
const conversationId = "44444444-4444-4444-8444-444444444444";
const messageId = "55555555-5555-4555-8555-555555555555";
const sessionId = "66666666-6666-4666-8666-666666666666";
const requestId = "77777777-7777-4777-8777-777777777777";
const otherUserId = "88888888-8888-4888-8888-888888888888";
const replyId = "99999999-9999-4999-8999-999999999999";
const hexConversationId = "44444444-abcd-4444-8444-abcdef444444";
const hexMessageId = "55555555-abcd-4555-8555-abcdef555555";
const hexReplyId = "99999999-abcd-4999-8999-abcdef999999";
const legacyMentionContent = "@Lan hello";
const databaseError = { data: null, error: { code: "08006", message: "connection failure" } };

type QueryResult = { data: unknown; error: { code: string; message: string } | null };

const state = vi.hoisted(() => ({
  open: vi.fn(),
  listSessions: vi.fn(),
  viewSession: vi.fn(),
  dispatch: vi.fn(),
  insertMessage: vi.fn(),
  enqueueMention: vi.fn(),
  queries: {} as Record<string, QueryResult[]>,
  deletedSourceMessageIds: [] as string[],
  updatedMetadata: null as Record<string, unknown> | null,
  messageContainsCalls: [] as Array<Record<string, unknown>>,
  rpcCalls: [] as Array<{ name: string; args: Record<string, unknown> }>,
  rateLimitResponses: [] as QueryResult[],
  addressedError: null as { message: string } | null,
}));

function messageRow(
  content: unknown,
  metadata: Record<string, unknown> = { client_message_id: messageId, locale: "vi" },
  replyToMessageId: string | null = null,
  ids: { id?: string; conversation_id?: string } = {},
) {
  return {
    id: ids.id ?? messageId,
    conversation_id: ids.conversation_id ?? conversationId,
    sender_type: "user",
    sender_id: userId,
    content,
    kind: "text",
    payload: {},
    metadata,
    created_at: "2026-08-12T04:00:00Z",
    recalled_at: null,
    reply_to_message_id: replyToMessageId,
    forwarded_from_message_id: null,
  };
}

function postMessage(body: Record<string, unknown> = {}) {
  return POST(new Request("http://atum.test/api/messages", {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({
      conversation_id: conversationId, client_message_id: messageId, content: "Mở trình duyệt", ...body,
    }),
  }));
}

function legacyMentionParticipants() {
  return [
    { participant_type: "user", user_id: userId },
    { participant_type: "user", user_id: otherUserId },
  ];
}

vi.mock("server-only", () => ({}));
vi.mock("next/server", async (importOriginal) => ({
  ...(await importOriginal<typeof import("next/server")>()),
  after: vi.fn(),
}));
vi.mock("@/lib/supabase/server", () => ({
  createClient: async () => ({
    auth: { getUser: async () => ({ data: { user: { id: userId } } }) },
    schema: () => ({ rpc: state.enqueueMention }),
  }),
}));
vi.mock("@/lib/specialists/dispatch", () => ({ dispatchSpecialistSourceMessage: state.dispatch }));
vi.mock("@/lib/supabase/service", () => ({
  createServiceRoleClient: () => ({
    schema: () => ({
      rpc: async (name: string, args: Record<string, unknown>) => {
        state.rpcCalls.push({ name, args });
        if (name === "conversation_has_block") return { data: false, error: null };
        if (name === "check_rate_limit") {
          return state.rateLimitResponses.shift()
            ?? { data: { allowed: true, remaining: 28, retry_after_seconds: 60 }, error: null };
        }
        if (name === "desktop_enqueue_addressed_message") {
          return { data: state.addressedError ? null : { message: { id: messageId }, replayed: false }, error: state.addressedError };
        }
        return { data: null, error: null };
      },
      from: (table: string) => {
        if (table === "agent_session_requests") {
          throw new Error("agent_session_requests is revoked from service_role");
        }
        let operation: "select" | "insert" | "update" | "delete" = "select";
        let columns = "";
        let inserted: Record<string, unknown> | null = null;
        let updated: Record<string, unknown> | null = null;
        const chain = {
          error: null,
          select: (value: string) => { columns = value; return chain; },
          eq: (column: string, value: unknown) => {
            if (table === "specialist_turn_jobs" && column === "source_message_id" && typeof value === "string") {
              state.deletedSourceMessageIds.push(value);
            }
            return chain;
          },
          is: () => chain,
          in: () => chain,
          contains: (column: string, value: unknown) => {
            if (table === "messages" && column === "metadata" && value && typeof value === "object") {
              state.messageContainsCalls.push(value as Record<string, unknown>);
            }
            return chain;
          },
          insert: (value: Record<string, unknown>) => {
            operation = "insert";
            inserted = value;
            state.insertMessage(value);
            return chain;
          },
          update: (value: Record<string, unknown>) => { operation = "update"; updated = value; return chain; },
          delete: () => { operation = "delete"; return chain; },
          then: (resolve: (result: QueryResult) => unknown) =>
            Promise.resolve(state.queries[`${table}:list`]?.shift() ?? { data: [], error: null }).then(resolve),
          maybeSingle: async () => {
            const key = table === "messages" && columns === "id" ? "reply" : table;
            const response = state.queries[key]?.shift();
            if (response) return response;
            if (table === "conversation_participants") return { data: { id: "membership" }, error: null };
            if (table === "conversations") return { data: { mode: "normal" }, error: null };
            return { data: null, error: null };
          },
          single: async () => {
            const response = state.queries[`${table}:${operation}`]?.shift();
            if (response) return response;
            const metadata = operation === "update"
              ? updated?.metadata as Record<string, unknown>
              : { client_message_id: messageId, locale: "vi", specialist_dispatch: { specialist: "troly", state: "pending" } };
            if (operation === "update") state.updatedMetadata = metadata;
            return {
              data: messageRow(inserted?.content ?? "Mở trình duyệt", metadata),
              error: null,
            };
          },
        };
        return chain;
      },
    }),
  }),
}));

import { POST } from "./route";

describe("message route POST", () => {
  beforeEach(() => {
    process.env.ATUM_AGENT_SESSIONS_ENABLED = "true";
    process.env.ATUM_ACTIONS_ENABLED = "true";
    process.env.ATUM_DEVICES_ENABLED = "true";
    process.env.ATUM_ACTION_OWNER_USER_IDS = userId;
    state.open.mockReset().mockResolvedValue({ status: "ok", session_id: sessionId, request_id: requestId });
    state.listSessions.mockReset().mockResolvedValue([]);
    state.viewSession.mockReset().mockResolvedValue(null);
    state.dispatch.mockReset();
    state.insertMessage.mockReset();
    state.enqueueMention.mockReset();
    state.queries = {};
    state.deletedSourceMessageIds = [];
    state.updatedMetadata = null;
    state.messageContainsCalls = [];
    state.rpcCalls = [];
    state.rateLimitResponses = [];
    state.addressedError = null;
  });

  it("accepts the explicit carrier without falling through to legacy text parsing", async () => {
    const assistantId = "88888888-8888-4888-8888-888888888888";
    const response = await POST(new Request("http://atum.test/api/messages", {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({
        conversation_id: conversationId,
        client_message_id: messageId,
        content: "@Lan cho tôi một bản tóm tắt",
        locale: "vi",
        mentions: {
          contract: "atum.addressed-mentions/1",
          targets: [{ target: { type: "assistant", id: assistantId }, revision: 3, start_offset: 0, end_offset: 4 }],
        },
      }),
    }));

    expect(response.status).toBe(201);
    const enqueue = state.rpcCalls.find((call) => call.name === "desktop_enqueue_addressed_message");
    expect(enqueue?.args).toMatchObject({ actor_user_id: userId, target_mentions: {
      contract: "atum.addressed-mentions/1",
      targets: [{ target: { type: "assistant", id: assistantId }, revision: 3, start_offset: 0, end_offset: 4 }],
    } });
    expect(state.open).not.toHaveBeenCalled();
  });

  it("rejects specialists before rate charging and maps permanent addressed errors", async () => {
    const specialist = await POST(new Request("http://atum.test/api/messages", {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({
        conversation_id: conversationId, client_message_id: messageId, content: "@expert hello", locale: "en",
        mentions: { contract: "atum.addressed-mentions/1", targets: [
          { target: { type: "specialist", id: "expert" }, revision: 1, start_offset: 0, end_offset: 7 },
        ] },
      }),
    }));
    expect(specialist.status).toBe(400);
    expect(await specialist.json()).toEqual({ error: "unsupported_target" });
    expect(state.rpcCalls.map((call) => call.name)).not.toContain("check_rate_limit");

    state.rpcCalls = [];
    state.addressedError = { message: "stale_assistant" };
    const stale = await POST(new Request("http://atum.test/api/messages", {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({
        conversation_id: conversationId, client_message_id: messageId, content: "@Lan hello", locale: "en",
        mentions: { contract: "atum.addressed-mentions/1", targets: [
          { target: { type: "assistant", id: "88888888-8888-4888-8888-888888888888" }, revision: 1, start_offset: 0, end_offset: 4 },
        ] },
      }),
    }));
    expect(stale.status).toBe(400);
    expect(await stale.json()).toEqual({ error: "stale_assistant" });
  });

  it("treats mentions:null as ordinary and permits mention:null beside an addressed carrier", async () => {
    const assistantId = "88888888-8888-4888-8888-888888888888";
    const addressed = await POST(new Request("http://atum.test/api/messages", {
      method: "POST", headers: { "content-type": "application/json" },
      body: JSON.stringify({
        conversation_id: conversationId, client_message_id: messageId, content: "@Lan hello", locale: "en", mention: null,
        mentions: { contract: "atum.addressed-mentions/1", targets: [
          { target: { type: "assistant", id: assistantId }, revision: 1, start_offset: 0, end_offset: 4 },
        ] },
      }),
    }));
    expect(addressed.status).toBe(201);
    expect(state.rpcCalls.map((call) => call.name)).not.toContain("check_rate_limit");

    state.rpcCalls = [];
    const ordinary = await POST(new Request("http://atum.test/api/messages", {
      method: "POST", headers: { "content-type": "application/json" },
      body: JSON.stringify({ conversation_id: conversationId, client_message_id: messageId, content: "hello", locale: "en", mentions: null }),
    }));
    expect(ordinary.status).toBe(201);
    expect(state.rpcCalls.map((call) => call.name)).not.toContain("desktop_enqueue_addressed_message");
  });

  it.each([
    ["conversation_participants", {}],
    ["conversations", {}],
    ["reply", { reply_to_message_id: replyId }],
    ["conversation_participants:list", {}],
    ["handles:list", {}],
  ] as const)("stops before sending when the %s read fails", async (query, body) => {
    if (query === "handles:list") {
      state.queries["conversation_participants:list"] = [{ data: legacyMentionParticipants(), error: null }];
    }
    state.queries[query] = [databaseError];

    const response = await postMessage({ content: legacyMentionContent, ...body });

    expect(response.status).toBe(500);
    expect(await response.json()).toEqual({ error: "message_failed" });
    expect(state.insertMessage).not.toHaveBeenCalled();
    expect(state.enqueueMention).not.toHaveBeenCalled();
    expect(state.rpcCalls.map((call) => call.name)).not.toContain("check_rate_limit");
  });

  it.each([
    ["conversation_participants", {}, 403, "forbidden"],
    ["conversations", {}, 403, "forbidden"],
    ["reply", { reply_to_message_id: replyId }, 400, "invalid_reply_target"],
  ] as const)("preserves the response for a genuinely absent %s row", async (query, body, status, error) => {
    state.queries[query] = [{ data: null, error: null }];

    const response = await postMessage(body);

    expect(response.status).toBe(status);
    expect(await response.json()).toEqual({ error });
    expect(state.insertMessage).not.toHaveBeenCalled();
  });

  it("replays a message on retry after an idempotency lookup fails before insert", async () => {
    const existing = messageRow("Mở trình duyệt");
    state.queries.messages = [databaseError, { data: existing, error: null }];

    const failed = await postMessage();
    expect(failed.status).toBe(500);
    expect(await failed.json()).toEqual({ error: "message_failed" });

    const retry = await postMessage();
    expect(retry.status).toBe(200);
    expect(await retry.json()).toEqual({ message: existing });
    expect(state.insertMessage).not.toHaveBeenCalled();
    expect(state.open).not.toHaveBeenCalled();
  });

  it.each([false, true])("recovers from an insert race with readback failure = %s", async (failReadback) => {
    const existing = messageRow("Mở trình duyệt");
    const found = { data: existing, error: null };
    state.queries.messages = [
      { data: null, error: null },
      ...(failReadback ? [databaseError] : []),
      found,
    ];
    state.queries["messages:insert"] = [{ data: null, error: { code: "23505", message: "duplicate key" } }];

    let response = await postMessage();
    if (failReadback) {
      expect(response.status).toBe(500);
      expect(await response.json()).toEqual({ error: "message_failed" });
      response = await postMessage();
    }
    expect(response.status).toBe(200);
    expect(await response.json()).toEqual({ message: existing });
    expect(state.insertMessage).toHaveBeenCalledTimes(1);
    expect(state.open).not.toHaveBeenCalled();
  });

  it("returns the existing conflict response for a different body after a healthy lookup", async () => {
    state.queries.messages = [{ data: messageRow("different content"), error: null }];

    const response = await postMessage();

    expect(response.status).toBe(409);
    expect(await response.json()).toEqual({ error: "idempotency_conflict" });
    expect(state.insertMessage).not.toHaveBeenCalled();
  });

  it.each([false, true])("returns the legacy mention job with readback failure = %s", async (failReadback) => {
    const message = messageRow(legacyMentionContent);
    const participants = { data: legacyMentionParticipants(), error: null };
    const handles = { data: [{ user_id: otherUserId, assistant_name: "Lan" }], error: null };
    state.queries["conversation_participants:list"] = [participants, participants];
    state.queries["handles:list"] = [handles, handles];
    state.queries.messages = [
      { data: null, error: null },
      ...(failReadback ? [{ data: message, error: null }] : []),
    ];
    state.queries["messages:select"] = [
      ...(failReadback ? [databaseError] : []),
      { data: message, error: null },
    ];
    state.rateLimitResponses = [
      { data: { allowed: true, remaining: 0, retry_after_seconds: 60 }, error: null },
      { data: { allowed: false, remaining: 0, retry_after_seconds: 60 }, error: null },
    ];
    state.enqueueMention
      .mockResolvedValueOnce({ data: { message_id: messageId, job_id: requestId, created: true }, error: null })
      .mockResolvedValueOnce({ data: { message_id: messageId, job_id: requestId, created: false }, error: null });

    let response = await postMessage({ content: legacyMentionContent });
    if (failReadback) {
      expect(response.status).toBe(500);
      expect(await response.json()).toEqual({ error: "message_failed" });
      response = await postMessage({ content: legacyMentionContent });
      expect(state.enqueueMention).toHaveBeenCalledTimes(2);
      expect(state.enqueueMention.mock.calls[1]).toEqual(state.enqueueMention.mock.calls[0]);
    }

    expect(response.status).toBe(failReadback ? 200 : 201);
    expect(await response.json()).toEqual({
      message,
      mention_job: { id: requestId, state: "pending", agent: "binh-minh", revision: 0 },
    });
    expect(state.rpcCalls.filter((call) => call.name === "check_rate_limit")).toHaveLength(1);
    expect(state.enqueueMention).toHaveBeenCalledWith("enqueue_mention_message", expect.objectContaining({
      target_message_id: messageId, target_owner_user_id: otherUserId,
    }));
    expect(state.insertMessage).not.toHaveBeenCalled();
  });

  it("stops before mention rate charging when the legacy mention idempotency lookup fails", async () => {
    state.queries["conversation_participants:list"] = [{ data: legacyMentionParticipants(), error: null }];
    state.queries["handles:list"] = [{ data: [{ user_id: otherUserId, assistant_name: "Lan" }], error: null }];
    state.queries.messages = [databaseError];

    const response = await postMessage({ content: legacyMentionContent });

    expect(response.status).toBe(500);
    expect(await response.json()).toEqual({ error: "message_failed" });
    expect(state.enqueueMention).not.toHaveBeenCalled();
    expect(state.rpcCalls.map((call) => call.name)).not.toContain("check_rate_limit");
  });

  it("canonicalizes uppercase hex UUID inputs so legacy mention replay matches stored rows and avoids quota replay 429", async () => {
    expect(hexMessageId.toUpperCase()).not.toBe(hexMessageId);
    expect(hexConversationId.toUpperCase()).not.toBe(hexConversationId);
    expect(hexReplyId.toUpperCase()).not.toBe(hexReplyId);

    const message = messageRow(
      legacyMentionContent,
      { client_message_id: hexMessageId, locale: "vi" },
      hexReplyId,
      { id: hexMessageId, conversation_id: hexConversationId },
    );
    const participants = { data: legacyMentionParticipants(), error: null };
    const handles = { data: [{ user_id: otherUserId, assistant_name: "Lan" }], error: null };
    state.queries["conversation_participants:list"] = [participants, participants];
    state.queries["handles:list"] = [handles, handles];
    state.queries.reply = [
      { data: { id: hexReplyId }, error: null },
      { data: { id: hexReplyId }, error: null },
    ];
    state.queries.messages = [
      { data: null, error: null },
      { data: null, error: null },
      { data: null, error: null },
      { data: message, error: null },
    ];
    state.queries["messages:select"] = [databaseError];
    state.rateLimitResponses = [
      { data: { allowed: true, remaining: 0, retry_after_seconds: 60 }, error: null },
      { data: { allowed: false, remaining: 0, retry_after_seconds: 60 }, error: null },
    ];
    state.enqueueMention
      .mockResolvedValueOnce({ data: { message_id: hexMessageId, job_id: requestId, created: true }, error: null })
      .mockResolvedValueOnce({ data: { message_id: hexMessageId, job_id: requestId, created: false }, error: null });

    const uppercaseBody = {
      conversation_id: hexConversationId.toUpperCase(),
      client_message_id: hexMessageId.toUpperCase(),
      content: legacyMentionContent,
      reply_to_message_id: hexReplyId.toUpperCase(),
    };

    const failed = await postMessage(uppercaseBody);
    expect(failed.status).toBe(500);
    expect(await failed.json()).toEqual({ error: "message_failed" });

    const retry = await postMessage(uppercaseBody);
    expect(retry.status).toBe(200);
    expect(await retry.json()).toEqual({
      message,
      mention_job: { id: requestId, state: "pending", agent: "binh-minh", revision: 0 },
    });
    expect(state.messageContainsCalls).toEqual([
      { client_message_id: hexMessageId.toUpperCase() },
      { client_message_id: hexMessageId },
      { client_message_id: hexMessageId.toUpperCase() },
      { client_message_id: hexMessageId },
    ]);
    expect(state.enqueueMention).toHaveBeenCalledTimes(2);
    expect(state.enqueueMention).toHaveBeenNthCalledWith(2, "enqueue_mention_message", expect.objectContaining({
      target_message_id: hexMessageId,
      target_conversation_id: hexConversationId,
      target_reply_to_message_id: hexReplyId,
    }));
    expect(state.rpcCalls.filter((call) => call.name === "check_rate_limit")).toHaveLength(1);
    expect(state.insertMessage).not.toHaveBeenCalled();
  });

  it("canonicalizes uppercase hex reply_to_message_id with lowercase client_message_id on legacy mention replay", async () => {
    const message = messageRow(
      legacyMentionContent,
      { client_message_id: hexMessageId, locale: "vi" },
      hexReplyId,
      { id: hexMessageId, conversation_id: hexConversationId },
    );
    const participants = { data: legacyMentionParticipants(), error: null };
    const handles = { data: [{ user_id: otherUserId, assistant_name: "Lan" }], error: null };
    state.queries["conversation_participants:list"] = [participants, participants];
    state.queries["handles:list"] = [handles, handles];
    state.queries.reply = [
      { data: { id: hexReplyId }, error: null },
      { data: { id: hexReplyId }, error: null },
    ];
    state.queries.messages = [
      { data: null, error: null },
      { data: message, error: null },
    ];
    state.queries["messages:select"] = [databaseError];
    state.rateLimitResponses = [
      { data: { allowed: true, remaining: 0, retry_after_seconds: 60 }, error: null },
      { data: { allowed: false, remaining: 0, retry_after_seconds: 60 }, error: null },
    ];
    state.enqueueMention
      .mockResolvedValueOnce({ data: { message_id: hexMessageId, job_id: requestId, created: true }, error: null })
      .mockResolvedValueOnce({ data: { message_id: hexMessageId, job_id: requestId, created: false }, error: null });

    const body = {
      conversation_id: hexConversationId,
      client_message_id: hexMessageId,
      content: legacyMentionContent,
      reply_to_message_id: hexReplyId.toUpperCase(),
    };

    const failed = await postMessage(body);
    expect(failed.status).toBe(500);

    const retry = await postMessage(body);
    expect(retry.status).toBe(200);
    expect(await retry.json()).toEqual({
      message,
      mention_job: { id: requestId, state: "pending", agent: "binh-minh", revision: 0 },
    });
    expect(state.rpcCalls.filter((call) => call.name === "check_rate_limit")).toHaveLength(1);
  });

  it("replays a pre-upgrade ordinary message stored with an uppercase client_message_id before checking lowercase", async () => {
    const preUpgradeRow = messageRow(
      "Mở trình duyệt",
      { client_message_id: hexMessageId.toUpperCase(), locale: "vi" },
      null,
      { id: hexMessageId, conversation_id: hexConversationId },
    );
    state.queries.messages = [
      { data: preUpgradeRow, error: null },
    ];

    const response = await postMessage({
      conversation_id: hexConversationId.toUpperCase(),
      client_message_id: hexMessageId.toUpperCase(),
      content: "Mở trình duyệt",
    });

    expect(response.status).toBe(200);
    expect(await response.json()).toEqual({ message: preUpgradeRow });
    expect(state.messageContainsCalls).toEqual([
      { client_message_id: hexMessageId.toUpperCase() },
    ]);
    expect(state.insertMessage).not.toHaveBeenCalled();
  });

  it("fails closed when the canonical lowercase fallback lookup errors after an exact uppercase miss", async () => {
    state.queries.messages = [
      { data: null, error: null },
      databaseError,
    ];

    const response = await postMessage({
      conversation_id: hexConversationId.toUpperCase(),
      client_message_id: hexMessageId.toUpperCase(),
      content: "Mở trình duyệt",
    });

    expect(response.status).toBe(500);
    expect(await response.json()).toEqual({ error: "message_failed" });
    expect(state.messageContainsCalls).toEqual([
      { client_message_id: hexMessageId.toUpperCase() },
      { client_message_id: hexMessageId },
    ]);
    expect(state.insertMessage).not.toHaveBeenCalled();
  });

  it("replays a completed hosted Trợ lý message as 200", async () => {
    const completedRow = messageRow("Mở trình duyệt", {
      client_message_id: messageId,
      locale: "vi",
      specialist_dispatch: { specialist: "troly", state: "completed" },
    });
    state.queries.messages = [{ data: completedRow, error: null }];

    const response = await postMessage();

    expect(response.status).toBe(200);
    expect(await response.json()).toEqual({ message: completedRow });
    expect(state.insertMessage).not.toHaveBeenCalled();
  });

  it("replays a failed hosted Trợ lý message as 200", async () => {
    const failedRow = messageRow("Mở trình duyệt", {
      client_message_id: messageId,
      locale: "vi",
      specialist_dispatch: { specialist: "troly", state: "failed", error_code: "lease_expired" },
    });
    state.queries.messages = [{ data: failedRow, error: null }];

    const response = await postMessage();

    expect(response.status).toBe(200);
    expect(await response.json()).toEqual({ message: failedRow });
    expect(state.insertMessage).not.toHaveBeenCalled();
  });
});
