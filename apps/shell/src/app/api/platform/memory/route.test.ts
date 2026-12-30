// @vitest-environment node
import { beforeEach, describe, expect, it, vi } from "vitest";

const ANDY_APP_ID = "00000000-0000-4000-8000-000000000003";
const OWNER_ID = "11111111-1111-4111-8111-111111111111";
const STRANGER_ID = "22222222-2222-4222-8222-222222222222";

const state = vi.hoisted(() => ({
  /** Slug of the app the presented credential authenticates as, or null. */
  authenticatedSlug: "andy" as string | null,
  /** The only user-to-app relationships the fake database knows about. */
  bindings: [{ appId: "00000000-0000-4000-8000-000000000003", userId: "11111111-1111-4111-8111-111111111111" }],
  entries: [] as Record<string, unknown>[],
  rpcCalls: [] as { name: string; args: Record<string, unknown> }[],
  activeProtocolVersion: 0,
  activeVersionPinned: true,
  conformanceStatus: "passed" as "passed" | "failed",
}));

vi.mock("server-only", () => ({}));
vi.mock("@/lib/app-credential-auth", () => ({
  authenticateInboundApp: async (_service: unknown, bearer: string, scope: string) => {
    if (!bearer || scope !== "memory.write" || !state.authenticatedSlug) return null;
    return { appId: state.authenticatedSlug, source: "database" };
  },
}));

/**
 * Stands in for `atum.promote_app_memory_entry`. It reproduces the contract the
 * migration proves in pgTAP: provenance is derived from the caller app and the
 * subject must be bound before any row is written or read back.
 */
function promote(args: Record<string, unknown>) {
  const appId = String(args.writer_app_id);
  const userId = String(args.subject_user_id);
  if (!state.activeVersionPinned || state.conformanceStatus !== "passed") {
    return { data: null, error: { message: "memory_app_conformance_required", code: "55000" } };
  }
  if (args.declared_protocol_version !== state.activeProtocolVersion) {
    return { data: null, error: { message: "memory_protocol_version_mismatch", code: "22023" } };
  }
  const bound = state.bindings.some((binding) => binding.appId === appId && binding.userId === userId);
  if (!bound) {
    return { data: null, error: { message: 'memory_subject_not_bound', code: "42501" } };
  }
  const existing = state.entries.find((entry) => entry.user_id === userId
    && entry.source_app_id === appId
    && entry.promotion_key === args.entry_promotion_key);
  if (existing) return { data: { state: "replayed", memory: existing }, error: null };
  const created = {
    id: "33333333-3333-4333-8333-333333333333",
    user_id: userId,
    content: args.entry_content,
    category: args.entry_category,
    sensitivity: ["health", "concern", "spiritual"].includes(String(args.entry_category))
      || args.entry_sensitivity === "sensitive" ? "sensitive" : "normal",
    source_app_id: appId,
    source_specialist: "andy",
    source_kind: args.entry_source_kind,
    source_date: args.entry_source_date,
    created_at: "2026-08-08T00:00:00Z",
    promotion_key: args.entry_promotion_key,
  };
  state.entries.push(created);
  return { data: { state: "created", memory: created }, error: null };
}

vi.mock("@/lib/supabase/service", () => ({
  createServiceRoleClient: () => ({
    schema: () => ({
      from: () => ({
        select: () => ({
          eq: () => ({
            eq: () => ({
              maybeSingle: async () => ({
                data: state.authenticatedSlug === "andy" ? { id: ANDY_APP_ID } : null,
              }),
            }),
          }),
        }),
      }),
      rpc: async (name: string, args: Record<string, unknown>) => {
        state.rpcCalls.push({ name, args });
        return promote(args);
      },
    }),
  }),
}));

import { POST } from "./route";

function promotion(userId: string, overrides: Record<string, unknown> = {}) {
  return new Request("https://atum.test/api/platform/memory", {
    method: "POST",
    headers: {
      authorization: "Bearer andy-credential",
      "atum-protocol-version": "0",
      "atum-app-protocol-version": "0",
      "content-type": "application/json",
    },
    body: JSON.stringify({
      user_id: userId,
      content: "The user described a mental health crisis.",
      category: "health",
      sensitivity: "sensitive",
      source_kind: "user_stated",
      source_date: "2026-08-08",
      idempotency_key: "promotion-1",
      ...overrides,
    }),
  });
}

describe("app-facing shared memory promotion", () => {
  beforeEach(() => {
    state.authenticatedSlug = "andy";
    state.bindings = [{ appId: ANDY_APP_ID, userId: OWNER_ID }];
    state.entries = [];
    state.rpcCalls = [];
    state.activeProtocolVersion = 0;
    state.activeVersionPinned = true;
    state.conformanceStatus = "passed";
  });

  it("rejects an unauthenticated caller before reading the body", async () => {
    state.authenticatedSlug = null;
    const response = await POST(promotion(STRANGER_ID));
    expect(response.status).toBe(401);
    expect(state.rpcCalls).toHaveLength(0);
  });

  it("refuses a write into the brain of a user the app has no relationship to", async () => {
    const response = await POST(promotion(STRANGER_ID));
    expect(response.status).toBe(403);
    expect(await response.json()).toEqual({ error: "memory_subject_not_bound" });
    expect(state.entries).toHaveLength(0);
  });

  it("returns the identical refusal for a subject that does not exist", async () => {
    const absent = await POST(promotion("44444444-4444-4444-8444-444444444444"));
    const unbound = await POST(promotion(STRANGER_ID));
    expect(absent.status).toBe(unbound.status);
    expect(await absent.json()).toEqual(await unbound.json());
  });

  it("still promotes a memory for a legitimately bound subject", async () => {
    const response = await POST(promotion(OWNER_ID));
    expect(response.status).toBe(201);
    const body = await response.json() as { memory: Record<string, unknown> };
    expect(body.memory.user_id).toBe(OWNER_ID);
    expect(body.memory.source_app_id).toBe(ANDY_APP_ID);
    expect(state.entries).toHaveLength(1);
  });

  it("rejects a missing transport protocol header before reading the body", async () => {
    const request = promotion(OWNER_ID);
    request.headers.delete("atum-protocol-version");
    const response = await POST(request);
    expect(response.status).toBe(400);
    expect(await response.json()).toEqual({ error: "unsupported_protocol_version" });
    expect(state.rpcCalls).toHaveLength(0);
  });

  it("keeps Atum-Protocol-Version pinned to the transport protocol", async () => {
    const request = promotion(OWNER_ID);
    request.headers.set("atum-protocol-version", "1");
    const response = await POST(request);
    expect(response.status).toBe(400);
    expect(await response.json()).toEqual({ error: "unsupported_protocol_version" });
    expect(state.entries).toHaveLength(0);
  });

  it("passes the distinct app protocol version to the conformance gate", async () => {
    state.activeProtocolVersion = 7;
    const request = promotion(OWNER_ID);
    request.headers.set("atum-app-protocol-version", "7");
    const response = await POST(request);
    expect(response.status).toBe(201);
    expect(state.rpcCalls[0]?.args.declared_protocol_version).toBe(7);
  });

  it.each([
    ["empty", ""],
    ["negative", "-1"],
    ["decimal", "1.5"],
    ["non-numeric", "seven"],
    ["above database maximum", "32768"],
    ["unsafe integer", "9007199254740992"],
  ])("rejects a %s app protocol version as client input", async (_label, value) => {
    const request = promotion(OWNER_ID);
    request.headers.set("atum-app-protocol-version", value);
    const response = await POST(request);
    expect(response.status).toBe(400);
    expect(await response.json()).toEqual({ error: "unsupported_protocol_version" });
    expect(state.rpcCalls).toHaveLength(0);
  });

  it.each(["0", "32767"])("accepts app protocol boundary %s", async (version) => {
    state.activeProtocolVersion = Number(version);
    const request = promotion(OWNER_ID);
    request.headers.set("atum-app-protocol-version", version);
    const response = await POST(request);
    expect(response.status).toBe(201);
  });

  it("refuses a pinned app with failed conformance", async () => {
    state.conformanceStatus = "failed";
    const response = await POST(promotion(OWNER_ID));
    expect(response.status).toBe(403);
    expect(await response.json()).toEqual({ error: "memory_app_conformance_required" });
    expect(state.entries).toHaveLength(0);
  });

  it("refuses an active app with an absent version pin", async () => {
    state.activeVersionPinned = false;
    const request = promotion(OWNER_ID);
    request.headers.delete("atum-app-protocol-version");
    const response = await POST(request);
    expect(response.status).toBe(403);
    expect(await response.json()).toEqual({ error: "memory_app_conformance_required" });
    expect(state.entries).toHaveLength(0);
    expect(state.rpcCalls[0]?.args.declared_protocol_version).toBeNull();
  });

  it("rejects a missing app protocol version once an app is pinned", async () => {
    const request = promotion(OWNER_ID);
    request.headers.delete("atum-app-protocol-version");
    const response = await POST(request);
    expect(response.status).toBe(400);
    expect(await response.json()).toEqual({ error: "unsupported_protocol_version" });
    expect(state.entries).toHaveLength(0);
  });

  it.each(["health", "concern", "spiritual"])("forwards a %s write to the database authority", async (category) => {
    const response = await POST(promotion(OWNER_ID, { category, sensitivity: "normal", idempotency_key: category }));
    expect(response.status).toBe(201);
    const [call] = state.rpcCalls;
    expect(call?.name).toBe("promote_conformant_app_memory_entry");
    expect(call?.args.entry_sensitivity).toBe("normal");
  });

  it("allows an app to raise a non-protected category to sensitive", async () => {
    const response = await POST(promotion(OWNER_ID, {
      category: "relationship",
      sensitivity: "sensitive",
      idempotency_key: "raised-sensitivity",
    }));
    expect(response.status).toBe(201);
    const body = await response.json() as { memory: Record<string, unknown> };
    expect(body.memory.sensitivity).toBe("sensitive");
    expect(state.rpcCalls[0]?.args.entry_sensitivity).toBe("sensitive");
  });

  it("never forwards a client-supplied provenance column to the database", async () => {
    await POST(promotion(OWNER_ID));
    const [call] = state.rpcCalls;
    expect(call?.name).toBe("promote_conformant_app_memory_entry");
    expect(call?.args.writer_app_id).toBe(ANDY_APP_ID);
    expect(Object.keys(call?.args ?? {})).not.toContain("source_specialist");
    expect(call?.args.entry_sensitivity).toBe("sensitive");
  });

  it("replays an idempotent promotion for a bound subject without duplicating", async () => {
    expect((await POST(promotion(OWNER_ID))).status).toBe(201);
    const replay = await POST(promotion(OWNER_ID));
    expect(replay.status).toBe(200);
    expect(state.entries).toHaveLength(1);
  });

  it("refuses the replay read for an unbound subject even when the app authored the entry", async () => {
    state.bindings = [{ appId: ANDY_APP_ID, userId: STRANGER_ID }];
    expect((await POST(promotion(STRANGER_ID))).status).toBe(201);
    state.bindings = [];
    const response = await POST(promotion(STRANGER_ID));
    expect(response.status).toBe(403);
    expect(await response.json()).toEqual({ error: "memory_subject_not_bound" });
  });

  it("rejects a malformed body before any database call", async () => {
    const response = await POST(new Request("https://atum.test/api/platform/memory", {
      method: "POST",
      headers: {
        authorization: "Bearer andy-credential",
        "atum-protocol-version": "0",
        "atum-app-protocol-version": "0",
        "content-type": "application/json",
      },
      body: JSON.stringify({ user_id: "not-a-uuid" }),
    }));
    expect(response.status).toBe(400);
    expect(state.rpcCalls).toHaveLength(0);
  });
});
