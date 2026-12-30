// @vitest-environment node
import {
  AGENT_LEARNING_TOOL_NAMES,
  HOST_AGENT_LEARNING_REQUEST_MAX_BYTES,
  HOST_AGENT_LEARNING_RESPONSE_MAX_BYTES,
  type AgentLearningToolName,
} from "@atum/protocol";
import { afterEach, describe, expect, it, vi } from "vitest";
vi.mock("server-only", () => ({}));
import * as agentLearningRoute from "../../app/api/mcp/agent-learning/route.ts";
import { agentLearningMcp } from "../agent-learning-mcp.ts";
import * as connectionRegistry from "../connection-device-flow.ts";
import { bridgeHeader, bridgeVersion, type AgentLearningTarget, type ConnectionServices } from "../connection-device-flow.ts";
import { TransportResponseTooLargeError } from "../connection-transport.ts";
import { domainRpcError } from "../domain-rpc-error.ts";

afterEach(() => vi.unstubAllEnvs());

const issuer = "https://mas.test/";
const macMatrixClient = "01J00000000000000000000001";
const macDomainClient = "01J00000000000000000000003";
const ownerId = "46500000-0000-4000-8000-000000000001";
const agentId = "46500000-0000-4000-8000-000000000002";
const computerId = "46500000-0000-4000-8000-000000000003";
const incarnationId = "46500000-0000-4000-8000-000000000004";

function rpcRequest(method: string, params: unknown = {}, headers: Record<string, string> = {}) {
  return new Request("https://shell.test/api/mcp/agent-learning", {
    method: "POST",
    headers: {
      authorization: "Bearer synthetic-owner-token",
      "content-type": "application/json",
      accept: "application/json, text/event-stream",
      ...headers,
    },
    body: JSON.stringify({ jsonrpc: "2.0", id: 1, method, params }),
  });
}

const call = (name = "memory", args: unknown = { action: "recall", target: "memory" }) =>
  rpcRequest("tools/call", { name, arguments: args });

function fixture(options: { enabled?: boolean; asAgent?: boolean } = {}) {
  if (options.enabled !== false) vi.stubEnv("ATUM_AGENT_LEARNING_MCP_ENABLED", "true");
  const rpcCalls: Array<{ rpc: string; args: Record<string, unknown> }> = [];
  const resolveCalls: Array<{ owner: string; tool: AgentLearningToolName; arguments: Record<string, unknown>; requestId: string }> = [];
  const hostCalls: AgentLearningTarget[] = [];

  const state = {
    active: true,
    asAgent: options.asAgent ?? false,
    masDown: false,
    sqlDown: false,
    rateAllowed: true,
    rateRetryAfter: 17,
    rateMalformed: false,
    userStatus: "active" as "active" | "locked" | "deactivated",
    token: {} as Record<string, unknown>,
    humanOwner: ownerId as string | null,
    primaryAvailable: true,
    primaryThrows: false,
    hostThrows: false,
    hostError: undefined as unknown,
    hostStatus: 200,
    hostContract: bridgeVersion as string | null,
    hostContentType: "application/json" as string | null,
    hostBody: undefined as string | null | undefined,
    hostResult: undefined as { tool: AgentLearningToolName; isError: boolean; text: string } | undefined,
    revokeDuringHost: false,
    expireDuringHost: false,
    swapOwnerDuringHost: false,
    lockDuringHost: false,
  };

  const mas = {
    introspect: vi.fn(async (token: string): Promise<unknown> => {
      if (state.masDown) throw new Error("private MAS outage");
      return {
        active: state.active && token === "synthetic-owner-token",
        sub: state.asAgent ? "AGENT" : "OWNER",
        client_id: state.asAgent ? "agent-client" : macMatrixClient,
        token_type: "access_token",
        nbf: 0,
        scope: "urn:matrix:client:api:* urn:matrix:client:device:DEVICE",
        ...state.token,
      };
    }),
    userStatus: vi.fn(async () => state.userStatus),
  };

  const rpc = vi.fn(async (name: string, args: Record<string, unknown>) => {
    rpcCalls.push({ rpc: name, args });
    if (state.sqlDown) throw domainRpcError(name, { code: "08006", message: "private database outage" });
    if (name === "owner_chats_agent_binding") {
      if (state.asAgent) {
        return { issuer, owner: ownerId, agent: agentId, masUser: "AGENT", ownerMasUser: "OWNER" };
      }
      throw domainRpcError(name, { code: "42501", message: "matrix_denied" });
    }
    if (name === "owner_mcp_human_binding") {
      return state.humanOwner;
    }
    if (name === "check_rate_limit") {
      if (state.rateMalformed) return { remaining: 1 };
      return [{ allowed: state.rateAllowed, retry_after_seconds: state.rateRetryAfter }];
    }
    throw new Error(`unexpected rpc: ${name}`);
  });

  const resolvePrimaryAgentLearning = vi.fn(async (
    owner: string,
    input: { tool: AgentLearningToolName; arguments: Record<string, unknown> },
    requestId: string,
  ): Promise<AgentLearningTarget | null> => {
    resolveCalls.push({ owner, tool: input.tool, arguments: input.arguments, requestId });
    if (state.primaryThrows) throw new Error("private db read failure");
    if (!state.primaryAvailable) return null;
    return {
      owner,
      agent: agentId,
      tool: input.tool,
      arguments: input.arguments,
      requestId,
      computer: computerId,
      incarnation: incarnationId,
      generation: 1,
    };
  });

  const agentLearning = vi.fn(async (target: AgentLearningTarget): Promise<Response> => {
    hostCalls.push(target);
    if (state.revokeDuringHost) state.humanOwner = null;
    if (state.expireDuringHost) state.active = false;
    if (state.swapOwnerDuringHost) state.humanOwner = "46500000-0000-4000-8000-000000000099";
    if (state.lockDuringHost) state.userStatus = "locked";
    if (state.hostError !== undefined) throw state.hostError;
    if (state.hostThrows) throw new Error("private g14 timeout");
    const headers = new Headers();
    if (state.hostContract !== null) headers.set(bridgeHeader, state.hostContract);
    if (state.hostContentType !== null) headers.set("content-type", state.hostContentType);
    const payload = state.hostBody === null
      ? null
      : (state.hostBody ?? JSON.stringify(
        state.hostResult ?? { tool: target.tool, isError: false, text: JSON.stringify({ entries: "private-memory-entry" }) },
      ));
    return new Response(payload, { status: state.hostStatus, headers });
  });

  const handle = agentLearningMcp({
    issuer,
    mas,
    rpc,
    resolvePrimaryAgentLearning,
    agentLearning,
  });

  return { state, mas, rpc, rpcCalls, resolvePrimaryAgentLearning, resolveCalls, agentLearning, hostCalls, handle };
}

async function parseErrorEnvelope(response: Response) {
  const body = await response.json();
  expect(body.jsonrpc).toBe("2.0");
  expect(body).toHaveProperty("id");
  expect(body.error.code).toEqual(expect.any(Number));
  expect(body.error.message).toEqual(expect.any(String));
  expect(body.result).toBeUndefined();
  return body;
}

describe("agent-learning MCP", () => {
  it("fails closed with 503 when ATUM_AGENT_LEARNING_MCP_ENABLED is not true", async () => {
    for (const value of [undefined, "false", "1"]) {
      if (value === undefined) vi.stubEnv("ATUM_AGENT_LEARNING_MCP_ENABLED", "");
      else vi.stubEnv("ATUM_AGENT_LEARNING_MCP_ENABLED", value);
      const f = fixture({ enabled: false });
      const response = await f.handle(call());
      expect(response.status).toBe(503);
      expect(response.headers.get("cache-control")).toBe("no-store");
      expect((await parseErrorEnvelope(response)).error.data).toEqual({ error: "unavailable" });
      expect(f.mas.introspect).not.toHaveBeenCalled();
      expect(f.rpc).not.toHaveBeenCalled();
      expect(f.agentLearning).not.toHaveBeenCalled();
    }
  });

  it("initializes statelessly and lists static 5 learning tools even when container is sleeping or missing", async () => {
    const f = fixture();
    f.state.primaryAvailable = false;
    f.state.hostThrows = true;

    const init = await f.handle(
      rpcRequest("initialize", { protocolVersion: "2025-11-25", capabilities: {}, clientInfo: { name: "test", version: "1" } }),
    );
    expect(init.status).toBe(200);
    expect(init.headers.get("mcp-session-id")).toBeNull();
    expect(init.headers.get("cache-control")).toBe("no-store");
    expect((await init.json()).result.capabilities).toEqual({ tools: {} });

    const listResp = await f.handle(rpcRequest("tools/list"));
    expect(listResp.status).toBe(200);
    const list = await listResp.json();
    expect(list.result.tools.map((t: { name: string }) => t.name)).toEqual([...AGENT_LEARNING_TOOL_NAMES]);
    const memoryTool = list.result.tools.find((t: { name: string }) => t.name === "memory");
    expect(memoryTool.inputSchema.properties.action.enum).toContain("recall");
    const sessionTool = list.result.tools.find((t: { name: string }) => t.name === "session_search");
    expect(sessionTool.inputSchema.properties.profile).toBeUndefined();

    expect((await f.handle(rpcRequest("ping"))).status).toBe(200);
    const notification = new Request("https://shell.test/api/mcp/agent-learning", {
      method: "POST",
      headers: {
        authorization: "Bearer synthetic-owner-token",
        "content-type": "application/json",
        accept: "application/json, text/event-stream",
      },
      body: JSON.stringify({ jsonrpc: "2.0", method: "notifications/initialized" }),
    });
    expect((await f.handle(notification)).status).toBe(202);
    expect(f.resolvePrimaryAgentLearning).not.toHaveBeenCalled();
    expect(f.agentLearning).not.toHaveBeenCalled();
    expect(f.rpcCalls.some((entry) => entry.rpc === "check_rate_limit")).toBe(false);
  });

  it("executes all 5 tools for a verified human owner with _meta['atum/untrusted'] and post-call reauth", async () => {
    for (const [tool, args] of [
      ["memory", { action: "recall", target: "memory" }],
      ["skills_list", {}],
      ["skill_view", { name: "deploy" }],
      ["skill_manage", { action: "patch", name: "deploy", old_string: "a", new_string: "b" }],
      ["session_search", { query: "status", limit: 5 }],
    ] as const) {
      const f = fixture();
      f.state.hostResult = { tool, isError: false, text: JSON.stringify({ ok: true, tool }) };
      const response = await f.handle(call(tool, args));
      expect(response.status).toBe(200);
      expect(response.headers.get("cache-control")).toBe("no-store");
      const body = await response.json();
      expect(body.result._meta).toEqual({ "atum/untrusted": true });
      expect(body.result.isError).toBeUndefined();
      expect(JSON.parse(body.result.content[0].text)).toEqual({ ok: true, tool });
      expect(f.hostCalls).toHaveLength(1);
      expect(f.hostCalls[0]).toMatchObject({ owner: ownerId, agent: agentId, tool, arguments: args });
      expect(f.mas.introspect).toHaveBeenCalledTimes(2);
      expect(f.rpcCalls.find((entry) => entry.rpc === "check_rate_limit")).toEqual({
        rpc: "check_rate_limit",
        args: { bucket_key: `agent-learning-mcp:${ownerId}`, limit_count: 60, window_seconds: 60 },
      });
    }
  });

  it("propagates tool-level isError: true with _meta['atum/untrusted'] from valid host response", async () => {
    const f = fixture();
    f.state.hostResult = { tool: "skill_view", isError: true, text: JSON.stringify({ error: "not_found" }) };
    const response = await f.handle(call("skill_view", { name: "missing" }));
    expect(response.status).toBe(200);
    const body = await response.json();
    expect(body.result._meta).toEqual({ "atum/untrusted": true });
    expect(body.result.isError).toBe(true);
    expect(JSON.parse(body.result.content[0].text)).toEqual({ error: "not_found" });
  });

  it("refuses cloud agent bearers (before.agent !== null) with 403 on both tools/list and tools/call", async () => {
    for (const req of [rpcRequest("tools/list"), call()]) {
      const f = fixture({ asAgent: true });
      const response = await f.handle(req);
      expect(response.status).toBe(403);
      expect((await parseErrorEnvelope(response)).error.data).toEqual({ error: "refused" });
      expect(f.resolvePrimaryAgentLearning).not.toHaveBeenCalled();
      expect(f.agentLearning).not.toHaveBeenCalled();
    }
  });

  it.each(["cookie", "origin"])("refuses %s header with 403 before MAS introspection", async (header) => {
    const f = fixture();
    f.state.masDown = true;
    const response = await f.handle(rpcRequest("tools/list", {}, { [header]: "synthetic" }));
    expect(response.status).toBe(403);
    expect((await parseErrorEnvelope(response)).error.data).toEqual({ error: "refused" });
    expect(f.mas.introspect).not.toHaveBeenCalled();
  });

  it("refuses non-human client_id, unbound human, and locked/deactivated user with 403", async () => {
    const nonHuman = fixture();
    nonHuman.state.token = { client_id: "01UNLISTEDCLIENT0000000000" };
    expect((await nonHuman.handle(call())).status).toBe(403);

    const unbound = fixture();
    unbound.state.humanOwner = null;
    expect((await unbound.handle(call())).status).toBe(403);

    for (const status of ["locked", "deactivated"] as const) {
      const locked = fixture();
      locked.state.userStatus = status;
      expect((await locked.handle(call())).status).toBe(403);
      expect(locked.agentLearning).not.toHaveBeenCalled();
    }
  });

  it.each([
    ["missing bearer", { authorization: "" }, {}],
    ["malformed bearer", { authorization: "Basic abc" }, {}],
    ["unknown bearer", { authorization: "Bearer wrong-token" }, {}],
    ["expired", {}, { exp: 1 }],
    ["wrong scope", {}, { scope: "openid urn:matrix:client:device:DEVICE" }],
    ["refresh token", {}, { token_type: "refresh_token" }],
    ["foreign issuer", {}, { iss: "https://foreign.test" }],
  ])("returns 401 with WWW-Authenticate: Bearer for %s", async (_label, headers, tokenOverrides) => {
    const f = fixture();
    f.state.token = tokenOverrides;
    const response = await f.handle(rpcRequest("tools/list", {}, headers));
    expect(response.status).toBe(401);
    expect(response.headers.get("www-authenticate")).toBe("Bearer");
    expect((await parseErrorEnvelope(response)).error.data).toEqual({ error: "unauthenticated" });
    expect(f.agentLearning).not.toHaveBeenCalled();
  });

  it("returns 405 with Allow: POST for non-POST methods", async () => {
    const f = fixture();
    const response = await f.handle(
      new Request("https://shell.test/api/mcp/agent-learning", {
        method: "GET",
        headers: { authorization: "Bearer synthetic-owner-token" },
      }),
    );
    expect(response.status).toBe(405);
    expect(response.headers.get("allow")).toBe("POST");
    expect(await response.text()).toBe("");
    expect(f.mas.introspect).not.toHaveBeenCalled();
  });

  it("returns 400 for query strings, malformed JSON, and JSON-RPC batches", async () => {
    const f = fixture();
    const withQuery = new Request("https://shell.test/api/mcp/agent-learning?owner=x", {
      method: "POST",
      headers: { authorization: "Bearer synthetic-owner-token", "content-type": "application/json" },
      body: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "ping" }),
    });
    expect((await f.handle(withQuery)).status).toBe(400);

    const badJson = new Request("https://shell.test/api/mcp/agent-learning", {
      method: "POST",
      headers: {
        authorization: "Bearer synthetic-owner-token",
        "content-type": "application/json",
        accept: "application/json, text/event-stream",
      },
      body: "{not-json",
    });
    expect((await f.handle(badJson)).status).toBe(400);

    const batch = new Request("https://shell.test/api/mcp/agent-learning", {
      method: "POST",
      headers: {
        authorization: "Bearer synthetic-owner-token",
        "content-type": "application/json",
        accept: "application/json, text/event-stream",
      },
      body: JSON.stringify([{ jsonrpc: "2.0", id: 1, method: "ping" }]),
    });
    expect((await f.handle(batch)).status).toBe(400);
    expect(f.agentLearning).not.toHaveBeenCalled();
  });

  it("returns 413 when request body exceeds 262,144 bytes (streamed and declared content-length)", async () => {
    const f = fixture();
    const oversized = new Request("https://shell.test/api/mcp/agent-learning", {
      method: "POST",
      headers: {
        authorization: "Bearer synthetic-owner-token",
        "content-type": "application/json",
        accept: "application/json, text/event-stream",
      },
      body: " ".repeat(HOST_AGENT_LEARNING_REQUEST_MAX_BYTES + 1),
    });
    const resp = await f.handle(oversized);
    expect(resp.status).toBe(413);
    expect((await parseErrorEnvelope(resp)).error.data).toEqual({ error: "invalid" });

    const declared = new Request("https://shell.test/api/mcp/agent-learning", {
      method: "POST",
      headers: {
        authorization: "Bearer synthetic-owner-token",
        "content-type": "application/json",
        "content-length": String(HOST_AGENT_LEARNING_REQUEST_MAX_BYTES + 1),
        accept: "application/json, text/event-stream",
      },
      body: "{}",
    });
    expect((await f.handle(declared)).status).toBe(413);
    expect(f.agentLearning).not.toHaveBeenCalled();
  });

  it("returns 429 with Retry-After when per-owner rate limit (60/60s) is exceeded", async () => {
    const f = fixture();
    f.state.rateAllowed = false;
    f.state.rateRetryAfter = 23;
    const response = await f.handle(call());
    expect(response.status).toBe(429);
    expect(response.headers.get("retry-after")).toBe("23");
    expect((await parseErrorEnvelope(response)).error.data).toEqual({ error: "rate_limited", retryAfter: 23 });
    expect(f.resolvePrimaryAgentLearning).not.toHaveBeenCalled();
    expect(f.agentLearning).not.toHaveBeenCalled();
  });

  it("returns 503 on MAS outage, DB outage, or malformed rate-limit verdict", async () => {
    const masDown = fixture();
    masDown.state.masDown = true;
    const masResp = await masDown.handle(call());
    expect(masResp.status).toBe(503);
    expect(await masResp.text()).not.toContain("private");

    const sqlDown = fixture();
    sqlDown.state.sqlDown = true;
    const sqlResp = await sqlDown.handle(call());
    expect(sqlResp.status).toBe(503);
    expect(await sqlResp.text()).not.toContain("private");

    const badRate = fixture();
    badRate.state.rateMalformed = true;
    expect((await badRate.handle(call())).status).toBe(503);

    const resolveDown = fixture();
    resolveDown.state.primaryThrows = true;
    const resolveResp = await resolveDown.handle(call());
    expect(resolveResp.status).toBe(503);
    expect(await resolveResp.text()).not.toContain("private");
  });

  it("rejects unknown tools (-32602) and non-object arguments without calling host", async () => {
    const f = fixture();
    const unknown = await f.handle(call("terminal", { command: "id" }));
    expect((await unknown.json()).error.code).toBe(-32602);
    const badArgs = await f.handle(call("memory", ["not-an-object"]));
    const badArgsBody = await parseErrorEnvelope(badArgs);
    expect([-32602, -32603]).toContain(badArgsBody.error.code);
    expect(f.resolvePrimaryAgentLearning).not.toHaveBeenCalled();
    expect(f.agentLearning).not.toHaveBeenCalled();
  });

  it("degrades cleanly to tool-level unavailable when container is missing/unenrolled/moving/sleeping/timed-out or host response is invalid", async () => {
    const cases: Array<[string, (f: ReturnType<typeof fixture>) => void]> = [
      ["no primary or unenrolled", (f) => { f.state.primaryAvailable = false; }],
      ["moving (409)", (f) => { f.state.hostStatus = 409; f.state.hostBody = JSON.stringify({ error: "runtime_unavailable" }); }],
      ["sleeping (503)", (f) => { f.state.hostStatus = 503; f.state.hostBody = JSON.stringify({ error: "runtime_unavailable" }); }],
      ["G14 timeout / throw", (f) => { f.state.hostThrows = true; }],
      ["missing contract header", (f) => { f.state.hostContract = null; }],
      ["wrong contract header", (f) => { f.state.hostContract = "atum.s2.host-bridge/0.0.1"; }],
      ["wrong content-type", (f) => { f.state.hostContentType = "text/plain"; }],
      ["malformed JSON", (f) => { f.state.hostBody = "{broken"; }],
      ["mismatched tool in response", (f) => { f.state.hostResult = { tool: "skills_list", isError: false, text: "{}" }; }],
      ["extra key in response", (f) => { f.state.hostBody = JSON.stringify({ tool: "memory", isError: false, text: "ok", extra: true }); }],
    ];

    for (const [label, configure] of cases) {
      const f = fixture();
      configure(f);
      const response = await f.handle(call("memory", { action: "recall", target: "memory" }));
      expect(response.status, label).toBe(200);
      const body = await response.json();
      expect(body.result._meta, label).toEqual({ "atum/untrusted": true });
      expect(body.result.isError, label).toBe(true);
      expect(JSON.parse(body.result.content[0].text), label).toEqual({ error: "unavailable" });
    }
  });

  it.each([HOST_AGENT_LEARNING_RESPONSE_MAX_BYTES, HOST_AGENT_LEARNING_RESPONSE_MAX_BYTES + 1])(
    "enforces 512 KiB UTF-8 host response cap at %s bytes",
    async (bytes) => {
      const f = fixture();
      const prefix = '{"tool":"memory","isError":false,"text":"';
      const suffix = '"}';
      const payloadBytes = bytes - Buffer.byteLength(prefix) - Buffer.byteLength(suffix);
      // Multibyte characters catch accidental UTF-16 length checks.
      const text = "é".repeat(Math.floor(payloadBytes / 2)) + "x".repeat(payloadBytes % 2);
      const raw = `${prefix}${text}${suffix}`;
      expect(Buffer.byteLength(raw, "utf8")).toBe(bytes);
      f.state.hostBody = raw;

      const response = await f.handle(call("memory", { action: "recall", target: "memory" }));
      expect(response.status).toBe(200);
      const body = await response.json();
      expect(body.result._meta).toEqual({ "atum/untrusted": true });
      if (bytes <= HOST_AGENT_LEARNING_RESPONSE_MAX_BYTES) {
        expect(body.result.isError).toBeUndefined();
        expect(body.result.content[0].text).toBe(text);
      } else {
        expect(body.result.isError).toBe(true);
        expect(JSON.parse(body.result.content[0].text)).toEqual({ error: "too_large" });
      }
    },
  );

  it("refuses post-call revocation, lock, binding swap (403) and token expiry (401) without leaking host response", async () => {
    for (const [label, mutate, expectedStatus] of [
      ["revoked binding", (f: ReturnType<typeof fixture>) => { f.state.revokeDuringHost = true; }, 403],
      ["swapped owner", (f: ReturnType<typeof fixture>) => { f.state.swapOwnerDuringHost = true; }, 403],
      ["locked user", (f: ReturnType<typeof fixture>) => { f.state.lockDuringHost = true; }, 403],
      ["expired token", (f: ReturnType<typeof fixture>) => { f.state.expireDuringHost = true; }, 401],
    ] as const) {
      const f = fixture();
      mutate(f);
      const response = await f.handle(call());
      expect(response.status, label).toBe(expectedStatus);
      if (expectedStatus === 401) {
        expect(response.headers.get("www-authenticate")).toBe("Bearer");
      }
      const text = await response.text();
      expect(text, label).not.toContain("private-memory-entry");
      expect(f.hostCalls).toHaveLength(1);
    }
  });

  it("classifies TransportResponseTooLargeError from mTLS as too_large after reauth, and refuses 403 if revoked", async () => {
    const f = fixture();
    f.state.hostError = new TransportResponseTooLargeError();
    const response = await f.handle(call("memory", { action: "recall", target: "memory" }));
    expect(response.status).toBe(200);
    const body = await response.json();
    expect(body.result._meta).toEqual({ "atum/untrusted": true });
    expect(body.result.isError).toBe(true);
    expect(JSON.parse(body.result.content[0].text)).toEqual({ error: "too_large" });
    expect(f.mas.introspect).toHaveBeenCalledTimes(2);

    const revoked = fixture();
    revoked.state.hostError = new TransportResponseTooLargeError();
    revoked.state.revokeDuringHost = true;
    const revokedResp = await revoked.handle(call("memory", { action: "recall", target: "memory" }));
    expect(revokedResp.status).toBe(403);
    expect((await parseErrorEnvelope(revokedResp)).error.data).toEqual({ error: "refused" });
    expect(revoked.mas.introspect).toHaveBeenCalledTimes(2);
  });

  it.each([204, 205])("handles bodyless %s host responses cleanly with reauth and unavailable error", async (status) => {
    for (const includeHeaders of [true, false]) {
      const f = fixture();
      f.state.hostStatus = status;
      f.state.hostBody = null;
      if (!includeHeaders) {
        f.state.hostContract = null;
        f.state.hostContentType = null;
      }
      const response = await f.handle(call("memory", { action: "recall", target: "memory" }));
      expect(response.status).toBe(200);
      const body = await response.json();
      expect(body.result._meta).toEqual({ "atum/untrusted": true });
      expect(body.result.isError).toBe(true);
      expect(JSON.parse(body.result.content[0].text)).toEqual({ error: "unavailable" });
      expect(f.mas.introspect).toHaveBeenCalledTimes(2);
    }
  });

  it("exports all non-POST HTTP verbs on route.ts returning 405 when enabled and 503 when disabled", async () => {
    const nonPostVerbs = ["GET", "HEAD", "PUT", "PATCH", "DELETE", "OPTIONS"] as const;
    for (const [name, value] of Object.entries({
      DOMAIN_ENABLED: "true",
      ISSUER: issuer,
      NATIVE_CLIENT_ID: macDomainClient,
      INTROSPECTION_CLIENT_ID: "reader",
      INTROSPECTION_CLIENT_SECRET: "test-reader",
      OPERATOR_CLIENT_ID: "operator",
      OPERATOR_CLIENT_SECRET: "test-operator",
      ADMIN_BASE_URL: "https://admin.test/",
    })) {
      vi.stubEnv(`ATUM_MATRIX_${name}`, value);
    }
    const connSpy = vi.spyOn(connectionRegistry, "connectionServices").mockReturnValue({
      resolvePrimaryAgentLearning: vi.fn(),
      agentLearning: vi.fn(),
    } as unknown as ConnectionServices);

    try {
      vi.stubEnv("ATUM_AGENT_LEARNING_MCP_ENABLED", "true");
      for (const verb of nonPostVerbs) {
        const response = await agentLearningRoute[verb](
          new Request("https://shell.test/api/mcp/agent-learning", { method: verb }),
        );
        expect(response.status, verb).toBe(405);
        expect(response.headers.get("allow"), verb).toBe("POST");
        expect(response.headers.get("cache-control"), verb).toBe("no-store");
      }

      vi.stubEnv("ATUM_AGENT_LEARNING_MCP_ENABLED", "false");
      for (const verb of nonPostVerbs) {
        const response = await agentLearningRoute[verb](
          new Request("https://shell.test/api/mcp/agent-learning", { method: verb }),
        );
        expect(response.status, verb).toBe(503);
        expect(response.headers.get("cache-control"), verb).toBe("no-store");
      }
    } finally {
      connSpy.mockRestore();
    }
  });
});
