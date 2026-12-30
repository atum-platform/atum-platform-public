// @vitest-environment node
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

const OWNER_ID = "42000000-0000-4000-8000-000000000001";
const CONTACT_ID = "42000000-0000-4000-8000-000000000002";
const CONVERSATION_ID = "42000000-0000-4000-8000-000000000010";
const state = vi.hoisted(() => ({
  approved: true,
  rpcCalls: [] as string[],
  rpcArgs: [] as Array<Record<string, unknown>>,
  rpcError: null as unknown,
  /** Row returned by the `contacts` lookup guarding the direct branch. */
  contactRow: null as unknown,
  contactFilters: [] as Array<[string, unknown]>,
  limit: { allowed: true, retryAfterSeconds: 0 },
  limitThrows: false,
}));

vi.mock("server-only", () => ({}));
vi.mock("@/lib/app-registration", async () => ({
  ...await vi.importActual<typeof import("@/lib/app-registration")>("@/lib/app-registration"),
  resolveAppRegistration: async (slug: string) => state.approved
    ? (await import("@/lib/__tests__/registration-fixture")).registrationFixture(slug)
    : { status: "feature_unavailable" },
}));

vi.mock("@/lib/supabase/server", () => ({
  createClient: async () => ({ auth: { getUser: async () => ({ data: { user: { id: OWNER_ID } } }) } }),
}));
vi.mock("@/lib/supabase/service", () => ({
  createServiceRoleClient: () => ({ schema: () => ({
    rpc: async (name: string, args: Record<string, unknown>) => {
      state.rpcCalls.push(name);
      state.rpcArgs.push(args);
      return { data: state.rpcError ? null : CONVERSATION_ID, error: state.rpcError };
    },
    from: () => {
      const chain: Record<string, unknown> = {
        select: () => chain,
        eq: (column: string, value: unknown) => {
          state.contactFilters.push([column, value]);
          return chain;
        },
        maybeSingle: async () => ({ data: state.contactRow }),
      };
      return chain;
    },
  }) }),
}));
vi.mock("@/lib/rate-limit", () => ({ consumeConversationCreate: async () => {
  if (state.limitThrows) throw new Error("down");
  return state.limit;
} }));

import { POST } from "./route";

function request(body: unknown = { specialist: "andy" }) {
  return new Request("https://atum.test/api/conversations", {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify(body),
  });
}

describe("direct conversation authority", () => {
  beforeEach(() => {
    state.approved = true;
    state.rpcCalls = [];
    state.rpcArgs = [];
    state.rpcError = null;
    state.limit = { allowed: true, retryAfterSeconds: 0 };
    state.limitThrows = false;
    state.contactRow = null;
    state.contactFilters = [];
  });

  it("fails closed when the create limiter is unavailable", async () => {
    state.limitThrows = true;
    const response = await POST(request({ contact_user_id: CONTACT_ID }));
    expect(response.status).toBe(503);
    expect(await response.json()).toEqual({ error: "rate_limit_unavailable" });
  });

  it("returns retry-after when create capacity is exhausted", async () => {
    state.limit = { allowed: false, retryAfterSeconds: 77 };
    const response = await POST(request({ contact_user_id: CONTACT_ID }));
    expect(response.status).toBe(429);
    expect(response.headers.get("retry-after")).toBe("77");
  });

  it("rejects a non-string contact id", async () => {
    const response = await POST(request({ contact_user_id: 42 }));
    expect(response.status).toBe(400);
    expect(await response.json()).toEqual({ error: "invalid_contact" });
    expect(state.rpcCalls).toHaveLength(0);
  });

  it("refuses to open a conversation with a stranger who is not a saved contact", async () => {
    const response = await POST(request({ contact_user_id: CONTACT_ID }));
    expect(response.status).toBe(403);
    expect(await response.json()).toEqual({ error: "contact_required" });
    expect(state.rpcCalls).toHaveLength(0);
  });

  it("checks the contact against the session owner, not a body-supplied owner", async () => {
    state.contactRow = { contact_user_id: CONTACT_ID };
    await POST(request({ contact_user_id: CONTACT_ID, owner_user_id: "spoofed" }));
    expect(state.contactFilters).toEqual([
      ["owner_user_id", OWNER_ID],
      ["contact_user_id", CONTACT_ID],
    ]);
  });

  it("creates the direct conversation for a saved contact", async () => {
    state.contactRow = { contact_user_id: CONTACT_ID };
    const response = await POST(request({ contact_user_id: CONTACT_ID }));
    expect(response.status).toBe(201);
    expect(await response.json()).toEqual({ conversation_id: CONVERSATION_ID });
    expect(state.rpcCalls).toEqual(["ensure_direct_conversation"]);
    expect(state.rpcArgs[0]).toEqual({ owner_id: OWNER_ID, contact_id: CONTACT_ID });
  });

  it("reports a create failure rather than a conversation-less success", async () => {
    state.contactRow = { contact_user_id: CONTACT_ID };
    state.rpcError = { message: "boom" };
    const response = await POST(request({ contact_user_id: CONTACT_ID }));
    expect(response.status).toBe(500);
    expect(await response.json()).toEqual({ error: "conversation_create_failed" });
  });

  it("does not take the specialist branch for an unknown specialist", async () => {
    const response = await POST(request({ specialist: "not-a-specialist" }));
    expect(response.status).toBe(400);
    expect(await response.json()).toEqual({ error: "invalid_specialist" });
    expect(state.rpcCalls).toHaveLength(0);
  });
});

describe("registered app conversation authority", () => {
  beforeEach(() => {
    state.approved = true;
    state.rpcCalls = [];
    state.rpcArgs = [];
    state.rpcError = null;
    state.limit = { allowed: true, retryAfterSeconds: 0 };
    state.limitThrows = false;
    process.env.NEXT_PUBLIC_ATUM_ANDY_ACTIONS_ENABLED = "true";
    delete process.env.ATUM_ANDY_CANARY_USER_IDS;
  });
  afterEach(() => {
    delete process.env.NEXT_PUBLIC_ATUM_ANDY_ACTIONS_ENABLED;
    delete process.env.ATUM_ANDY_CANARY_USER_IDS;
  });

  it("rejects a direct conversation when its approved version is withdrawn", async () => {
    state.approved = false;
    const response = await POST(request());
    expect(response.status).toBe(403);
    expect(await response.json()).toEqual({ error: "feature_unavailable" });
    expect(state.rpcCalls).toHaveLength(0);
  });

  it("does not let an old cohort override withdrawn approval", async () => {
    process.env.ATUM_ANDY_CANARY_USER_IDS = OWNER_ID;
    state.approved = false;
    const response = await POST(request());
    expect(response.status).toBe(403);
    expect(state.rpcCalls).toHaveLength(0);
  });

  it("creates for an authenticated owner without a separate cohort", async () => {
    const response = await POST(request());
    expect(response.status).toBe(200);
    expect(state.rpcCalls).toEqual(["ensure_user_specialist_conversation"]);
  });
});
