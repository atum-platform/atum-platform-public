// @vitest-environment node
import { beforeEach, describe, expect, it, vi } from "vitest";

const OWNER_ID = "42000000-0000-4000-8000-000000000001";
const CONTACT_ID = "42000000-0000-4000-8000-000000000002";

type Call = { table: string; op: string; args: unknown[] };

const state = vi.hoisted(() => ({
  user: null as { id: string } | null,
  /** Result each table resolves to, in call order. */
  results: {} as Record<string, Array<{ data?: unknown; error?: unknown }>>,
  calls: [] as Array<{ table: string; op: string; args: unknown[] }>,
  limit: { allowed: true, retryAfterSeconds: 0 },
  limitThrows: false,
}));

vi.mock("server-only", () => ({}));
vi.mock("@/lib/supabase/server", () => ({
  createClient: async () => ({ auth: { getUser: async () => ({ data: { user: state.user } }) } }),
}));
vi.mock("@/lib/rate-limit", () => ({ consumeContactMutation: async () => {
  if (state.limitThrows) throw new Error("down");
  return state.limit;
} }));
vi.mock("@/lib/supabase/service", () => {
  function builder(table: string) {
    const take = () => state.results[table]?.shift() ?? { data: null, error: null };
    const record = (op: string, args: unknown[]) => {
      state.calls.push({ table, op, args });
    };
    const chain: Record<string, unknown> = {};
    for (const op of ["select", "eq", "in", "order", "update", "upsert"]) {
      chain[op] = (...args: unknown[]) => {
        record(op, args);
        return chain;
      };
    }
    chain.maybeSingle = () => {
      record("maybeSingle", []);
      return Promise.resolve(take());
    };
    // The routes await some chains without a terminal call (`.order`, `.in`,
    // `.upsert`), so the builder itself has to be thenable.
    chain.then = (resolve: (value: unknown) => unknown, reject: (reason: unknown) => unknown) =>
      Promise.resolve(take()).then(resolve, reject);
    return chain;
  }
  return {
    createServiceRoleClient: () => ({ schema: () => ({ from: (table: string) => builder(table) }) }),
  };
});

import { GET, PATCH, POST } from "./route";

function post(body: unknown) {
  return new Request("https://atum.test/api/contacts", {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify(body),
  });
}

function patch(body: unknown) {
  return new Request("https://atum.test/api/contacts", {
    method: "PATCH",
    headers: { "content-type": "application/json" },
    body: JSON.stringify(body),
  });
}

function callsFor(table: string): Call[] {
  return state.calls.filter((call) => call.table === table);
}

beforeEach(() => {
  state.user = { id: OWNER_ID };
  state.results = {};
  state.calls = [];
  state.limit = { allowed: true, retryAfterSeconds: 0 };
  state.limitThrows = false;
});

describe("saving a discovered contact", () => {
  it("fails closed when the mutation limiter is unavailable", async () => {
    state.limitThrows = true;
    const response = await POST(post({ contact_user_id: CONTACT_ID }));
    expect(response.status).toBe(503);
  });

  it("returns retry-after when contact mutations are limited", async () => {
    state.limit = { allowed: false, retryAfterSeconds: 91 };
    const response = await POST(post({ contact_user_id: CONTACT_ID }));
    expect(response.status).toBe(429);
    expect(response.headers.get("retry-after")).toBe("91");
  });
  it("rejects an unauthenticated save before touching either table", async () => {
    state.user = null;
    const response = await POST(post({ contact_user_id: CONTACT_ID }));
    expect(response.status).toBe(401);
    expect(state.calls).toHaveLength(0);
  });

  it.each([
    ["a non-string id", { contact_user_id: 42 }],
    ["a missing id", {}],
  ])("rejects %s", async (_label, body) => {
    const response = await POST(post(body));
    expect(response.status).toBe(400);
    expect(await response.json()).toEqual({ error: "invalid_contact" });
    expect(state.calls).toHaveLength(0);
  });

  it("refuses a self-add", async () => {
    const response = await POST(post({ contact_user_id: OWNER_ID }));
    expect(response.status).toBe(400);
    expect(await response.json()).toEqual({ error: "invalid_contact" });
    expect(state.calls).toHaveLength(0);
  });

  it("refuses an id with no handle row and never writes a contact", async () => {
    state.results = { handles: [{ data: null }] };
    const response = await POST(post({ contact_user_id: CONTACT_ID }));
    expect(response.status).toBe(404);
    expect(await response.json()).toEqual({ error: "not_found" });
    expect(callsFor("contacts")).toHaveLength(0);
  });

  it("upserts the pair with the owner taken from the session, not the body", async () => {
    state.results = { handles: [{ data: { user_id: CONTACT_ID } }], contacts: [{ error: null }] };
    const response = await POST(post({ contact_user_id: CONTACT_ID, owner_user_id: "spoofed" }));
    expect(response.status).toBe(201);
    expect(await response.json()).toEqual({ contact_user_id: CONTACT_ID });
    const upsert = callsFor("contacts").find((call) => call.op === "upsert");
    expect(upsert?.args[0]).toEqual({ owner_user_id: OWNER_ID, contact_user_id: CONTACT_ID });
    expect(upsert?.args[1]).toEqual({ onConflict: "owner_user_id,contact_user_id" });
  });

  it("reports a write failure rather than a false success", async () => {
    state.results = { handles: [{ data: { user_id: CONTACT_ID } }], contacts: [{ error: { message: "boom" } }] };
    const response = await POST(post({ contact_user_id: CONTACT_ID }));
    expect(response.status).toBe(500);
    expect(await response.json()).toEqual({ error: "contact_create_failed" });
  });
});

describe("listing contacts", () => {
  it("scopes the read to the session owner and joins handles by id", async () => {
    state.results = {
      contacts: [{ data: [{ contact_user_id: CONTACT_ID, alias: "Bạn", created_at: "2026-08-17T00:00:00Z" }], error: null }],
      handles: [{ data: [{ user_id: CONTACT_ID, display_name: "Minh", handle: "minhnguyen" }] }],
    };
    const response = await GET();
    expect(response.status).toBe(200);
    expect(await response.json()).toEqual({
      contacts: [{
        contact_user_id: CONTACT_ID,
        alias: "Bạn",
        created_at: "2026-08-17T00:00:00Z",
        user_id: CONTACT_ID,
        display_name: "Minh",
        handle: "minhnguyen",
      }],
    });
    expect(callsFor("contacts")).toContainEqual({
      table: "contacts", op: "eq", args: ["owner_user_id", OWNER_ID],
    });
    expect(callsFor("handles")).toContainEqual({
      table: "handles", op: "in", args: ["user_id", [CONTACT_ID]],
    });
  });

  it("skips the handle read entirely when there are no contacts", async () => {
    state.results = { contacts: [{ data: [], error: null }] };
    const response = await GET();
    expect(response.status).toBe(200);
    expect(await response.json()).toEqual({ contacts: [] });
    expect(callsFor("handles")).toHaveLength(0);
  });

  it("fails loudly when the contact read errors", async () => {
    state.results = { contacts: [{ data: null, error: { message: "boom" } }] };
    const response = await GET();
    expect(response.status).toBe(500);
    expect(await response.json()).toEqual({ error: "contacts_load_failed" });
  });
});

describe("renaming a contact", () => {
  it("trims and bounds the alias", async () => {
    state.results = { contacts: [{ data: { contact_user_id: CONTACT_ID, alias: "x".repeat(80) }, error: null }] };
    const response = await PATCH(patch({ contact_user_id: CONTACT_ID, alias: `  ${"x".repeat(200)}  ` }));
    expect(response.status).toBe(200);
    const update = callsFor("contacts").find((call) => call.op === "update");
    expect(update?.args[0]).toEqual({ alias: "x".repeat(80) });
  });

  it("clears the alias when given null or blank", async () => {
    state.results = { contacts: [{ data: { contact_user_id: CONTACT_ID, alias: null }, error: null }] };
    await PATCH(patch({ contact_user_id: CONTACT_ID, alias: "   " }));
    const update = callsFor("contacts").find((call) => call.op === "update");
    expect(update?.args[0]).toEqual({ alias: null });
  });

  it("scopes the update to the session owner", async () => {
    state.results = { contacts: [{ data: { contact_user_id: CONTACT_ID, alias: null }, error: null }] };
    await PATCH(patch({ contact_user_id: CONTACT_ID, alias: null }));
    expect(callsFor("contacts")).toContainEqual({
      table: "contacts", op: "eq", args: ["owner_user_id", OWNER_ID],
    });
  });

  it("returns 404 when the pair does not belong to the owner", async () => {
    state.results = { contacts: [{ data: null, error: null }] };
    const response = await PATCH(patch({ contact_user_id: CONTACT_ID, alias: "Bạn" }));
    expect(response.status).toBe(404);
    expect(await response.json()).toEqual({ error: "not_found" });
  });

  it("rejects a non-string alias", async () => {
    const response = await PATCH(patch({ contact_user_id: CONTACT_ID, alias: 42 }));
    expect(response.status).toBe(400);
    expect(state.calls).toHaveLength(0);
  });
});
