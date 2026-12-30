// @vitest-environment node
import { beforeEach, describe, expect, it, vi } from "vitest";

const USER_ID = "01920000-0000-4000-8000-0000000000e1";

const state = vi.hoisted(() => ({
  user: null as { id: string } | null,
  check: { data: null as unknown, error: null as unknown },
  update: { data: null as unknown, error: null as unknown },
  calls: [] as Array<{ op: string; args: unknown[] }>,
}));

vi.mock("server-only", () => ({}));
vi.mock("@/lib/supabase/server", () => ({
  createClient: async () => ({ auth: { getUser: async () => ({ data: { user: state.user } }) } }),
}));
vi.mock("@/lib/supabase/service", () => {
  const chain: Record<string, unknown> = {};
  for (const op of ["update", "eq", "select"]) {
    chain[op] = (...args: unknown[]) => {
      state.calls.push({ op, args });
      return chain;
    };
  }
  chain.single = () => Promise.resolve(state.update);
  return {
    createServiceRoleClient: () => ({
      schema: () => ({
        from: (table: string) => {
          state.calls.push({ op: "from", args: [table] });
          return chain;
        },
        rpc: (name: string, args: unknown) => {
          state.calls.push({ op: "rpc", args: [name, args] });
          return Promise.resolve(state.check);
        },
      }),
    }),
  };
});

import { POST } from "./route";

function post(body: unknown) {
  return POST(new Request("https://atum.test/api/assistant/profile", {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify(body),
  }));
}

describe("POST /api/assistant/profile", () => {
  beforeEach(() => {
    state.user = { id: USER_ID };
    state.check = { data: null, error: null };
    state.update = { data: { assistant_name: "Linh", assistant_naming_state: "done" }, error: null };
    state.calls = [];
  });

  it("stores the database's normal form of the default assistant's name", async () => {
    state.check = { data: { name: "Linh" }, error: null };
    const response = await post({ assistant_name: " Linh\t" });
    expect(response.status).toBe(200);
    expect(state.calls[0]).toEqual({ op: "rpc", args: ["assistant_name_check", { p_name: " Linh\t", p_is_default: true }] });
    expect(state.calls).toContainEqual({ op: "update", args: [{ assistant_name: "Linh", assistant_naming_state: "done" }] });
  });

  it("lets the default assistant keep the Atum Bot placeholder", async () => {
    state.check = { data: { name: "Atum Bot" }, error: null };
    state.update = { data: { assistant_name: "Atum Bot", assistant_naming_state: "done" }, error: null };
    const response = await post({ assistant_name: "Atum Bot" });
    expect(response.status).toBe(200);
    expect(state.calls[0]).toEqual({ op: "rpc", args: ["assistant_name_check", { p_name: "Atum Bot", p_is_default: true }] });
    expect(await response.json()).toEqual({ assistant_name: "Atum Bot", assistant_naming_state: "done" });
  });

  it.each([
    ["assistant_name_reserved", { code: "22023", message: "assistant_name_reserved" }],
    ["assistant_name_invalid", { code: "22023", message: "assistant_name_invalid" }],
  ])("refuses with 422 %s and writes nothing", async (code, error) => {
    state.check = { data: null, error };
    const response = await post({ assistant_name: "Moon 2" });
    expect(response.status).toBe(422);
    expect(await response.json()).toEqual({ error: code });
    expect(state.calls.some(call => call.op === "update")).toBe(false);
  });

  it("answers a constraint refusal on the write as a refused name, not a server error", async () => {
    state.check = { data: { name: "Linh" }, error: null };
    state.update = { data: null, error: {
      code: "23514", message: 'new row for relation "handles" violates check constraint "handles_assistant_name_valid"' } };
    const response = await post({ assistant_name: "Linh" });
    expect(response.status).toBe(422);
    expect(await response.json()).toEqual({ error: "assistant_name_invalid" });
  });

  it("refuses a missing name without asking the database", async () => {
    const response = await post({ assistant_name: 7 });
    expect(response.status).toBe(422);
    expect(state.calls).toEqual([]);
  });

  it("still records a skipped naming question as no name", async () => {
    state.update = { data: { assistant_name: null, assistant_naming_state: "done" }, error: null };
    const response = await post({ skipped: true });
    expect(response.status).toBe(200);
    expect(state.calls.some(call => call.op === "rpc")).toBe(false);
    expect(state.calls).toContainEqual({ op: "update", args: [{ assistant_name: null, assistant_naming_state: "done" }] });
  });

  it("keeps an unrelated database failure a server error", async () => {
    state.check = { data: null, error: { code: "08006", message: "connection failure" } };
    const response = await post({ assistant_name: "Linh" });
    expect(response.status).toBe(500);
  });
});
