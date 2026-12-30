// @vitest-environment node
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

const reservationId = "57000000-0000-4000-8000-000000000001";
const requestId = "12800000-0000-4000-8000-000000000001";
const attemptId = "57000000-0000-4000-8000-000000000002";

const state = vi.hoisted(() => ({
  authorizationResponse: null as Response | null,
  serviceCalls: [] as { name: string; args: Record<string, unknown> }[],
  training: null as unknown,
  trainingError: null as unknown,
  admission: null as Record<string, unknown> | null,
  responseError: null as unknown,
  recordError: null as null | { message: string },
  attemptError: null as null | { message: string },
  voidError: null as null | { message: string },
  finalization: { data: { state: "released" }, error: null } as { data: unknown; error: unknown },
  settlement: { data: { state: "settled" }, error: null } as { data: unknown; error: unknown },
  claim: { data: { reservation_id: "57000000-0000-4000-8000-000000000001", access_alias: "binh-minh" }, error: null } as { data: unknown; error: unknown },
  accessAlias: "binh-minh",
  provider: "deepseek",
  providerModel: "deepseek-v4-flash",
  providerRoute: "nextbit/fp8" as string | null,
  rateCacheMiss: 1500,
  rateOutput: 3500,
  expiresAt: null as string | null,
}));

vi.mock("server-only", () => ({}));
vi.mock("@/lib/desktop-http", () => ({
  authorizeDesktop: async () => state.authorizationResponse
    ? { response: state.authorizationResponse }
    : { userId: "57000000-0000-4000-8000-000000000003", token: "owner-token", identity: {} },
}));
vi.mock("@/lib/supabase/config", () => ({ getSupabaseConfig: () => ({ url: "https://atum.test", anonKey: "anon" }) }));
vi.mock("@supabase/supabase-js", () => ({
  createClient: () => ({ schema: () => ({ rpc: async () => state.claim }) }),
}));
vi.mock("@/lib/supabase/service", () => ({
  createServiceRoleClient: () => ({
    schema: () => ({
      rpc: async (name: string, args: Record<string, unknown>) => {
        state.serviceCalls.push({ name, args });
        if (name === "authorize_execution_reservation") return { data: args.target_requested_alias, error: null };
        if (name === "resolve_training_task") return { data: state.training, error: state.trainingError };
        if (name === "authorize_managed_request") {
          if (state.admission) return { data: state.admission, error: null };
          return state.attemptError
            ? { data: null, error: state.attemptError }
            : { data: {
              attempt_id: attemptId, access_alias: state.accessAlias, provider: state.provider,
              provider_model: state.providerModel, max_output_tokens: 8192,
              provider_route: state.providerRoute, rate_cache_miss_100_picodollars: state.rateCacheMiss, rate_output_100_picodollars: state.rateOutput,
              ...(state.expiresAt ? { expires_at: state.expiresAt } : {}),
            }, error: null };
        }
        if (name === "record_managed_response") return { data: null, error: state.responseError };
        if (name === "record_owner_managed_provider_usage") return { data: null, error: state.recordError };
        if (name === "void_owner_managed_provider_attempt") return { data: null, error: state.voidError };
        if (name === "finalize_owner_managed_unbilled_reservation") return state.finalization;
        if (name === "settle_owner_managed_provider_run") return state.settlement;
        if (name === "mark_owner_managed_reconciliation") return { data: null, error: null };
        throw new Error(`unexpected rpc ${name}`);
      },
    }),
  }),
}));

import { POST, providerRetryAfter } from "./route";

function request(headers: Record<string, string> = {}, model = "binh-minh") {
  return new Request("https://atum.test/api/managed-model/chat/completions", {
    method: "POST",
    headers: { "x-atum-reservation-id": reservationId, "x-atum-request-id": requestId, ...headers },
    body: JSON.stringify({ model, messages: [{ role: "user", content: "hello" }] }),
  });
}

function providerResponse(finishReason = "stop") {
  return {
    id: "provider-request-1", model: "deepseek-v4-flash",
    choices: [{ finish_reason: finishReason, message: { role: "assistant", content: "hello" } }],
    usage: {
      prompt_tokens: 3, prompt_cache_hit_tokens: 1, prompt_cache_miss_tokens: 2,
      completion_tokens: 2, total_tokens: 5, completion_tokens_details: { reasoning_tokens: 1 },
    },
  };
}

function openRouterResponse(model: string) {
  return {
    id: "provider-request-openrouter", model,
    choices: [{ finish_reason: "stop", message: { role: "assistant", content: "hello" } }],
    usage: {
      prompt_tokens: 3, completion_tokens: 2, total_tokens: 5, cost: 0.000006,
      completion_tokens_details: { reasoning_tokens: 1 },
    },
  };
}

function moonshotResponse() {
  return {
    id: "provider-request-k3", model: "kimi-k3",
    choices: [{ finish_reason: "stop", message: { role: "assistant", content: "hello" } }],
    usage: { prompt_tokens: 3, cached_tokens: 1, completion_tokens: 2, total_tokens: 5 },
  };
}

describe("managed provider edge route", () => {
  afterEach(() => vi.unstubAllEnvs());
  beforeEach(() => {
    state.authorizationResponse = null;
    state.admission = null;
    state.training = null;
    state.trainingError = null;
    state.responseError = null;
    vi.stubEnv("ATUM_MANAGED_DEEPSEEK_API_KEY", "fixture-secret");
    vi.stubEnv("ATUM_MANAGED_MOONSHOT_API_KEY", "fixture-moonshot-secret");
    state.serviceCalls = [];
    state.recordError = null;
    state.attemptError = null;
    state.voidError = null;
    state.finalization = { data: { state: "released" }, error: null };
    state.settlement = { data: { state: "settled" }, error: null };
    state.claim = { data: { reservation_id: reservationId, access_alias: "binh-minh" }, error: null };
    state.accessAlias = "binh-minh";
    state.provider = "deepseek";
    state.providerRoute = "nextbit/fp8";
    state.rateCacheMiss = 1500;
    state.rateOutput = 3500;
    vi.stubEnv("ATUM_MANAGED_OPENROUTER_API_KEY", "fixture-openrouter-secret");
    state.providerModel = "deepseek-v4-flash";
    state.expiresAt = null;
    vi.stubGlobal("fetch", vi.fn(async () => new Response(JSON.stringify(providerResponse()), { status: 200 })));
  });

  it("stops before managed-model authority when desktop beta access is denied", async () => {
    state.authorizationResponse = new Response(JSON.stringify({ error: { code: "forbidden" } }), {
      status: 403,
      headers: { "content-type": "application/json" },
    });
    const response = await POST(request());
    expect(response.status).toBe(403);
    expect(state.serviceCalls).toEqual([]);
    expect(fetch).not.toHaveBeenCalled();
  });

  it("refuses the companion alias on the generic completions route", async () => {
    const response = await POST(request({}, "pet"));
    expect(response.status).toBe(400);
    expect(await response.json()).toEqual({ error: "invalid_managed_request" });
    expect(fetch).not.toHaveBeenCalled();
  });

  it("rejects a protected account on a drifted reservation before sending content", async () => {
    const response = await POST(request({ "x-atum-workspace-protected": "1" }));
    expect(response.status).toBe(409);
    expect(await response.json()).toEqual({ error: "workspace_route_required" });
    expect(fetch).not.toHaveBeenCalled();
    expect(state.serviceCalls.some(call => call.name === "void_owner_managed_provider_attempt")).toBe(true);
    expect(state.serviceCalls.some(call => call.name === "finalize_owner_managed_unbilled_reservation")).toBe(true);
  });

  it("does not leak a provider error body", async () => {
    vi.stubGlobal("fetch", vi.fn(async () => new Response("upstream private diagnostic", { status: 500 })));
    const response = await POST(request());
    expect(response.status).toBe(502);
    expect(await response.json()).toEqual({ error: "provider_unavailable" });
  });

  it("maps provider rate limiting without exposing its body", async () => {
    vi.stubGlobal("fetch", vi.fn(async () => new Response(JSON.stringify({ error: { message: "quota internals" } }), { status: 429 })));
    const response = await POST(request());
    expect(response.status).toBe(429);
    expect(await response.json()).toEqual({ error: "provider_rate_limited", retryable: true });
    expect(state.serviceCalls.some((call) => call.name === "void_owner_managed_provider_attempt")).toBe(true);
    expect(state.serviceCalls.some((call) => call.name === "mark_owner_managed_reconciliation")).toBe(false);
    expect(state.serviceCalls.some((call) => call.name === "finalize_owner_managed_unbilled_reservation")).toBe(false);
  });

  it("holds reconciliation when a provider failure is ambiguous", async () => {
    vi.stubGlobal("fetch", vi.fn(async () => new Response("upstream private diagnostic", { status: 500 })));
    await POST(request());
    expect(state.serviceCalls.some((call) => call.name === "void_owner_managed_provider_attempt")).toBe(false);
    expect(state.serviceCalls.some((call) => call.name === "mark_owner_managed_reconciliation")).toBe(true);
  });

  it("holds reconciliation when provider usage is malformed", async () => {
    vi.stubGlobal("fetch", vi.fn(async () => new Response(JSON.stringify({ ...providerResponse(), model: "binh-minh" }), { status: 200 })));
    const response = await POST(request());
    expect(response.status).toBe(502);
    expect(await response.json()).toEqual({ error: "provider_usage_invalid" });
    expect(state.serviceCalls.some((call) => call.name === "mark_owner_managed_reconciliation")).toBe(true);
  });

  it("holds reconciliation when authoritative usage cannot persist", async () => {
    state.recordError = { message: "database unavailable" };
    const response = await POST(request());
    expect(response.status).toBe(503);
    expect(await response.json()).toEqual({ error: "usage_persistence_failed" });
    expect(state.serviceCalls.at(-1)?.name).toBe("mark_owner_managed_reconciliation");
  });

  it("re-emits reasoning depth in the provider's shape and never forwards the client copy", async () => {
    const fetchMock = vi.fn(async (_url: string, init?: RequestInit) => {
      void init;
      return new Response(JSON.stringify(providerResponse()), { status: 200 });
    });
    vi.stubGlobal("fetch", fetchMock);

    const response = await POST(new Request("https://atum.test/api/managed-model/chat/completions", {
      method: "POST",
      headers: { "x-atum-reservation-id": reservationId, "x-atum-request-id": requestId },
      body: JSON.stringify({
        model: "binh-minh",
        messages: [{ role: "user", content: "hello" }],
        reasoning_effort: "max",
        thinking: { type: "enabled" },
      }),
    }));

    expect(response.status).toBe(200);
    const sent = JSON.parse(String(fetchMock.mock.calls[0]?.[1]?.body));
    expect(sent.model).toBe("deepseek-v4-flash");
    expect(sent.reasoning_effort).toBe("max");
    expect(sent.thinking).toEqual({ type: "enabled" });
  });

  it("pins Workspace-restricted Gemini turns to the Vertex ZDR endpoint", async () => {
    state.provider = "openrouter";
    state.providerRoute = "google-vertex/global";
    state.providerModel = "google/gemini-2.5-flash";
    state.rateCacheMiss = 3000;
    state.rateOutput = 25000;
    const fetchMock = vi.fn(async (_url: string, _init?: RequestInit) =>
      new Response(JSON.stringify(openRouterResponse(state.providerModel)), { status: 200 }));
    vi.stubGlobal("fetch", fetchMock);

    const response = await POST(request());

    expect(response.status).toBe(200);
    expect(fetchMock).toHaveBeenCalledWith("https://openrouter.ai/api/v1/chat/completions", expect.any(Object));
    expect(JSON.parse(String(fetchMock.mock.calls[0]?.[1]?.body))).toMatchObject({
      model: "google/gemini-2.5-flash",
      provider: {
        only: ["google-vertex/global"],
        allow_fallbacks: false,
        data_collection: "deny",
        zdr: true,
      },
      reasoning: { max_tokens: 1024 },
    });
    expect(response.headers.get("x-atum-workspace-source-route")).toBe("1");
  });

  it("does not mark a drifted managed reservation as eligible for Workspace sources", async () => {
    state.provider = "openrouter";
    state.providerRoute = "google-vertex/global";
    state.providerModel = "google/gemini-2.5-flash-other";
    state.rateCacheMiss = 3000;
    state.rateOutput = 25000;
    const fetchMock = vi.fn(async (_url: string, _init?: RequestInit) =>
      new Response(JSON.stringify(openRouterResponse(state.providerModel)), { status: 200 }));
    vi.stubGlobal("fetch", fetchMock);

    const response = await POST(request());

    expect(response.status).toBe(200);
    expect(response.headers.get("x-atum-workspace-source-route")).toBeNull();
    expect(JSON.parse(String(fetchMock.mock.calls[0]?.[1]?.body))).toMatchObject({
      provider: { only: ["google-vertex/global"], allow_fallbacks: false, data_collection: "deny" },
    });
    expect(JSON.parse(String(fetchMock.mock.calls[0]?.[1]?.body)).provider.zdr).toBeUndefined();
  });

  it("maps a depth the upstream does not have onto one it does", async () => {
    state.accessAlias = "nhat-thuc";
    state.provider = "moonshot";
    state.providerModel = "kimi-k3";
    const fetchMock = vi.fn(async (_url: string, init?: RequestInit) => {
      void init;
      return new Response(JSON.stringify(moonshotResponse()), { status: 200 });
    });
    vi.stubGlobal("fetch", fetchMock);

    const response = await POST(new Request("https://atum.test/api/managed-model/chat/completions", {
      method: "POST",
      headers: { "x-atum-reservation-id": reservationId, "x-atum-request-id": requestId },
      body: JSON.stringify({
        model: "nhat-thuc",
        messages: [{ role: "user", content: "hello" }],
        reasoning_effort: "max",
      }),
    }));

    expect(response.status).toBe(200);
    expect(JSON.parse(String(fetchMock.mock.calls[0]?.[1]?.body)).reasoning_effort).toBe("high");
  });

  it("rejects a reasoning depth the edge does not advertise before dispatch", async () => {
    const response = await POST(new Request("https://atum.test/api/managed-model/chat/completions", {
      method: "POST",
      headers: { "x-atum-reservation-id": reservationId, "x-atum-request-id": requestId },
      body: JSON.stringify({
        model: "binh-minh",
        messages: [{ role: "user", content: "hello" }],
        reasoning_effort: "medium",
      }),
    }));

    expect(response.status).toBe(400);
    expect(await response.json()).toEqual({ error: "invalid_managed_request" });
    expect(fetch).not.toHaveBeenCalled();
  });

  it("keeps a tool continuation open without settling", async () => {
    vi.stubGlobal("fetch", vi.fn(async () => new Response(JSON.stringify(providerResponse("tool_calls")), { status: 200 })));
    const response = await POST(request());
    expect(response.status).toBe(200);
    expect(state.serviceCalls.some((call) => call.name === "settle_owner_managed_provider_run")).toBe(false);
    expect((await response.json()).model).toBe("binh-minh");
  });

  it("routes Nhật Thực through the fixed Moonshot origin and normalizes cached usage", async () => {
    state.accessAlias = "nhat-thuc";
    state.provider = "moonshot";
    state.providerModel = "kimi-k3";
    const fetchMock = vi.fn(async () => new Response(JSON.stringify(moonshotResponse()), { status: 200 }));
    vi.stubGlobal("fetch", fetchMock);

    const response = await POST(request({}, "nhat-thuc"));

    expect(response.status).toBe(200);
    expect((await response.json()).model).toBe("nhat-thuc");
    expect(fetchMock).toHaveBeenCalledWith("https://api.moonshot.ai/v1/chat/completions", expect.any(Object));
    expect(state.serviceCalls.find((call) => call.name === "record_owner_managed_provider_usage")?.args.payload)
      .toMatchObject({ prompt_cache_hit_tokens: 1, prompt_cache_miss_tokens: 2 });
  });

  it("voids an authorized attempt when a continuation asks for a different alias", async () => {
    const response = await POST(request({}, "nguyet-thuc"));
    expect(response.status).toBe(409);
    expect(await response.json()).toEqual({ error: "managed_dispatch_rejected" });
    expect(state.serviceCalls).toContainEqual({
      name: "void_owner_managed_provider_attempt",
      args: { target_attempt_id: attemptId, reason: "alias_or_provider_mismatch_unbilled" },
    });
    expect(state.serviceCalls.some((call) => call.name === "mark_owner_managed_reconciliation")).toBe(false);
    expect(state.serviceCalls.some((call) => call.name === "finalize_owner_managed_unbilled_reservation")).toBe(true);
  });

  it("voids a Moonshot attempt before dispatch when its hosted credential is absent", async () => {
    state.accessAlias = "nhat-thuc";
    state.provider = "moonshot";
    state.providerModel = "kimi-k3";
    delete process.env.ATUM_MANAGED_MOONSHOT_API_KEY;
    const response = await POST(request({}, "nhat-thuc"));
    expect(response.status).toBe(503);
    expect(await response.json()).toEqual({ error: "managed_model_unavailable" });
    expect(state.serviceCalls).toContainEqual({
      name: "void_owner_managed_provider_attempt",
      args: { target_attempt_id: attemptId, reason: "provider_credentials_unavailable_unbilled" },
    });
    expect(state.serviceCalls.some((call) => call.name === "finalize_owner_managed_unbilled_reservation")).toBe(true);
  });

  it("preserves a billed provider response when ledger settlement is pending", async () => {
    state.settlement = { data: { state: "reconciliation_pending" }, error: null };
    const response = await POST(request());
    expect(response.status).toBe(200);
    expect(response.headers.get("x-atum-settlement-state")).toBe("pending");
    expect(await response.json()).toMatchObject({ id: "provider-request-1", model: "binh-minh" });
  });

  it("marks and preserves a billed provider response when settlement RPC fails", async () => {
    state.settlement = { data: null, error: { message: "database unavailable" } };
    const response = await POST(request());
    expect(response.status).toBe(200);
    expect(response.headers.get("x-atum-settlement-state")).toBe("pending");
    expect(await response.json()).toMatchObject({ id: "provider-request-1", model: "binh-minh" });
    expect(state.serviceCalls).toContainEqual(expect.objectContaining({
      name: "mark_owner_managed_reconciliation",
      args: expect.objectContaining({ reason: "settlement_rpc_failed_after_usage_persisted" }),
    }));
  });

  it("passes claim binding to atomic server admission and fails before provider I/O", async () => {
    state.attemptError = { message: "owner_managed_claim_denied" };
    const claimId = "57000000-0000-4000-8000-000000000005";
    const response = await POST(request({ "x-atum-claim-id": claimId }));
    expect(response.status).toBe(403);
    expect(fetch).not.toHaveBeenCalled();
    expect(state.serviceCalls.find(call => call.name === "authorize_managed_request")).toMatchObject({ name: "authorize_managed_request", args: {
      target_request_id: requestId, target_reservation_id: reservationId, target_claim_id: claimId,
    } });
  });

  it.each([ ["owner_managed_claim_expired", 409, "claim_expired"],
    ["owner_managed_kill_switch", 503, "managed_model_disabled"] ])("preserves authority rejection %s", async (message, status, error) => {
    state.attemptError = { message: String(message) };
    const response = await POST(request());
    expect(response.status).toBe(status); expect(await response.json()).toEqual({ error });
  });

  it("releases a reservation when request validation fails before dispatch", async () => {
    const response = await POST(new Request("https://atum.test/api/managed-model/chat/completions", {
      method: "POST",
      headers: { "x-atum-reservation-id": reservationId, "x-atum-request-id": requestId },
      body: "not-json",
    }));

    expect(response.status).toBe(400);
    expect(state.serviceCalls).toContainEqual({
      name: "finalize_owner_managed_unbilled_reservation",
      args: {
        target_reservation_id: reservationId,
        target_subject_id: "57000000-0000-4000-8000-000000000003",
        reason: "invalid_managed_request_before_dispatch",
      },
    });
    expect(state.serviceCalls.some((call) => call.name === "authorize_managed_request")).toBe(false);
  });

  it("settles completed usage when the request-size cap closes a continuation", async () => {
    state.attemptError = { message: "owner_managed_provider_limit_exceeded" };
    state.finalization = { data: { state: "settlement_required" }, error: null };

    const response = await POST(request());

    expect(response.status).toBe(413);
    expect(await response.json()).toEqual({ error: "managed_request_too_large" });
    expect(state.serviceCalls.map((call) => call.name)).toContain("settle_owner_managed_provider_run");
  });

  it("maps Proton exhaustion before any completed call as an unsent turn", async () => {
    state.attemptError = { message: "insufficient_protons" };
    state.finalization = { data: { state: "released" }, error: null };

    const response = await POST(request());

    expect(response.status).toBe(402);
    expect(await response.json()).toEqual({ error: "insufficient_protons" });
    expect(state.serviceCalls).toContainEqual({
      name: "finalize_owner_managed_unbilled_reservation",
      args: {
        target_reservation_id: reservationId,
        target_subject_id: "57000000-0000-4000-8000-000000000003",
        reason: "insufficient_protons_during_turn",
      },
    });
    expect(fetch).not.toHaveBeenCalled();
  });

  it("marks Proton exhaustion after settled calls as a mid-turn failure", async () => {
    state.attemptError = { message: "insufficient_protons" };
    state.finalization = { data: { state: "settlement_required" }, error: null };

    const response = await POST(request());

    expect(response.status).toBe(402);
    expect(await response.json()).toEqual({ error: "insufficient_protons_mid_turn" });
    expect(state.serviceCalls.map((call) => call.name)).toContain("settle_owner_managed_provider_run");
  });

  it("treats exhaustion beside an in-flight sibling call as mid-turn, not unsent", async () => {
    state.attemptError = { message: "insufficient_protons" };
    state.finalization = { data: { state: "in_flight" }, error: null };

    const response = await POST(request());

    expect(response.status).toBe(402);
    expect(await response.json()).toEqual({ error: "insufficient_protons_mid_turn" });
    expect(state.serviceCalls.some((call) => call.name === "settle_owner_managed_provider_run")).toBe(false);
  });

  it("forwards the slid reservation expiry on a tool continuation", async () => {
    state.expiresAt = "2026-09-02T13:20:00.000Z";
    vi.stubGlobal("fetch", vi.fn(async () => new Response(JSON.stringify(providerResponse("tool_calls")), { status: 200 })));

    const response = await POST(request());

    expect(response.status).toBe(200);
    expect(response.headers.get("x-atum-reservation-expires-at")).toBe("2026-09-02T13:20:00.000Z");
  });

  it("omits the expiry header when authority does not report one", async () => {
    const response = await POST(request());

    expect(response.status).toBe(200);
    expect(response.headers.get("x-atum-reservation-expires-at")).toBeNull();
  });

  it("leaves an authorized in-flight reservation with its owning request", async () => {
    state.attemptError = { message: "owner_managed_provider_limit_exceeded" };
    state.finalization = { data: { state: "in_flight" }, error: null };

    const response = await POST(request());

    expect(response.status).toBe(413);
    expect(await response.json()).toEqual({ error: "managed_request_too_large" });
    expect(state.serviceCalls.map((call) => call.name)).toContain(
      "finalize_owner_managed_unbilled_reservation",
    );
    expect(state.serviceCalls.some((call) => call.name === "settle_owner_managed_provider_run")).toBe(false);
    expect(state.serviceCalls.some((call) => call.name === "mark_owner_managed_reconciliation")).toBe(false);
  });
  function useOpenRouter() {
    state.provider = "openrouter";
    state.providerModel = "deepseek/deepseek-v4-flash";
    const value = providerResponse();
    return { ...value, model: state.providerModel, usage: {
      prompt_tokens: 3, completion_tokens: 2, total_tokens: 5, cost: 0.00000123,
      prompt_tokens_details: { cached_tokens: 1 } }, choices: [{ finish_reason: "stop",
      message: { role: "assistant", content: "hello", reasoning: "gateway reasoning" } }] };
  }

  it("sends the server OpenRouter key and pinned route, records charged cost, and projects Hermes reasoning", async () => {
    const value = useOpenRouter();
    vi.stubGlobal("fetch", vi.fn(async () => Response.json(value)));
    const response = await POST(new Request("https://atum.test/api/managed-model/chat/completions", {
      method: "POST", headers: { "x-atum-reservation-id": reservationId, "x-atum-request-id": requestId },
      body: JSON.stringify({ model: "binh-minh", messages: [{ role: "user", content: "hi" }], reasoning_effort: "high" }),
    }));
    expect(response.status).toBe(200);
    const projected = await response.json();
    expect(projected.model).toBe("binh-minh");
    expect(projected.choices[0].message.reasoning_content).toBe("gateway reasoning");
    expect(fetch).toHaveBeenCalledWith("https://openrouter.ai/api/v1/chat/completions", expect.objectContaining({
      redirect: "error", headers: { authorization: "Bearer fixture-openrouter-secret", "content-type": "application/json" },
    }));
    const body = JSON.parse(vi.mocked(fetch).mock.calls[0]![1]!.body as string);
    expect(body.provider).toEqual({ only: ["nextbit/fp8"], allow_fallbacks: false, require_parameters: true,
      data_collection: "deny", max_price: { prompt: 0.15, completion: 0.35, request: 0 } });
    expect(body.reasoning).toEqual({ enabled: true, effort: "high" });
    expect(body.thinking).toBeUndefined();
    expect(state.serviceCalls.find(c => c.name === "record_owner_managed_provider_usage")?.args.payload)
      .toEqual(expect.objectContaining({ provider_cost_usd: "0.00000123", prompt_cache_hit_tokens: 1 }));
    expect(state.serviceCalls.some(c => c.name === "settle_owner_managed_provider_run")).toBe(true);
  });

  it.each(["route", "key"])("voids an OpenRouter dispatch with missing server %s before any HTTP", async (missing) => {
    useOpenRouter();
    if (missing === "route") state.providerRoute = null;
    else vi.stubEnv("ATUM_MANAGED_OPENROUTER_API_KEY", "");
    expect((await POST(request())).status).toBe(503);
    expect(fetch).not.toHaveBeenCalled();
    expect(state.serviceCalls.some(c => c.name === "void_owner_managed_provider_attempt")).toBe(true);
  });

  it("releases a definite OpenRouter insufficient-credit rejection", async () => {
    useOpenRouter();
    vi.stubGlobal("fetch", vi.fn(async () => Response.json({ error: { code: 402, message: "private" } }, { status: 402 })));
    expect((await POST(request())).status).toBe(502);
    expect(state.serviceCalls.some(c => c.name === "void_owner_managed_provider_attempt")).toBe(true);
    expect(state.serviceCalls.some(c => c.name === "finalize_owner_managed_unbilled_reservation")).toBe(true);
  });

  it.each(["missing-cost", "body-error", "billed-error", "body-interrupted"])("retains uncertain gateway cost for %s", async (scenario) => {
    const value = useOpenRouter();
    if (scenario === "body-interrupted") {
      vi.stubGlobal("fetch", vi.fn(async () => ({ ok: true, text: async () => { throw new Error("disconnect"); } } as unknown as Response)));
    } else {
      const body = scenario === "missing-cost" ? { ...value, usage: { ...value.usage, cost: null } }
        : scenario === "body-error" ? { error: { code: 500, message: "private" } }
          : { error: { code: 429 }, usage: { cost: 0.01 } };
      vi.stubGlobal("fetch", vi.fn(async () => Response.json(body, { status: scenario === "billed-error" ? 429 : 200 })));
    }
    expect((await POST(request())).status).toBe(scenario === "body-interrupted" ? 409 : 502);
    expect(state.serviceCalls.some(c => c.name === "mark_owner_managed_reconciliation")).toBe(true);
    expect(state.serviceCalls.some(c => c.name === "void_owner_managed_provider_attempt")).toBe(false);
    expect(state.serviceCalls.some(c => c.name === "record_owner_managed_provider_usage")).toBe(false);
  });

  it.each(["body", "choice"])("preserves billed evidence but hides a gateway %s error returned as HTTP 200", async (location) => {
    const value = useOpenRouter();
    const error = { code: 500, message: "private upstream diagnostic" };
    const body = location === "body" ? { ...value, error }
      : { ...value, choices: [{ finish_reason: "error", error }] };
    vi.stubGlobal("fetch", vi.fn(async () => Response.json(body)));
    const response = await POST(request());
    expect(response.status).toBe(502);
    expect(await response.json()).toEqual({ error: "provider_unavailable" });
    expect(state.serviceCalls.find(c => c.name === "record_owner_managed_provider_usage")?.args.payload)
      .toEqual(expect.objectContaining({ provider_cost_usd: "0.00000123" }));
    expect(state.serviceCalls.some(c => c.name === "mark_owner_managed_reconciliation")).toBe(true);
    expect(state.serviceCalls.some(c => c.name === "void_owner_managed_provider_attempt")).toBe(false);
    expect(state.serviceCalls.some(c => c.name === "settle_owner_managed_provider_run")).toBe(false);
  });

  it("accepts null error placeholders on an otherwise valid completion", async () => {
    const value = useOpenRouter();
    vi.stubGlobal("fetch", vi.fn(async () => Response.json({ ...value, error: null,
      choices: value.choices.map(choice => ({ ...choice, error: null })) })));
    expect((await POST(request())).status).toBe(200);
    expect(state.serviceCalls.some(c => c.name === "settle_owner_managed_provider_run")).toBe(true);
    expect(state.serviceCalls.some(c => c.name === "mark_owner_managed_reconciliation")).toBe(false);
  });

  it.each([undefined, []])("retains recorded cost when completion choices are absent: %j", async (choices) => {
    const value = useOpenRouter();
    vi.stubGlobal("fetch", vi.fn(async () => Response.json({ ...value, choices })));
    const response = await POST(request());
    expect(response.status).toBe(502);
    expect(await response.json()).toEqual({ error: "provider_unavailable" });
    expect(state.serviceCalls.some(c => c.name === "record_owner_managed_provider_usage")).toBe(true);
    expect(state.serviceCalls.some(c => c.name === "mark_owner_managed_reconciliation")).toBe(true);
    expect(state.serviceCalls.some(c => c.name === "settle_owner_managed_provider_run")).toBe(false);
  });

  it.each([["queued", 429, "managed_capacity_wait", true], ["in_progress", 409, "managed_request_in_progress", true],
    ["outcome_unknown", 409, "managed_request_outcome_unknown", false], ["cancelled", 409, "managed_request_cancelled", false],
    ["response_expired", 409, "managed_response_expired", false]])(
    "handles durable %s without replaying or finalizing work", async (admissionState, status, error, retryable) => {
      state.admission = { state: admissionState };
      const response = await POST(request());
      expect(response.status).toBe(status); expect(await response.json()).toEqual({ error, retryable });
      expect(fetch).not.toHaveBeenCalled();
      expect(state.serviceCalls.map(call => call.name)).toEqual(["authorize_execution_reservation", "authorize_managed_request"]);
      expect(response.headers.get("retry-after")).toBe(retryable ? "1" : null);
    });
  it("replays a durably completed response and privacy headers without provider dispatch", async () => {
    state.admission = { state: "replayed", body: { choices: [{ message: { content: "done" } }] },
      headers: { "x-atum-workspace-source-route": "1" } };
    const response = await POST(request());
    expect(response.status).toBe(200); expect(response.headers.get("x-atum-workspace-source-route")).toBe("1");
    expect(fetch).not.toHaveBeenCalled(); expect(state.serviceCalls.map(call => call.name)).toEqual(["authorize_execution_reservation", "authorize_managed_request"]);
  });
  it("records only the public result for reconnect recovery", async () => {
    expect((await POST(request())).status).toBe(200);
    expect(state.serviceCalls.at(-1)).toMatchObject({ name: "record_managed_response", args: {
      target_request_id: requestId, target_attempt_id: attemptId, response_body: { model: "binh-minh" },
    } });
  });
  it("retains an unknown dispatch after transport loss, with no blind retry", async () => {
    vi.stubGlobal("fetch", vi.fn(async () => { throw new Error("lost connection"); }));
    const response = await POST(request());
    expect(response.status).toBe(409);
    expect(await response.json()).toEqual({ error: "managed_request_outcome_unknown", retryable: false });
    expect(fetch).toHaveBeenCalledTimes(1);
  });

  it("hydrates and budgets protected instructions before provider admission", async () => {
    state.training = { instructions: "private instruction" };
    const response = await POST(request({ "x-atum-assistant-identity-id": requestId, "x-atum-conversation-id": "fixture-session" }));
    expect(response.status).toBe(200);
    expect(state.serviceCalls.slice(0, 2).map(call => call.name)).toEqual(["authorize_execution_reservation", "resolve_training_task"]);
    const payload = JSON.parse(String(vi.mocked(fetch).mock.calls[0]?.[1]?.body));
    expect(payload.messages[0].content).toContain("private instruction");
    const original = JSON.stringify({ model: "binh-minh", messages: [{ role: "user", content: "hello" }] });
    expect(state.serviceCalls.find(call => call.name === "authorize_managed_request")?.args.target_request_bytes)
      .toBeGreaterThan(Buffer.byteLength(original));
    expect(JSON.stringify(await response.json())).not.toContain("private instruction");
  });
  it.each(["training_required", "hire_paused"])("rejects private replay and releases unbilled funds after %s", async (code) => {
    state.trainingError = { message: code };
    state.admission = { state: "replayed", body: { choices: [] }, headers: {} };
    const response = await POST(request({ "x-atum-assistant-identity-id": requestId, "x-atum-conversation-id": "fixture-session" }));
    expect(response.status).toBe(403); expect(await response.json()).toEqual({ error: code });
    expect(state.serviceCalls.map(call => call.name)).toEqual([
        "authorize_execution_reservation", "resolve_training_task", "finalize_owner_managed_unbilled_reservation",
      ]); expect(fetch).not.toHaveBeenCalled();
  });

  it.each([16_384, 16_385])("enforces the private instruction byte budget before admission: %s", async (bytes) => {
    state.training = { instructions: "é".repeat(8192) + (bytes % 2 ? "a" : "") };
    const response = await POST(request({ "x-atum-assistant-identity-id": requestId, "x-atum-conversation-id": "fixture-session" }));
    expect(response.status).toBe(bytes === 16_384 ? 200 : 409);
    if (bytes > 16_384) {
      expect(await response.json()).toEqual({ error: "training_unavailable" });
      expect(state.serviceCalls.map(call => call.name)).toEqual([
        "authorize_execution_reservation", "resolve_training_task", "finalize_owner_managed_unbilled_reservation",
      ]);
      expect(fetch).not.toHaveBeenCalled();
    } else {
      expect(state.serviceCalls.find(call => call.name === "authorize_managed_request")?.args.target_request_bytes)
        .toBeGreaterThan(16_384);
    }
  });

  it("honors provider retry timing without shortening a long cooling period", () => {
    expect(providerRetryAfter("3600")).toBe(3600);
    expect(providerRetryAfter("Wed, 01 Jan 2031 00:01:00 GMT", Date.parse("2031-01-01T00:00:00Z"))).toBe(60);
    expect(providerRetryAfter("invalid")).toBe(1);
  });

});
