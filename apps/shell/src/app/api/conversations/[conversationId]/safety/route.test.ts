// @vitest-environment node
import { beforeEach, describe, expect, it, vi } from "vitest";

const state = vi.hoisted(() => ({
  user: { id: "11111111-1111-4111-8111-111111111111" } as { id: string } | null,
  rpcData: { blocked: true } as unknown,
  rpcError: null as { code?: string; message?: string } | null,
  calls: [] as Array<{ name: string; args: Record<string, unknown> }>,
}));

vi.mock("server-only", () => ({}));
vi.mock("@/lib/supabase/server", () => ({
  createClient: async () => ({ auth: { getUser: async () => ({ data: { user: state.user } }) } }),
}));
vi.mock("@/lib/supabase/service", () => ({
  createServiceRoleClient: () => ({
    schema: () => ({
      rpc: async (name: string, args: Record<string, unknown>) => {
        state.calls.push({ name, args });
        return { data: state.rpcData, error: state.rpcError };
      },
    }),
  }),
}));

import { POST } from "./route";

const conversationId = "22222222-2222-4222-8222-222222222222";
const context = { params: Promise.resolve({ conversationId }) };

function request(body: unknown) {
  return new Request("http://atum.test", {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify(body),
  });
}

describe("conversation safety route", () => {
  beforeEach(() => {
    state.user = { id: "11111111-1111-4111-8111-111111111111" };
    state.rpcData = { blocked: true };
    state.rpcError = null;
    state.calls = [];
  });

  it("requires an authenticated Atum user", async () => {
    state.user = null;
    expect((await POST(request({ action: "block", blocked: true }), context)).status).toBe(401);
    expect(state.calls).toHaveLength(0);
  });

  it("derives block ownership from the session", async () => {
    const response = await POST(request({ action: "block", blocked: true }), context);
    expect(response.status).toBe(200);
    expect(state.calls).toEqual([{
      name: "set_conversation_block",
      args: {
        actor_user_id: state.user!.id,
        target_conversation_id: conversationId,
        should_block: true,
      },
    }, {
      name: "broadcast_anonymous_safety_state",
      args: { target_conversation_id: conversationId },
    }]);
  });

  it("defaults reports to transactional auto-block", async () => {
    state.rpcData = { report_id: "44444444-4444-4444-8444-444444444444", blocked: true };
    const reportId = "33333333-3333-4333-8333-333333333333";
    const response = await POST(request({
      action: "report",
      client_report_id: reportId,
      reason: "unsafe",
    }), context);
    expect(response.status).toBe(201);
    expect(state.calls[0]).toEqual({
      name: "report_conversation",
      args: {
        actor_user_id: state.user!.id,
        target_conversation_id: conversationId,
        requested_report_id: reportId,
        report_reason: "unsafe",
        report_note: null,
        target_message_id: null,
        auto_block: true,
      },
    });
    expect(state.calls[1]).toEqual({
      name: "broadcast_anonymous_safety_state",
      args: { target_conversation_id: conversationId },
    });
  });

  it("rejects invalid report evidence before the RPC", async () => {
    const response = await POST(request({
      action: "report",
      client_report_id: crypto.randomUUID(),
      reason: "identity_guess",
    }), context);
    expect(response.status).toBe(400);
    expect(state.calls).toHaveLength(0);
  });

  it("maps report-key conflicts to a stable 409", async () => {
    state.rpcData = null;
    state.rpcError = { code: "23505", message: "duplicate key" };
    const response = await POST(request({
      action: "report",
      client_report_id: crypto.randomUUID(),
      reason: "spam",
    }), context);
    expect(response.status).toBe(409);
    expect(await response.json()).toEqual({ error: "idempotency_conflict" });
  });
});
