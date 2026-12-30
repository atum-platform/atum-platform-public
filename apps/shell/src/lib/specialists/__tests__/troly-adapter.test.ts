// @vitest-environment node
import { TurnRequestSchema, type SpecialistEvent } from "@atum/protocol";
import type { SupabaseClient } from "@supabase/supabase-js";
import { beforeEach, describe, expect, it, vi } from "vitest";

vi.mock("server-only", () => ({}));

import { runInternalTroly, sensitivityForMemoryCategory } from "../troly-adapter";

const ownerId = "f0bc011c-fa56-4bb8-ac89-a9765c82f4e4";
const messageId = "10000000-0000-4000-8000-000000000001";
const conversationId = "10000000-0000-4000-8000-000000000002";

class QueryResult implements PromiseLike<{ data: unknown; error: null }> {
  constructor(private readonly table: string) {}

  select() { return this; }
  eq() { return this; }
  order() { return this; }
  limit() { return this; }
  lte() { return this; }

  private value() {
    if (this.table === "handles") {
      return { data: { display_name: "Minh", assistant_name: "Bo", assistant_naming_state: "done" }, error: null };
    }
    return { data: [], error: null };
  }

  single() { return Promise.resolve(this.value()); }

  then<TResult1 = { data: unknown; error: null }, TResult2 = never>(
    onfulfilled?: ((value: { data: unknown; error: null }) => TResult1 | PromiseLike<TResult1>) | null,
    onrejected?: ((reason: unknown) => TResult2 | PromiseLike<TResult2>) | null,
  ): PromiseLike<TResult1 | TResult2> {
    return Promise.resolve(this.value()).then(onfulfilled, onrejected);
  }
}

function service() {
  return {
    schema: () => ({
      from: (table: string) => new QueryResult(table),
    }),
  } as unknown as SupabaseClient;
}

async function collect(options: {
  actionOwner: boolean;
  actionsEnabled: boolean;
  contextPolicy?: "owner_only" | "addressed_only";
}) {
  const request = TurnRequestSchema.parse({
    protocol: 0,
    turn_id: messageId,
    conversation_id: conversationId,
    user: { id: ownerId, locale: "en", display_name: "Minh" },
    message: { text: "Clone the named repository and run its test suite", attachments: [] },
    context: { channel: "atum", client: "web", capabilities: { version: 1, enabled: [] } },
  });
  const events: SpecialistEvent[] = [];
  for await (const event of runInternalTroly({
    request,
    messageId,
    triggerCreatedAt: "2026-08-06T05:00:00.000Z",
    service: service(),
    ...options,
  })) events.push(event);
  return events;
}

describe("Trợ lý action gate composition", () => {
  beforeEach(() => {
    delete process.env.GEMINI_API_KEY;
  });

  it("allows a direct owner turn only when the host action gate is enabled", async () => {
    const events = await collect({ actionOwner: true, actionsEnabled: true, contextPolicy: "owner_only" });
    expect(events.filter((event) => event.event === "action.request")).toHaveLength(1);
  });

  it("does not propose for a non-owner or an omitted/addressed-only policy", async () => {
    const nonOwner = await collect({ actionOwner: false, actionsEnabled: true, contextPolicy: "owner_only" });
    const omitted = await collect({ actionOwner: true, actionsEnabled: true });
    const addressedOnly = await collect({ actionOwner: true, actionsEnabled: true, contextPolicy: "addressed_only" });
    expect(nonOwner.some((event) => event.event === "action.request")).toBe(false);
    expect(omitted.some((event) => event.event === "action.request")).toBe(false);
    expect(addressedOnly.some((event) => event.event === "action.request")).toBe(false);
  });
});

describe("Trợ lý memory classification", () => {
  it.each(["health", "concern", "spiritual"])("forces %s notes to sensitive", (category) => {
    expect(sensitivityForMemoryCategory(category)).toBe("sensitive");
  });

  it.each(["career", "preference", "fact", "life_event", "relationship"])(
    "keeps %s notes normal by default",
    (category) => {
      expect(sensitivityForMemoryCategory(category)).toBe("normal");
    },
  );
});

describe("Trợ lý naming goes through the platform's name rules", () => {
  const RESERVED = new Set(["Founder", "Hỗ trợ Atum", "MoonOfficial"]);

  function namingService(state: "prompted" | "done") {
    const updates: Record<string, unknown>[] = [];
    const rpc = vi.fn(async (_fn: string, args: { p_name: string; p_is_default: boolean }) => {
      if (RESERVED.has(args.p_name.trim())) return { data: null, error: { message: "assistant_name_reserved" } };
      if (args.p_name.includes("А")) return { data: null, error: { message: "assistant_name_invalid" } };
      return { data: { name: args.p_name.normalize("NFKC").trim() }, error: null };
    });
    class Query implements PromiseLike<{ data: unknown; error: null }> {
      constructor(private readonly table: string) {}
      select() { return this; }
      eq() { return this; }
      order() { return this; }
      limit() { return this; }
      lte() { return this; }
      update(values: Record<string, unknown>) {
        if (this.table === "handles") updates.push(values);
        return this;
      }
      private value() {
        return this.table === "handles"
          ? { data: { display_name: "Minh", assistant_name: state === "done" ? "Bo" : null, assistant_naming_state: state }, error: null }
          : { data: [], error: null };
      }
      single() { return Promise.resolve(this.value()); }
      then<A = { data: unknown; error: null }, B = never>(
        ok?: ((value: { data: unknown; error: null }) => A | PromiseLike<A>) | null,
        fail?: ((reason: unknown) => B | PromiseLike<B>) | null,
      ): PromiseLike<A | B> {
        return Promise.resolve(this.value()).then(ok, fail);
      }
    }
    const client = { schema: () => ({ from: (table: string) => new Query(table), rpc }) } as unknown as SupabaseClient;
    return { client, rpc, updates };
  }

  async function turn(text: string, state: "prompted" | "done") {
    const { client, rpc, updates } = namingService(state);
    const request = TurnRequestSchema.parse({
      protocol: 0,
      turn_id: messageId,
      conversation_id: conversationId,
      user: { id: ownerId, locale: "en", display_name: "Minh" },
      message: { text, attachments: [] },
      context: { channel: "atum", client: "web", capabilities: { version: 1, enabled: [] } },
    });
    const events: SpecialistEvent[] = [];
    for await (const event of runInternalTroly({ request, messageId, service: client, contextPolicy: "owner_only" })) events.push(event);
    const text_ = events.flatMap((event) => (event.event === "message.complete" ? [event.data.text] : [])).join("\n");
    return { rpc, updates, text: text_ };
  }

  it("stores the name the platform returns, in its stored form, for the default assistant", async () => {
    const { rpc, updates, text } = await turn("Ｌｉｎｈ", "prompted");
    expect(rpc).toHaveBeenCalledWith("assistant_name_check", { p_name: "Ｌｉｎｈ", p_is_default: true });
    expect(updates).toEqual([{ assistant_name: "Linh", assistant_naming_state: "done" }]);
    expect(text).toContain("Linh — that works");
  });

  it("sends the Atum Bot placeholder through the primary-name validator", async () => {
    const { rpc, updates, text } = await turn("Atum Bot", "prompted");
    expect(rpc).toHaveBeenCalledWith("assistant_name_check", { p_name: "Atum Bot", p_is_default: true });
    expect(updates).toEqual([{ assistant_name: "Atum Bot", assistant_naming_state: "done" }]);
    expect(text).toContain("Atum Bot — that works");
  });

  it("refuses what the platform refuses, writing nothing and keeping the window open", async () => {
    for (const name of ["Founder", "Hỗ trợ Atum", "MoonOfficial"]) {
      const { updates, text } = await turn(name, "prompted");
      expect(updates, name).toEqual([]);
      expect(text, name).toContain("taken here");
    }
    const lookalike = await turn("Аtum", "prompted");
    expect(lookalike.updates).toEqual([]);
    expect(lookalike.text).toContain("won't work here");
  });

  it("checks a later rename the same way", async () => {
    const refused = await turn("rename yourself to Founder", "done");
    expect(refused.updates).toEqual([]);
    expect(refused.text).toContain("taken here");

    const renamed = await turn("rename yourself to Linh", "done");
    expect(renamed.updates).toEqual([{ assistant_name: "Linh", assistant_naming_state: "done" }]);
    expect(renamed.text).toContain("Done — Linh from now on.");
  });
});
