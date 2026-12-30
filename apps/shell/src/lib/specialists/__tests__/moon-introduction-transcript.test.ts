// @vitest-environment node
/**
 * Plug-and-Play A3 (P-a11, P-a15): the Moon introduction is named compatibility.
 * `troly-adapter.ts` is the only producer of the typed `introduction.offer`, and the
 * I1A-pinned `dispatch.ts` accepts it (the `introduction.offer` branch of the turn loop).
 * These transcripts freeze both halves end to end: the real adapter, the real dispatcher,
 * the real Supabase SDK over a deterministic PostgREST transport. Only the app registry
 * lookup and the external model's HTTP response are replaced.
 */
import { createClient } from "@supabase/supabase-js";
import { TurnRequestSchema, type SpecialistEvent } from "@atum/protocol";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

vi.mock("server-only", () => ({}));
vi.mock("../server", () => ({
  getSpecialistServiceConfig: async (specialist: string, _service: unknown, pinnedVersionId?: string | null) => (
    specialist === "troly" ? {
      kind: "internal" as const,
      appId: "00000000-0000-4000-8000-000000000001",
      appVersionId: pinnedVersionId ?? "00000000-0000-4000-8000-000000000001",
      registration: { ordinaryProfile: "atum.turn/1", memoryContext: "not_supplied" },
      specialist: { id: "troly", protocolCapabilities: ["response.streaming"], sharedMemoryCategories: [] },
    } : null
  ),
  specialistEndpoint: (baseUrl: URL, pathname: string) => new URL(pathname, baseUrl),
}));

const registry = vi.hoisted(() => ({
  resolve: null as null | ((slug: string) => unknown),
  calls: [] as string[],
}));
vi.mock("@/lib/app-registration", () => ({
  resolveAppRegistration: async (slug: string) => {
    registry.calls.push(slug);
    return registry.resolve ? registry.resolve(slug) : { status: "not_found" };
  },
}));

// Pass-through to the real adapter unless a case substitutes a producer, so the
// dispatcher's own acceptance rules can be exercised with an exact event stream.
const producer = vi.hoisted(() => ({
  override: null as null | ((input: unknown) => AsyncGenerator<SpecialistEvent>),
}));
vi.mock("../troly-adapter", async (importOriginal) => {
  const actual = await importOriginal<typeof import("../troly-adapter")>();
  return {
    ...actual,
    runInternalTroly: (input: Parameters<typeof actual.runInternalTroly>[0]) =>
      producer.override ? producer.override(input) : actual.runInternalTroly(input),
  };
});

import { processSpecialistTurnJob, type SpecialistTurnJob } from "../dispatch";
import { runInternalTroly } from "../troly-adapter";

const userId = "10000000-0000-4000-8000-000000000001";
const peerId = "10000000-0000-4000-8000-000000000002";
const conversationId = "10000000-0000-4000-8000-000000000003";
const messageId = "10000000-0000-4000-8000-000000000004";
const moonCategories = ["career", "relationship", "life_event"] as const;
const user = { participant_type: "user", user_id: userId, specialist: null };
const troly = { participant_type: "specialist", user_id: null, specialist: "troly" };
const peer = { participant_type: "user", user_id: peerId, specialist: null };
const job: SpecialistTurnJob = {
  id: "10000000-0000-4000-8000-000000000005", source_message_id: messageId,
  conversation_id: conversationId, user_id: userId, app_id: "00000000-0000-4000-8000-000000000001",
  specialist: "troly", attempts: 1, lease_token: "10000000-0000-4000-8000-000000000006",
  invocation_app_version_id: null,
};

const VI_COPY = {
  reason: "Moon có thể đi sâu hơn về lá số, thời điểm và chiêm tinh.",
  context_summary: "Người dùng muốn được hỗ trợ chuyên sâu cho một câu hỏi liên quan đến chiêm tinh hoặc lá số.",
  reply: "Phần này Moon hợp hơn mình nhiều. Mình có thể mở cuộc trò chuyện để bạn tiếp tục với đúng ngữ cảnh nhé.",
};
const EN_COPY = {
  reason: "Moon can go deeper on charts, timing, and astrology.",
  context_summary: "The user asked for specialist guidance involving an astrology or birth-chart question.",
  reply: "Moon is much better placed for this. I can open a conversation so you can continue with the right context.",
};

function moonReady(overrides: { ordinaryProfile?: string | null } = {}) {
  return {
    status: "ready",
    registration: { ordinaryProfile: "ordinaryProfile" in overrides ? overrides.ordinaryProfile : "atum.turn/1" },
    specialist: { id: "moon", protocolCapabilities: ["response.streaming"], sharedMemoryCategories: [...moonCategories] },
    appId: "00000000-0000-4000-8000-0000000000aa",
    appVersionId: "00000000-0000-4000-8000-0000000000ab",
    roomProfile: null,
    advisoryProfile: null,
    runtimeKind: "remote",
    verificationTier: "first_party",
  };
}

function fixture(options: { text: string; locale: "vi" | "en"; privatePair?: boolean }) {
  const writes: Array<{ name: string; body: Record<string, unknown> }> = [];
  const members = options.privatePair === false ? [user, peer, troly] : [user, troly];
  const databaseFetch = vi.fn<typeof fetch>(async (input, init) => {
    const url = new URL(input instanceof Request ? input.url : String(input));
    const table = url.pathname.split("/").at(-1)!;
    if (url.pathname.includes("/rpc/")) {
      writes.push({ name: table, body: JSON.parse(String(init?.body)) });
      const data = table === "load_specialist_turn_context"
        ? { shared_memory: [], memory_origins: [], handoff: null }
        : table === "persist_specialist_turn_reply" ? { state: "completed", reply_id: messageId } : true;
      return Response.json(data);
    }
    let rows: unknown[];
    if (table === "conversations") {
      rows = [{
        id: conversationId, mode: "normal", user_id: userId,
        specialist: options.privatePair === false ? null : "troly",
        conversation_participants: members,
      }];
    } else if (table === "conversation_participants") rows = members;
    else if (table === "handles") rows = [{ display_name: "Minh", assistant_name: "Bo", assistant_naming_state: "done" }];
    else if (table === "memory_entries") rows = [];
    else if (table === "messages") {
      rows = url.searchParams.has("metadata") ? [] : url.searchParams.has("order") ? [] : [{
        id: messageId, sender_type: "user", sender_id: userId, content: options.text,
        recalled_at: null, metadata: { locale: options.locale }, created_at: "2026-12-14T00:00:00Z",
      }];
    } else throw new Error(`Unexpected table: ${table}`);
    const accept = new Headers(init?.headers).get("accept");
    return Response.json(accept?.includes("vnd.pgrst.object") ? rows[0] : rows);
  });
  const service = createClient("http://127.0.0.1:55321", "synthetic-test-key", {
    auth: { persistSession: false, autoRefreshToken: false }, global: { fetch: databaseFetch },
  });
  return { service, writes };
}

const modelRequests: Record<string, unknown>[] = [];

beforeEach(() => {
  modelRequests.length = 0;
  registry.calls.length = 0;
  registry.resolve = (slug) => (slug === "moon" ? moonReady() : { status: "not_found" });
  producer.override = null;
  vi.stubEnv("GEMINI_API_KEY", "synthetic-test-key");
  vi.stubGlobal("fetch", vi.fn<typeof fetch>(async (_input, init) => {
    modelRequests.push(JSON.parse(String(init?.body)));
    return new Response(`data: ${JSON.stringify({ candidates: [{ content: { role: "model", parts: [{ text: "Ordinary answer." }] } }] })}\n\n`, {
      headers: { "content-type": "text/event-stream" },
    });
  }));
});

afterEach(() => { vi.unstubAllGlobals(); vi.unstubAllEnvs(); });

function persisted(writes: ReturnType<typeof fixture>["writes"]) {
  const calls = writes.filter((call) => call.name === "persist_specialist_turn_reply");
  expect(calls).toHaveLength(1);
  return calls[0]!.body;
}

function request(text: string, locale: "vi" | "en") {
  return TurnRequestSchema.parse({
    protocol: 0, turn_id: messageId, conversation_id: conversationId,
    user: { id: userId, locale, display_name: "Minh" },
    message: { text, attachments: [] },
    context: { channel: "atum", client: "web", capabilities: { version: 1, enabled: [] } },
  });
}

async function adapterTranscript(text: string, locale: "vi" | "en") {
  const f = fixture({ text, locale });
  const events: SpecialistEvent[] = [];
  for await (const event of runInternalTroly({
    request: request(text, locale), messageId, service: f.service, contextPolicy: "owner_only",
  })) events.push(event);
  return events;
}

describe("Moon introduction producer (troly-adapter, P-a11)", () => {
  it("emits the exact Vietnamese transcript: typing, the typed offer for moon, then the reply", async () => {
    const events = await adapterTranscript("Xem giúp mình lá số tử vi tháng này", "vi");
    expect(events).toEqual([
      { event: "typing", data: {} },
      { event: "introduction.offer", data: { target: "moon", reason: VI_COPY.reason, context_summary: VI_COPY.context_summary } },
      { event: "delta", data: { text: VI_COPY.reply } },
      { event: "message.complete", data: { message_id: expect.any(String), text: VI_COPY.reply } },
    ]);
    expect(modelRequests).toEqual([]);
  });

  it("emits the exact English transcript for an English-locale owner", async () => {
    const events = await adapterTranscript("Can you read my birth chart?", "en");
    expect(events).toEqual([
      { event: "typing", data: {} },
      { event: "introduction.offer", data: { target: "moon", reason: EN_COPY.reason, context_summary: EN_COPY.context_summary } },
      { event: "delta", data: { text: EN_COPY.reply } },
      { event: "message.complete", data: { message_id: expect.any(String), text: EN_COPY.reply } },
    ]);
  });

  it.each([
    "Xem giúp mình lá số tử vi",
    "chiêm tinh tuần này thế nào",
    "cung hoàng đạo của mình là gì",
    "mình gửi ngày giờ sinh nhé",
    "astrology question",
    "what is my zodiac sign",
  ])("triggers on the Moon vocabulary: %s", async (text) => {
    const events = await adapterTranscript(text, "vi");
    const offers = events.filter((event) => event.event === "introduction.offer");
    expect(offers).toHaveLength(1);
    expect(offers[0]?.data).toMatchObject({ target: "moon" });
  });

  it.each([
    "Help me with my skincare routine",
    "Andy, plan my week",
    "Show the sales chart",
    "Ghi nhớ giúp mình lịch họp thứ hai",
    // Known quirk frozen as-is (recorded in the A3 session log): the pattern's ASCII `\b`
    // never closes after a term ending in a non-ASCII letter, so these terms alone do not
    // trigger. Changing that is a deliberate behaviour change, not part of A3.
    "Xem lá số của mình",
    "bát tự của mình",
  ])("never offers an introduction for a non-Moon turn: %s", async (text) => {
    const events = await adapterTranscript(text, "vi");
    expect(events.some((event) => event.event === "introduction.offer")).toBe(false);
    expect(modelRequests).toHaveLength(1);
  });

  it("names no app other than moon as an introduction target", async () => {
    const targets = new Set<string>();
    for (const text of ["tử vi", "birth chart", "astrology", "zodiac", "chiêm tinh", "ngày giờ sinh", "cung hoàng đạo"]) {
      for (const event of await adapterTranscript(text, "en")) {
        if (event.event === "introduction.offer") targets.add(event.data.target);
      }
    }
    expect([...targets]).toEqual(["moon"]);
  });
});

describe("Moon introduction acceptance (dispatch.ts introduction.offer branch)", () => {
  it("persists the offer with Moon's registered categories when Moon is live", async () => {
    const f = fixture({ text: "Xem giúp mình lá số tử vi tháng này", locale: "vi" });
    await expect(processSpecialistTurnJob(f.service, job)).resolves.toBe("completed");
    expect(registry.calls).toEqual(["moon"]);
    const body = persisted(f.writes);
    expect(body.reply_text).toBe(VI_COPY.reply);
    expect(body.introduction_offer).toEqual({
      target: "moon",
      reason: VI_COPY.reason,
      context_summary: VI_COPY.context_summary,
      requested_categories: [...moonCategories],
    });
    expect(body.resource_refs).toEqual([]);
    expect(modelRequests).toEqual([]);
  });

  it("persists the English offer for an English-locale source message", async () => {
    const f = fixture({ text: "Can you read my birth chart?", locale: "en" });
    await expect(processSpecialistTurnJob(f.service, job)).resolves.toBe("completed");
    const body = persisted(f.writes);
    expect(body.reply_text).toBe(EN_COPY.reply);
    expect(body.introduction_offer).toEqual({
      target: "moon", reason: EN_COPY.reason, context_summary: EN_COPY.context_summary,
      requested_categories: [...moonCategories],
    });
  });

  it.each([
    { label: "not registered", resolution: { status: "not_found" } },
    { label: "feature unavailable", resolution: { status: "feature_unavailable" } },
    { label: "temporarily unavailable", resolution: { status: "temporarily_unavailable" } },
    { label: "ready without an ordinary profile", resolution: moonReady({ ordinaryProfile: null }) },
  ])("drops the offer but keeps the reply when Moon is $label", async ({ resolution }) => {
    registry.resolve = () => resolution;
    const warn = vi.spyOn(console, "warn").mockImplementation(() => {});
    const f = fixture({ text: "Xem giúp mình lá số tử vi tháng này", locale: "vi" });
    await expect(processSpecialistTurnJob(f.service, job)).resolves.toBe("completed");
    const body = persisted(f.writes);
    expect(body.introduction_offer).toBeNull();
    expect(body.reply_text).toBe(VI_COPY.reply);
    expect(warn).toHaveBeenCalledWith("specialist introduction offer ignored", expect.objectContaining({
      specialist: "troly", target: "moon", reason: "target_not_live",
    }));
  });

  it("an ordinary owner turn persists no offer and never consults the registry", async () => {
    const f = fixture({ text: "Ghi nhớ giúp mình lịch họp thứ hai", locale: "vi" });
    await expect(processSpecialistTurnJob(f.service, job)).resolves.toBe("completed");
    expect(registry.calls).toEqual([]);
    expect(persisted(f.writes).introduction_offer).toBeNull();
    expect(modelRequests).toHaveLength(1);
  });

  it("an addressed-only (shared) turn never produces an introduction, even with Moon vocabulary", async () => {
    const f = fixture({ text: "Xem giúp mình lá số tử vi tháng này", locale: "vi", privatePair: false });
    await expect(processSpecialistTurnJob(f.service, job)).resolves.toBe("completed");
    expect(registry.calls).toEqual([]);
    expect(persisted(f.writes).introduction_offer).toBeNull();
    expect(modelRequests).toHaveLength(1);
  });

  it("ignores an offer that targets the dispatched app itself without a registry lookup", async () => {
    producer.override = async function* () {
      yield { event: "introduction.offer", data: { target: "troly", reason: "self", context_summary: "self" } };
      yield { event: "message.complete", data: { message_id: messageId, text: "Done." } };
    };
    vi.spyOn(console, "warn").mockImplementation(() => {});
    const f = fixture({ text: "anything", locale: "vi" });
    await expect(processSpecialistTurnJob(f.service, job)).resolves.toBe("completed");
    expect(registry.calls).toEqual([]);
    expect(persisted(f.writes).introduction_offer).toBeNull();
  });

  it("fails the turn on a second offer instead of persisting either", async () => {
    producer.override = async function* () {
      yield { event: "introduction.offer", data: { target: "moon", reason: "a", context_summary: "a" } };
      yield { event: "introduction.offer", data: { target: "moon", reason: "b", context_summary: "b" } };
      yield { event: "message.complete", data: { message_id: messageId, text: "Done." } };
    };
    vi.spyOn(console, "error").mockImplementation(() => {});
    const f = fixture({ text: "anything", locale: "vi" });
    await expect(processSpecialistTurnJob(f.service, job)).resolves.toBe("failed");
    expect(f.writes.some((call) => call.name === "persist_specialist_turn_reply")).toBe(false);
    expect(f.writes.find((call) => call.name === "fail_specialist_turn_job")?.body).toMatchObject({
      error_code: "duplicate_introduction_offer", retryable: false,
    });
  });
});
