// @vitest-environment node
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

const owner = "33100000-0000-4000-8000-000000000001";
const petId = "33110000-0000-4000-8000-000000000001";
const messageId = "33120000-0000-4000-8000-000000000001";
const hold = "33130000-0000-4000-8000-000000000001";

const state = vi.hoisted(() => ({
  context: null as Record<string, unknown> | null,
  contextError: null as { message: string; code?: string } | null,
  recorded: null as Record<string, unknown> | null,
  recordError: null as { message: string; code?: string } | null,
  personalityClaim: { claimed: true, personality: "" } as Record<string, unknown>,
  rate: { allowed: true, retryAfterSeconds: 1 } as { allowed: boolean; retryAfterSeconds: number },
  calls: [] as { name: string; args: Record<string, unknown> }[],
  fetchCalls: [] as { url: string; body: Record<string, unknown> }[],
  diagnostics: [] as { event: string; fields: Readonly<Record<string, string | boolean | number>> }[],
  providerKey: "test-key" as string | undefined,
  fetchMode: "success" as "success" | "throw" | "status" | "usage",
}));

vi.mock("server-only", () => ({}));
vi.mock("@/lib/rate-limit", () => ({ consumeManagedReservation: async () => state.rate }));
vi.mock("@/lib/supabase/service", () => ({
  createServiceRoleClient: () => ({
    schema: () => ({
      rpc: async (name: string, args: Record<string, unknown>) => {
        state.calls.push({ name, args });
        if (name === "pet_chat_context") {
          return state.contextError ? { data: null, error: state.contextError } : { data: state.context, error: null };
        }
        if (name === "pet_chat_turn_begin") {
          return { data: {
            hold, quoted_microcredits: 10_000, quoted_micro_protons: 405_000_000,
            provider: "openrouter", provider_model: "google/gemini-2.5-flash",
            provider_route: "google-vertex/global",
            rate_cache_miss_100_picodollars: 3_000, rate_output_100_picodollars: 25_000,
            max_output_tokens: 160,
          }, error: null };
        }
        if (name === "pet_chat_turn_settle") return { data: { state: "settled" }, error: null };
        if (name === "pet_chat_record") {
          return state.recordError ? { data: null, error: state.recordError } : { data: state.recorded, error: null };
        }
        if (name === "pet_chat_personality_claim") return { data: state.personalityClaim, error: null };
        if (name === "pet_chat_personality_write") return { data: state.context, error: null };
        throw new Error(`unexpected rpc ${name}`);
      },
    }),
  }),
}));

import { matrixDomainHandler } from "@/lib/matrix-authority";
import { matrixPetChat } from "@/lib/matrix-pet-chat";

const issuer = "https://mas.example/";
const pets = matrixPetChat({
  service: () => ({
    schema: () => ({
      rpc: async (name: string, args: Record<string, unknown>) => {
        state.calls.push({ name, args });
        if (name === "pet_chat_context") {
          return state.contextError ? { data: null, error: state.contextError } : { data: state.context, error: null };
        }
        if (name === "pet_chat_turn_begin") {
          return { data: {
            hold, quoted_microcredits: 10_000, quoted_micro_protons: 405_000_000,
            provider: "openrouter", provider_model: "google/gemini-2.5-flash",
            provider_route: "google-vertex/global",
            rate_cache_miss_100_picodollars: 3_000, rate_output_100_picodollars: 25_000,
            max_output_tokens: 160,
          }, error: null };
        }
        if (name === "pet_chat_turn_settle") return { data: { state: "settled", charged_micro_protons: 122_000_000 }, error: null };
        if (name === "pet_chat_record") {
          return state.recordError ? { data: null, error: state.recordError } : { data: state.recorded, error: null };
        }
        if (name === "pet_chat_personality_claim") return { data: state.personalityClaim, error: null };
        if (name === "pet_chat_personality_write") return { data: state.context, error: null };
        throw new Error(`unexpected rpc ${name}`);
      },
    }),
  } as never),
  providerKey: () => state.providerKey,
  report: (event, fields) => { state.diagnostics.push({ event, fields }); },
  fetchImpl: (async (url: string | URL | Request, init?: RequestInit) => {
    const body = JSON.parse(String(init?.body ?? "{}")) as Record<string, unknown>;
    state.fetchCalls.push({ url: String(url), body });
    if (state.fetchMode === "throw") throw new Error("private provider failure text");
    if (state.fetchMode === "status") {
      return new Response("private provider response text", { status: 429 });
    }
    const content = body.max_tokens === 80
      ? "A calm, curious companion who likes warm corners."
      : '{"reply":"Mình ngồi đây.","action":"sit"}';
    const payload: Record<string, unknown> = {
      id: "gen-1",
      object: "chat.completion",
      created: 1_790_000_000,
      model: "google/gemini-2.5-flash",
      usage: {
        prompt_tokens: 120, completion_tokens: 20, total_tokens: 140,
        prompt_tokens_details: { cached_tokens: 0 }, completion_tokens_details: { reasoning_tokens: 0 },
        cost: 0.003,
      },
      choices: [{ index: 0, finish_reason: "stop", message: { role: "assistant", content } }],
    };
    if (state.fetchMode === "usage") delete payload.usage;
    return new Response(JSON.stringify(payload), { status: 200, headers: { "content-type": "application/json" } });
  }) as typeof fetch,
});

const handler = matrixDomainHandler({ issuer, nativeClientId: "native" }, {
  async introspect() {
    return { active: true, sub: "human", client_id: "native", token_type: "access_token", scope: "openid",
      nbf: Date.now() / 1000 - 5, exp: Date.now() / 1000 + 60 };
  },
} as never, async (name: string) => {
  if (name === "matrix_resolve_principal") return { issuer, subject: "human", principal: owner };
  return null;
}, undefined, undefined, undefined, undefined, undefined, undefined, undefined, undefined,
undefined, undefined, undefined, undefined, pets);

function request(body: unknown, options: { headers?: Record<string, string> } = {}) {
  return new Request("https://atum.test/api/matrix/v1/pets/chat", {
    method: "POST",
    headers: { authorization: "Bearer mas-token", "content-type": "application/json", ...options.headers },
    body: JSON.stringify(body),
  });
}

function context(overrides: Record<string, unknown> = {}) {
  return {
    pet_key: "bundled:gigi",
    display_name: "Gigi",
    description: "Maltese",
    personality: "",
    memory_summary: "Gigi likes sunbeams.",
    recent: [{ role: "user", text: "hello", at: "2026-10-27T01:00:00.000Z" },
      { role: "pet", text: "Woof", at: "2026-10-27T01:00:01.000Z" }],
    last_message_id: null,
    messages_today: 2,
    daily_cap: 200,
    allowed: true,
    ...overrides,
  };
}

function chatBody(overrides: Record<string, unknown> = {}) {
  return { ref: { kind: "bundled", slug: "gigi" }, message_id: messageId, message: "gigi sit", locale: "vi", ...overrides };
}

beforeEach(() => {
  state.context = context();
  state.contextError = null;
  state.recorded = {
    recent: [{ role: "user", text: "gigi sit", at: "2026-10-27T02:00:00.000Z" },
      { role: "pet", text: "Mình ngồi đây.", at: "2026-10-27T02:00:01.000Z" }],
    last_message_id: messageId,
    messages_today: 3,
    daily_cap: 200,
  };
  state.rate = { allowed: true, retryAfterSeconds: 1 };
  state.recordError = null;
  state.personalityClaim = { claimed: true, personality: "" };
  state.calls = [];
  state.fetchCalls = [];
  state.diagnostics = [];
  state.providerKey = "test-key";
  state.fetchMode = "success";
});

afterEach(() => {
  vi.clearAllMocks();
});

describe("POST /api/matrix/v1/pets/chat", () => {
  it("refuses a request without a domain grant before any lookup", async () => {
    const response = await handler(new Request("https://atum.test/api/matrix/v1/pets/chat", {
      method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(chatBody()),
    }), { kind: "pets", action: "chat" });
    expect(response.status).toBe(401);
    expect(state.calls).toEqual([]);
    expect(state.fetchCalls).toEqual([]);
  });

  it("returns not_found for another owner's personal pet for the signed-in principal", async () => {
    state.contextError = { message: "pet_not_found", code: "P0002" };
    const response = await handler(request(chatBody({ ref: { kind: "personal", pet_id: petId } })),
      { kind: "pets", action: "chat" });
    expect(response.status).toBe(404);
    expect(await response.json()).toMatchObject({ error: { code: "not_found" } });
    expect(state.calls).toEqual([{ name: "pet_chat_context", args: { p_owner: owner, p_pet_key: `personal:${petId}` } }]);
    expect(state.fetchCalls).toEqual([]);
  });

  it("answers through the stubbed model edge and charges the owner principal", async () => {
    const response = await handler(request(chatBody()), { kind: "pets", action: "chat" });
    expect(response.status).toBe(200);
    expect(await response.json()).toMatchObject({
      v: 1, reply: "Mình ngồi đây.", action: { action: "sit" }, messages_today: 3, daily_cap: 200,
    });
    expect(state.fetchCalls).toHaveLength(1);
    expect(state.fetchCalls[0]!.url).toBe("https://openrouter.ai/api/v1/chat/completions");
    expect(state.fetchCalls[0]!.body).toMatchObject({
      model: "google/gemini-2.5-flash",
      max_tokens: 160,
      temperature: 0.9,
      provider: { only: ["google-vertex/global"], allow_fallbacks: false, zdr: true },
    });
    expect(state.fetchCalls[0]!.body).not.toHaveProperty("tools");
    const begun = state.calls.find(call => call.name === "pet_chat_turn_begin");
    expect(begun?.args).toEqual({ p_owner: owner, p_request: messageId, p_pet_key: "bundled:gigi" });
    const settled = state.calls.find(call => call.name === "pet_chat_turn_settle");
    expect(settled?.args).toEqual({
      p_owner: owner, p_request: messageId, p_pet_key: "bundled:gigi", p_hold: hold, p_cost_micro_usd: 3_000,
    });
    expect(state.calls.find(call => call.name === "pet_chat_record")?.args).toMatchObject({
      p_owner: owner, p_pet_key: "bundled:gigi", p_message_id: messageId,
      p_user: "gigi sit", p_pet: "Mình ngồi đây.", p_action: { action: "sit" },
    });
    expect(state.diagnostics).toEqual([]);
  });

  it("projects the uncharged provider fallback into bounded recent turns without persisting it", async () => {
    state.context = context({
      recent: Array.from({ length: 8 }, (_, index) => ({
        role: index % 2 === 0 ? "user" : "pet",
        text: `prior-${index}`,
        at: `2026-10-27T01:00:0${index}.000Z`,
      })),
    });
    state.fetchMode = "throw";

    const response = await handler(request(chatBody()), { kind: "pets", action: "chat" });
    const body = await response.json();

    expect(response.status).toBe(200);
    expect(body.reply).toBe("Gigi ngơ ngác nhìn bạn một lúc rồi khẽ nghiêng đầu.");
    expect(body.recent).toHaveLength(8);
    expect(body.recent.slice(0, 6).map((turn: { text: string }) => turn.text)).toEqual([
      "prior-2", "prior-3", "prior-4", "prior-5", "prior-6", "prior-7",
    ]);
    expect(body.recent.slice(-2)).toEqual([
      { role: "user", text: "gigi sit", at: expect.stringMatching(/^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}Z$/u) },
      { role: "pet", text: body.reply, at: expect.stringMatching(/^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}Z$/u) },
    ]);
    expect(state.calls.some(call => call.name === "pet_chat_record")).toBe(false);
    expect(state.calls.find(call => call.name === "pet_chat_turn_settle")?.args).toMatchObject({
      p_hold: hold,
      p_cost_micro_usd: null,
    });
  });

  it.each([
    ["routing unavailable", undefined, "success", { phase: "routing_unavailable" }],
    ["fetch failure", "test-key", "throw", { phase: "fetch_failed" }],
    ["non-2xx", "test-key", "status", { phase: "upstream_non_2xx", status: 429 }],
    ["invalid usage evidence", "test-key", "usage", { phase: "usage_evidence_invalid" }],
  ] as const)("emits only the closed provider phase/status for %s", async (_label, key, mode, fields) => {
    state.providerKey = key;
    state.fetchMode = mode;

    const response = await handler(request(chatBody()), { kind: "pets", action: "chat" });

    expect(response.status).toBe(200);
    expect(state.diagnostics).toEqual([{ event: "atum_pet_provider_failure", fields }]);
    expect(Object.keys(state.diagnostics[0]!.fields).sort()).toEqual(Object.keys(fields).sort());
    expect(JSON.stringify(state.diagnostics)).not.toContain("gigi sit");
    expect(JSON.stringify(state.diagnostics)).not.toContain("private provider");
    expect(JSON.stringify(state.diagnostics)).not.toContain(messageId);
    expect(JSON.stringify(state.diagnostics)).not.toContain("test-key");
  });

  it("replays a completed message id without a second hold or provider call", async () => {
    state.context = context({ last_message_id: messageId, last_action: { action: "sit" } });
    const response = await handler(request(chatBody()), { kind: "pets", action: "chat" });
    expect(response.status).toBe(200);
    expect(await response.json()).toMatchObject({
      reply: "Woof", action: { action: "sit" }, messages_today: 2,
    });
    expect(state.fetchCalls).toEqual([]);
    expect(state.calls).toEqual([{ name: "pet_chat_context", args: { p_owner: owner, p_pet_key: "bundled:gigi" } }]);
  });

  it("replays a completed message id with a null action when the turn had none", async () => {
    state.context = context({ last_message_id: messageId, last_action: null });
    const response = await handler(request(chatBody()), { kind: "pets", action: "chat" });
    expect(response.status).toBe(200);
    expect(await response.json()).toMatchObject({ reply: "Woof", action: null });
    expect(state.fetchCalls).toEqual([]);
  });

  it("returns the already-paid reply when the record write fails after settle", async () => {
    state.recordError = { message: "database_unavailable", code: "08006" };
    const response = await handler(request(chatBody()), { kind: "pets", action: "chat" });
    expect(response.status).toBe(200);
    expect(await response.json()).toMatchObject({
      v: 1, reply: "Mình ngồi đây.", action: { action: "sit" },
      recent: [{ role: "user", text: "hello" }, { role: "pet", text: "Woof" }],
      messages_today: 2, daily_cap: 200,
    });
    expect(state.fetchCalls).toHaveLength(1);
    expect(state.calls.find(call => call.name === "pet_chat_turn_settle")?.args).toMatchObject({
      p_cost_micro_usd: 3_000,
    });
  });

  it("returns the already-paid reply when the record loses the daily-limit race", async () => {
    state.recordError = { message: "pet_daily_limit", code: "22023" };
    const response = await handler(request(chatBody()), { kind: "pets", action: "chat" });
    expect(response.status).toBe(200);
    expect(await response.json()).toMatchObject({
      reply: "Mình ngồi đây.", action: { action: "sit" }, messages_today: 200, daily_cap: 200,
    });
    expect(state.fetchCalls).toHaveLength(1);
  });

  it("naps without a model call when turn-begin rechecks the cap", async () => {
    const capped = matrixPetChat({
      service: () => ({
        schema: () => ({ rpc: async (name: string) => {
          if (name === "pet_chat_context") return { data: context(), error: null };
          if (name === "pet_chat_turn_begin") return { data: null, error: { message: "pet_daily_limit" } };
          return { data: null, error: null };
        } }),
      } as never),
      providerKey: () => "test-key",
    });
    const tight = matrixDomainHandler({ issuer, nativeClientId: "native" }, {
      async introspect() {
        return { active: true, sub: "human", client_id: "native", token_type: "access_token", scope: "openid",
          nbf: Date.now() / 1000 - 5, exp: Date.now() / 1000 + 60 };
      },
    } as never, async (name: string) =>
      name === "matrix_resolve_principal" ? { issuer, subject: "human", principal: owner } : null,
    undefined, undefined, undefined, undefined, undefined, undefined, undefined, undefined,
    undefined, undefined, undefined, undefined, capped);
    const response = await tight(request(chatBody()), { kind: "pets", action: "chat" });
    expect(response.status).toBe(200);
    expect(await response.json()).toMatchObject({
      reply: "Mình buồn ngủ rồi, mai chơi tiếp nhé.", action: { action: "sleep" },
      messages_today: 200, daily_cap: 200,
    });
    expect(state.fetchCalls).toEqual([]);
  });

  it("refuses a non-owner principal with a distinct forbidden error", async () => {
    const denied = matrixPetChat({
      service: () => ({
        schema: () => ({ rpc: async (name: string) => {
          if (name === "pet_chat_context") return { data: context(), error: null };
          if (name === "pet_chat_turn_begin") return { data: null, error: { message: "matrix_denied" } };
          return { data: null, error: null };
        } }),
      } as never),
      providerKey: () => "test-key",
    });
    const deniedHandler = matrixDomainHandler({ issuer, nativeClientId: "native" }, {
      async introspect() {
        return { active: true, sub: "human", client_id: "native", token_type: "access_token", scope: "openid",
          nbf: Date.now() / 1000 - 5, exp: Date.now() / 1000 + 60 };
      },
    } as never, async (name: string) =>
      name === "matrix_resolve_principal" ? { issuer, subject: "human", principal: owner } : null,
    undefined, undefined, undefined, undefined, undefined, undefined, undefined, undefined,
    undefined, undefined, undefined, undefined, denied);
    const response = await deniedHandler(request(chatBody()), { kind: "pets", action: "chat" });
    expect(response.status).toBe(403);
    expect(await response.json()).toMatchObject({ error: { code: "forbidden" } });
    expect(state.fetchCalls).toEqual([]);
  });

  it("claims the personality once and does not pay for a second first-chat generation", async () => {
    state.context = context({
      pet_key: `personal:${petId}`,
      display_name: "Mochi Jr",
      description: "A small round cloud with opinions",
      personality: "",
      recent: [],
    });
    state.personalityClaim = { claimed: false, personality: "Already chosen." };
    const response = await handler(
      request(chatBody({ ref: { kind: "personal", pet_id: petId } })),
      { kind: "pets", action: "chat" },
    );
    expect(response.status).toBe(200);
    expect(state.fetchCalls).toHaveLength(1);
    expect(state.fetchCalls[0]!.body.max_tokens).toBe(160);
    expect(state.calls.find(call => call.name === "pet_chat_personality_claim")?.args).toMatchObject({
      p_owner: owner, p_pet_key: `personal:${petId}`, p_fallback: expect.stringContaining("Mochi Jr"),
    });
    expect(state.calls.some(call => call.name === "pet_chat_personality_write")).toBe(false);
  });

  it("generates and stores the personality only when the claim is won", async () => {
    state.context = context({
      pet_key: `personal:${petId}`,
      display_name: "Mochi Jr",
      description: "A small round cloud with opinions",
      personality: "",
      recent: [],
    });
    state.personalityClaim = { claimed: true, personality: "Mochi Jr is a small round cloud." };
    const response = await handler(
      request(chatBody({ ref: { kind: "personal", pet_id: petId } })),
      { kind: "pets", action: "chat" },
    );
    expect(response.status).toBe(200);
    expect(state.fetchCalls).toHaveLength(2);
    expect(state.fetchCalls[0]!.body.max_tokens).toBe(80);
    expect(state.calls.find(call => call.name === "pet_chat_personality_write")?.args).toMatchObject({
      p_owner: owner, p_pet_key: `personal:${petId}`,
      p_personality: "A calm, curious companion who likes warm corners.",
    });
  });

  it("naps without a model call once the daily cap is reached", async () => {
    state.context = context({ allowed: false, messages_today: 200 });
    const response = await handler(request(chatBody()), { kind: "pets", action: "chat" });
    expect(response.status).toBe(200);
    expect(await response.json()).toMatchObject({
      reply: "Mình buồn ngủ rồi, mai chơi tiếp nhé.", action: { action: "sleep" },
      messages_today: 200, daily_cap: 200,
    });
    expect(state.fetchCalls).toEqual([]);
  });

  it("maps an unfunded owner to the contract's 402", async () => {
    const unfunded = matrixPetChat({
      service: () => ({
        schema: () => ({ rpc: async (name: string) => {
          if (name === "pet_chat_context") return { data: context(), error: null };
          if (name === "pet_chat_turn_begin") return { data: null, error: { message: "insufficient_protons" } };
          return { data: null, error: null };
        } }),
      } as never),
      providerKey: () => "test-key",
    });
    const tight = matrixDomainHandler({ issuer, nativeClientId: "native" }, {
      async introspect() {
        return { active: true, sub: "human", client_id: "native", token_type: "access_token", scope: "openid",
          nbf: Date.now() / 1000 - 5, exp: Date.now() / 1000 + 60 };
      },
    } as never, async (name: string) =>
      name === "matrix_resolve_principal" ? { issuer, subject: "human", principal: owner } : null,
    undefined, undefined, undefined, undefined, undefined, undefined, undefined, undefined,
    undefined, undefined, undefined, undefined, unfunded);
    const response = await tight(request(chatBody()), { kind: "pets", action: "chat" });
    expect(response.status).toBe(402);
    expect(await response.json()).toMatchObject({ error: { code: "insufficient_protons" } });
  });
});

describe("POST /api/matrix/v1/pets/chat/history", () => {
  it("returns the house persona and stored memory for the signed-in owner", async () => {
    const response = await handler(
      new Request("https://atum.test/api/matrix/v1/pets/chat/history", {
        method: "POST",
        headers: { authorization: "Bearer mas-token", "content-type": "application/json" },
        body: JSON.stringify({ ref: { kind: "bundled", slug: "gigi" } }),
      }),
      { kind: "pets", action: "chat_history" });
    expect(response.status).toBe(200);
    expect(await response.json()).toMatchObject({
      v: 1, pet_key: "bundled:gigi", display_name: "Gigi",
      personality: "Poised, curious, quietly dramatic when ignored; loves sunbeams and being the centre of the room.",
      memory_summary: "Gigi likes sunbeams.", messages_today: 2, daily_cap: 200,
    });
    expect(state.calls).toEqual([{ name: "pet_chat_context", args: { p_owner: owner, p_pet_key: "bundled:gigi" } }]);
    expect(state.fetchCalls).toEqual([]);
  });
});
