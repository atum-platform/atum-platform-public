// @vitest-environment node
import { createHash } from "node:crypto";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

import { SUBSCRIPTION_RESPONSE_BYTE_LIMIT } from "@/lib/provider-connection-edge";
import { abortProviderCalls } from "@/lib/provider-connection-inflight";
import { providerCustody, sealProviderKey } from "@/lib/provider-connection-custody";

const owner = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
const agent = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb";
const invocation = "cccccccc-cccc-4ccc-8ccc-cccccccccccc";
const token = "A".repeat(43);
const plaintext = "sk-synthetic-opencode-go-key";
const key = Buffer.alloc(32, 7);
process.env.ATUM_PROVIDER_CONNECTION_SEALING_KEY = key.toString("base64url");

const state = vi.hoisted(() => ({
  calls: [] as { name: string; args: Record<string, unknown> }[],
  authorize: null as Record<string, unknown> | null,
  resolve: null as Record<string, unknown> | null,
  rateLimit: { allowed: true, remaining: 1_199, retry_after_seconds: 3_600 } as Record<string, unknown> | null,
  rateLimitError: null as { message: string } | null,
}));

vi.mock("server-only", () => ({}));
vi.mock("@/lib/supabase/service", () => ({
  createServiceRoleClient: () => ({ schema: () => ({ rpc: async (name: string, args: Record<string, unknown>) => {
    if (name === "check_rate_limit") {
      return state.rateLimitError
        ? { data: null, error: state.rateLimitError }
        : { data: [state.rateLimit], error: null };
    }
    state.calls.push({ name, args });
    if (name === "provider_connection_edge_authorize") return { data: state.authorize, error: null };
    if (name === "provider_connection_resolve") return { data: state.resolve, error: null };
    return { data: null, error: { message: `unexpected_${name}` } };
  } }) }),
}));

import { GET, POST } from "./route";

const grant = () => ({
  state: "active", owner, agent, invocation, provider: "opencode_go", model: "glm-5.2",
  effort: "high", connectionRevision: 1, contextBudget: 131072, outputBudget: 16384,
});
const ciphertext = () => sealProviderKey(plaintext, providerCustody()!, "opencode_go", owner);
const answer = {
  id: "synthetic-completion", object: "chat.completion", created: 1_793_148_000, model: "glm-5.2",
  choices: [{ index: 0, finish_reason: "stop", message: { role: "assistant", content: "synthetic answer" } }],
  usage: { prompt_tokens: 8, completion_tokens: 4, total_tokens: 12 },
};
const chat = { model: "glm-5.2", messages: [{ role: "user", content: "synthetic turn" }], stream: false };

function request(body: unknown = chat, value = token) {
  return new Request("https://api.atum.test/api/provider-connections/opencode-go/v1/chat/completions", {
    method: "POST",
    headers: { authorization: `Bearer ${value}`, "content-type": "application/json" },
    body: JSON.stringify(body),
  });
}

function jsonResponse(value: unknown, status = 200) {
  return new Response(JSON.stringify(value), { status, headers: { "content-type": "application/json" } });
}

describe("OpenCode Go subscription edge", () => {
  beforeEach(() => {
    state.calls = [];
    state.rateLimit = { allowed: true, remaining: 1_199, retry_after_seconds: 3_600 };
    state.rateLimitError = null;
    state.authorize = grant();
    state.resolve = { state: "connected", revision: 1, secretCiphertext: ciphertext(), keyVersion: 1 };
    vi.spyOn(console, "info").mockImplementation(() => {});
  });
  afterEach(() => { vi.unstubAllGlobals(); vi.restoreAllMocks(); });

  it("resolves the key server-side and spends exactly one upstream call", async () => {
    const seen: { auth: string; body?: Record<string, unknown> } = { auth: "" };
    const fetch = vi.fn(async (_url: string, init: RequestInit) => {
      seen.auth = new Headers(init.headers).get("authorization") ?? "";
      seen.body = JSON.parse(String(init.body));
      return jsonResponse(answer);
    });
    vi.stubGlobal("fetch", fetch);
    const response = await POST(request({ ...chat, reasoning_effort: "high" }));
    expect(response.status).toBe(200);
    expect(await response.json()).toEqual(answer);
    expect(seen.auth).toBe(`Bearer ${plaintext}`);
    expect(seen.body?.model).toBe("glm-5.2");
    expect(seen.body?.max_tokens).toBe(16384);
    expect(seen.body?.stream).toBe(false);
    expect(seen.body?.reasoning_effort).toBe("high");
    expect(fetch).toHaveBeenCalledTimes(1);
    expect(String(fetch.mock.calls[0]![0])).toBe("https://opencode.ai/zen/go/v1/chat/completions");
    const digest = createHash("sha256").update(token, "utf8").digest("hex");
    expect(state.calls).toEqual([
      { name: "provider_connection_edge_authorize", args: { p_token_digest: digest } },
      { name: "provider_connection_resolve", args: { p_owner: owner, p_provider: "opencode_go" } },
    ]);
    expect(JSON.stringify(state.calls)).not.toContain(plaintext);
  });

  it("never returns or logs the provider key", async () => {
    vi.stubGlobal("fetch", vi.fn(async () => jsonResponse(answer)));
    const response = await POST(request());
    const text = await response.text();
    expect(text).not.toContain(plaintext);
    expect(text).not.toContain("authorization");
    expect(JSON.stringify(vi.mocked(console.info).mock.calls)).not.toContain(plaintext);
  });

  it("refuses a missing or malformed grant token before any database call", async () => {
    expect((await POST(request(chat, "short"))).status).toBe(401);
    expect(state.calls).toEqual([]);
    expect((await GET()).status).toBe(405);
  });

  it("fails closed when the connection is revoked or replaced", async () => {
    state.authorize = { state: "revoked", reason: "connection_revoked" };
    const revoked = await POST(request());
    expect(revoked.status).toBe(403);
    expect(await revoked.json()).toEqual({ error: "subscription_unavailable", details: { reason: "connection_revoked" } });
    state.authorize = grant();
    state.resolve = { state: "connected", revision: 2, secretCiphertext: ciphertext(), keyVersion: 1 };
    const replaced = await POST(request());
    expect(replaced.status).toBe(403);
    expect(await replaced.json()).toEqual({ error: "subscription_unavailable", details: { reason: "connection_revoked" } });
  });

  it("rejects the body's model when it is not the grant's model", async () => {
    const response = await POST(request({ ...chat, model: "kimi-k3" }));
    expect(response.status).toBe(400);
    expect(await response.json()).toEqual({ error: "invalid_subscription_request" });
  });

  it("never falls back to Atum billing on an upstream auth failure", async () => {
    vi.stubGlobal("fetch", vi.fn(async () => jsonResponse({ error: { message: "invalid key" } }, 401)));
    const response = await POST(request());
    expect(response.status).toBe(502);
    expect(await response.json()).toEqual({ error: "subscription_rejected", details: { reason: "provider_auth" } });
    expect(state.calls.map((call) => call.name)).toEqual([
      "provider_connection_edge_authorize", "provider_connection_resolve",
    ]);
    expect(state.calls.some((call) => call.name.includes("managed"))).toBe(false);
  });

  it("refuses an oversize upstream Content-Length before reading a byte", async () => {
    let pulls = 0;
    const body = new ReadableStream<Uint8Array>({
      pull(controller) {
        pulls += 1;
        controller.enqueue(new TextEncoder().encode("{}"));
        controller.close();
      },
    }, { highWaterMark: 0 });
    vi.stubGlobal("fetch", vi.fn(async () => new Response(body, {
      status: 200,
      headers: { "content-length": String(SUBSCRIPTION_RESPONSE_BYTE_LIMIT + 1), "content-type": "application/json" },
    })));
    const response = await POST(request());
    expect(response.status).toBe(502);
    expect(await response.json()).toEqual({ error: "subscription_response_invalid" });
    expect(pulls).toBe(0);
  });

  it("abandons a streamed upstream body that crosses the byte cap", async () => {
    const chunk = new Uint8Array(64 * 1024);
    let pulls = 0;
    let cancelled = false;
    const body = new ReadableStream<Uint8Array>({
      pull(controller) {
        pulls += 1;
        if (pulls > 40) { controller.close(); return; }
        controller.enqueue(chunk);
      },
      cancel() { cancelled = true; },
    });
    vi.stubGlobal("fetch", vi.fn(async () => new Response(body, { status: 200 })));
    const response = await POST(request());
    expect(response.status).toBe(502);
    expect(await response.json()).toEqual({ error: "subscription_response_invalid" });
    expect(cancelled).toBe(true);
    expect(pulls).toBeLessThanOrEqual(34);
  });

  it("caps the projected content at the protocol maximum", async () => {
    const projected = (content: string) => ({
      ...answer,
      choices: [{ ...answer.choices[0], message: { role: "assistant", content } }],
    });
    vi.stubGlobal("fetch", vi.fn(async () => jsonResponse(projected("x".repeat(400_001)))));
    const refused = await POST(request());
    expect(refused.status).toBe(502);
    expect(await refused.json()).toEqual({ error: "subscription_response_invalid" });
    vi.stubGlobal("fetch", vi.fn(async () => jsonResponse(projected("x".repeat(400_000)))));
    expect((await POST(request())).status).toBe(200);
  });

  it("validates content type and body before resolving the sealed key", async () => {
    const fetch = vi.fn(async () => jsonResponse(answer));
    vi.stubGlobal("fetch", fetch);
    const noType = await POST(new Request(
      "https://api.atum.test/api/provider-connections/opencode-go/v1/chat/completions",
      { method: "POST", headers: { authorization: `Bearer ${token}` }, body: "{}" },
    ));
    expect(noType.status).toBe(400);
    for (const body of [{ ...chat, stream: true }, { ...chat, messages: [] }, { ...chat, extra: true }]) {
      expect((await POST(request(body))).status).toBe(400);
    }
    expect(new Set(state.calls.map((call) => call.name)))
      .toEqual(new Set(["provider_connection_edge_authorize"]));
    expect(fetch).not.toHaveBeenCalled();
  });

  it("fails closed when the owner edge limiter is unavailable", async () => {
    state.rateLimitError = { message: "rate_limit_unavailable" };
    const fetch = vi.fn(async () => jsonResponse(answer));
    vi.stubGlobal("fetch", fetch);
    const response = await POST(request());
    expect(response.status).toBe(503);
    expect(fetch).not.toHaveBeenCalled();
    expect(state.calls.map((call) => call.name)).toEqual(["provider_connection_edge_authorize"]);
  });

  it("refuses an owner over the edge budget without resolving the key", async () => {
    state.rateLimit = { allowed: false, remaining: 0, retry_after_seconds: 42 };
    const response = await POST(request());
    expect(response.status).toBe(429);
    expect(response.headers.get("retry-after")).toBe("42");
    expect(state.calls.map((call) => call.name)).toEqual(["provider_connection_edge_authorize"]);
  });

  it("aborts a revoke that arrives while the answer body is still streaming", async () => {
    let stream: ReadableStreamDefaultController<Uint8Array>;
    vi.stubGlobal("fetch", vi.fn(async (_url: string, init: RequestInit) => {
      const body = new ReadableStream<Uint8Array>({
        start(controller) {
          stream = controller;
          controller.enqueue(new TextEncoder().encode("{\"id\":"));
        },
      });
      init.signal?.addEventListener("abort", () => stream.error(new Error("aborted")));
      return new Response(body, { status: 200 });
    }));
    const pending = POST(request());
    await vi.waitFor(() => expect(vi.mocked(fetch).mock.calls.length).toBe(1));
    await new Promise((resolve) => setTimeout(resolve, 0));
    expect(abortProviderCalls(owner, "opencode_go")).toBe(1);
    const response = await pending;
    expect(response.status).toBe(409);
    expect(await response.json()).toEqual({ error: "subscription_revoked", details: { reason: "connection_revoked" } });
  });

  it("aborts an in-flight call when the owner disconnects", async () => {
    vi.stubGlobal("fetch", vi.fn((_url: string, init: RequestInit) => new Promise<Response>((_resolve, reject) => {
      init.signal?.addEventListener("abort", () => {
        const error = new Error("aborted");
        error.name = "AbortError";
        reject(error);
      });
    })));
    const pending = POST(request());
    await vi.waitFor(() => expect(vi.mocked(fetch).mock.calls.length).toBe(1));
    expect(abortProviderCalls(owner, "opencode_go")).toBe(1);
    const response = await pending;
    expect(response.status).toBe(409);
    expect(await response.json()).toEqual({ error: "subscription_revoked", details: { reason: "connection_revoked" } });
  });
});
