import assert from "node:assert/strict";
import { test } from "node:test";
import { MatrixAuthorityError, matrixDomainHandler, matrixRpcError, type MasAuthority, type Rpc } from "./matrix-authority.ts";

// From one account to many (0150): per-owner bounds reach the client as 429 with
// Retry-After, and pending provider operations and compensation leave redacted reason codes.
const issuer = "https://mas.example/";
const id = (n: number) => `15000000-0000-4000-8000-${String(n).padStart(12, "0")}`;
const owner = { issuer, subject: "MAS-owner", principal: id(1) };
const executorId = id(2);
const binding = { issuer, action: "create", operationId: id(3), sessionId: null, deviceId: "AGENT150",
  agentPrincipal: id(4), masUser: "MASagent", userId: "@agent:example" };
const secret = "test-agent-secret-150";
const request = (method: string, body: unknown) => new Request("https://api.example/api/matrix/v1/local-hermes", {
  method, headers: { authorization: "Bearer test-human-150", "content-type": "application/json" }, body: JSON.stringify(body),
});
function fixture(options: { rpc?: Rpc; session?: MasAuthority["session"]; agentUser?: MasAuthority["agentUser"];
  report?: (event: string, fields: Record<string, unknown>) => void } = {}) {
  const calls: Array<{ name: string; args: any }> = [];
  const events: Array<{ event: string; fields: Record<string, unknown> }> = [];
  // The 503 line (R6) is not a provider-pending event: kept apart so these tests keep asserting only those.
  const lines503: Array<Record<string, unknown>> = [];
  const handle = matrixDomainHandler({ issuer, nativeClientId: "native" }, {
    async userStatus() { return "active"; },
    async introspect() {
      return { active: true, client_id: "native", sub: owner.subject, token_type: "access_token", scope: "openid",
        nbf: Date.now() / 1000 - 10, exp: Date.now() / 1000 + 3600 };
    },
    async session(action, args) {
      calls.push({ name: action, args });
      if (options.session) return options.session(action, args);
      return { data: { id: "MASsession150", attributes: { access_token: secret, expires_at: new Date(Date.now() + 3600000).toISOString() } } };
    },
    async agentUser(username, displayName) {
      calls.push({ name: "agentUser", args: { username, displayName } });
      if (options.agentUser) return options.agentUser(username, displayName);
      return { id: "01MASAGENT", matrixUser: `@${username}:example` };
    },
  }, async (name, args) => {
    calls.push({ name, args });
    if (name === "matrix_resolve_principal") return owner;
    if (name === "matrix_executor_mas_binding") return { ...binding, appId: null };
    if (options.rpc) return options.rpc(name, args);
    if (name === "matrix_executor_begin") return binding;
    if (name === "matrix_executor_finish") return true;
    return null;
  }, undefined, undefined, undefined, undefined, (event, fields) => {
    if (event === "atum_matrix_503") { lines503.push(fields); return; }
    events.push({ event, fields });
    options.report?.(event, fields);
  });
  return { handle, calls, events, lines503 };
}
// Every reason code is a fixed word; no field may carry a credential or provider text.
function redacted(events: Array<{ event: string; fields: Record<string, unknown> }>) {
  const text = JSON.stringify(events);
  assert.doesNotMatch(text, /secret|Bearer|MASsession|hidden|provider detail|agent-[0-9a-f]{20}/);
  for (const { fields } of events) for (const [key, value] of Object.entries(fields)) {
    assert.ok(typeof value === "boolean" || key === "executor" && value === executorId || /^[a-z_]+$/.test(String(value)), `${key}=${value}`);
  }
}

test("SQL errors map to redacted statuses; a per-owner bound is 429 with bounded Retry-After", () => {
  const cases: Array<[Parameters<typeof matrixRpcError>[0], number, number | undefined]> = [
    [{ code: "PT429", message: "matrix_rate_limited", details: "42" }, 429, 42],
    [{ code: "PT429", message: "matrix_rate_limited", details: "86400" }, 429, 86400],
    [{ code: "PT429", message: "matrix_rate_limited", details: "0" }, 429, 3600],
    [{ code: "PT429", message: "matrix_rate_limited", details: "86401" }, 429, 3600],
    [{ code: "PT429", message: "matrix_rate_limited", details: "4.5" }, 429, 3600],
    [{ code: "PT429", message: "matrix_rate_limited", details: null }, 429, 3600],
    [{ code: "PT409", message: "matrix_quota" }, 409, undefined],
    [{ code: "P0001", message: "matrix_not_found" }, 404, undefined],
    [{ code: "42501", message: "permission denied" }, 403, undefined],
    [{ code: "P0001", message: "matrix_denied" }, 403, undefined],
    [{ code: "P0001", message: "matrix_conflict" }, 403, undefined],
    [{ code: "P0001", message: "matrix_invalid" }, 400, undefined],
    [{ code: "23514", message: "check violation" }, 400, undefined],
    [{ code: "P0001", message: "matrix_pending" }, 503, undefined],
    [{ code: "XX000", message: "secret internal detail" }, 503, undefined],
  ];
  for (const [error, status, retry] of cases) {
    const mapped = matrixRpcError(error);
    assert.ok(mapped instanceof MatrixAuthorityError);
    assert.equal(mapped.status, status, JSON.stringify(error));
    assert.equal(mapped.retryAfterSeconds, retry, JSON.stringify(error));
    assert.doesNotMatch(mapped.message, /secret|detail|rate_limited/);
  }
});

test("an enrollment past its owner's bound answers 429 with Retry-After and never reaches MAS", async () => {
  for (const method of ["POST", "DELETE"]) {
    const f = fixture({ rpc: async name => {
      if (name === "matrix_executor_begin") throw matrixRpcError({ code: "PT429", message: "matrix_rate_limited", details: "42" });
      return null;
    } });
    const response = await f.handle(request(method, { executorId }), "executor");
    assert.equal(response.status, 429, method);
    assert.equal(response.headers.get("retry-after"), "42");
    assert.equal(response.headers.get("cache-control"), "no-store");
    assert.deepEqual(await response.json(), { error: "matrix_429" });
    assert.ok(!f.calls.some(c => ["create", "rotate", "revoke"].includes(c.name)), "no MAS session is created, re-issued or revoked");
    assert.deepEqual(f.events, [], "a refusal is an answer, not a pending provider operation");
  }
});

test("an unknown create is reported by executor UUID and never retried", async () => {
  const f = fixture({ session: async () => { throw new Error("hidden provider detail"); } });
  const response = await f.handle(request("POST", { executorId }), "executor");
  assert.equal(response.status, 503);
  assert.doesNotMatch(await response.text(), /hidden|executor/);
  assert.equal(f.calls.filter(c => c.name === "create").length, 1);
  assert.deepEqual(f.events, [{ event: "atum_matrix_executor_pending", fields: { executor: executorId, reason: "create_outcome_unknown" } }]);
  redacted(f.events);
  // R6: the same failure leaves one structural 503 line, naming the route and the closed reason only.
  assert.equal(f.lines503.length, 1);
  assert.deepEqual({ ...f.lines503[0], ms: 0 }, { route: "executor", reason: "mas_unavailable", ms: 0 });
});

test("an unusable provider response is reported: this request cannot name the session to revoke", async () => {
  const f = fixture({ session: async () => ({ data: { id: "bad session!", attributes: { access_token: secret } } }) });
  assert.equal((await f.handle(request("POST", { executorId }), "executor")).status, 503);
  assert.deepEqual(f.events, [{ event: "atum_matrix_executor_pending", fields: { executor: executorId, reason: "create_response_unusable" } }]);
  assert.ok(!f.calls.some(c => c.name === "revoke"));
  redacted(f.events);
});

test("a failed re-issue withdraws and revokes the known session, and reports each step", async () => {
  const rotating = { ...binding, action: "rotate", sessionId: "MASsession150" };
  for (const [revokeFails, expected] of [[false, { fenced: true, revoked: true, terminal: true }],
    [true, { fenced: true, revoked: false, terminal: false }]] as const) {
    const f = fixture({
      rpc: async (name, args) => name === "matrix_executor_begin" ? { ...rotating, action: args.p_action === "revoke" ? "revoke" : "rotate" } : null,
      session: async action => { if (action === "rotate" || revokeFails) throw new Error("hidden provider detail"); return null; },
    });
    assert.equal((await f.handle(request("POST", { executorId }), "executor")).status, 503);
    // The order is the safety: local authority is withdrawn before MAS revokes, and the
    // row is marked terminal only after MAS confirms.
    assert.deepEqual(f.calls.filter(c => c.name !== "matrix_resolve_principal").map(c => c.name === "matrix_executor_begin"
      ? `begin:${c.args.p_action}` : c.name), ["matrix_executor_mas_binding", "begin:enroll", "rotate", "begin:revoke", "revoke",
      ...(revokeFails ? [] : ["matrix_executor_revoked"])]);
    assert.deepEqual(f.events, [{ event: "atum_matrix_executor_compensation",
      fields: { executor: executorId, reason: "rotate_failed", ...expected } }]);
    redacted(f.events);
  }
});

test("compensation after a received credential reports why it failed and how far cleanup got", async () => {
  const scenarios: Array<{ name: string; session: MasAuthority["session"]; finish: unknown; fields: Record<string, unknown> }> = [
    { name: "finish rejected", session: async () => ({ data: { id: "MASsession150", attributes: { access_token: secret,
      expires_at: new Date(Date.now() + 3600000).toISOString() } } }), finish: false,
      fields: { reason: "finish_rejected", fenced: true, recorded: true, revoked: true, terminal: true } },
    // The runbook's provider-contract failure: a malformed expiry cannot be recorded, and
    // when revocation also fails only the exact-UUID operator recovery remains.
    { name: "malformed expiry, revocation down", session: async action => {
      if (action === "revoke") throw new Error("hidden provider detail");
      return { data: { id: "MASsession150", attributes: { access_token: secret, expires_at: "not a date" } } };
    }, finish: true, fields: { reason: "credential_invalid", fenced: true, recorded: false, revoked: false, terminal: false } },
  ];
  for (const scenario of scenarios) {
    const f = fixture({ session: scenario.session, rpc: async (name, args) => {
      if (name === "matrix_executor_begin") return args.p_action === "revoke" ? { ...binding, action: "pending" } : binding;
      if (name === "matrix_executor_finish") return scenario.finish;
      return null;
    } });
    const response = await f.handle(request("POST", { executorId }), "executor");
    assert.equal(response.status, 503, scenario.name);
    assert.doesNotMatch(await response.text(), new RegExp(secret));
    // Fence first, then record the session on the fenced row, then revoke, then terminal.
    const recorded = scenario.fields.recorded === true;
    assert.deepEqual(f.calls.filter(c => c.name !== "matrix_resolve_principal").map(c => c.name === "matrix_executor_begin"
      ? `begin:${c.args.p_action}` : c.name), ["matrix_executor_mas_binding", "begin:enroll", "create",
      ...(scenario.fields.reason === "credential_invalid" ? [] : ["matrix_executor_finish"]),
      "begin:revoke", ...(recorded ? ["matrix_executor_finish"] : []), "revoke",
      ...(scenario.fields.terminal === true ? ["matrix_executor_revoked"] : [])], scenario.name);
    assert.deepEqual(f.events, [{ event: "atum_matrix_executor_compensation", fields: { executor: executorId, ...scenario.fields } }], scenario.name);
    redacted(f.events);
  }
});

test("withdrawal reports an unknown session and each unconfirmed revocation step", async () => {
  const pending = fixture({ rpc: async name => name === "matrix_executor_begin" ? { ...binding, action: "pending" } : null });
  assert.equal((await pending.handle(request("DELETE", { executorId }), "executor")).status, 503);
  assert.deepEqual(pending.events, [{ event: "atum_matrix_executor_pending", fields: { executor: executorId, reason: "session_unknown" } }]);
  const known = { ...binding, action: "revoke", sessionId: "MASsession150" };
  const provider = fixture({ rpc: async name => name === "matrix_executor_begin" ? known : null,
    session: async () => { throw new Error("hidden provider detail"); } });
  assert.equal((await provider.handle(request("DELETE", { executorId }), "executor")).status, 503);
  assert.deepEqual(provider.events, [{ event: "atum_matrix_executor_revoke_unconfirmed",
    fields: { executor: executorId, reason: "provider_revoke_failed" } }]);
  const terminal = fixture({ rpc: async name => {
    if (name === "matrix_executor_begin") return known;
    if (name === "matrix_executor_revoked") throw new MatrixAuthorityError(503);
    return null;
  }, session: async () => null });
  assert.equal((await terminal.handle(request("DELETE", { executorId }), "executor")).status, 503);
  assert.deepEqual(terminal.events, [{ event: "atum_matrix_executor_revoke_unconfirmed",
    fields: { executor: executorId, reason: "terminal_record_failed" } }]);
  const done = fixture({ rpc: async name => name === "matrix_executor_begin" ? known : null, session: async () => null });
  assert.equal((await done.handle(request("DELETE", { executorId }), "executor")).status, 204);
  assert.deepEqual(done.events, []);
  redacted([...pending.events, ...provider.events, ...terminal.events]);
});

test("an unconfirmed MAS account create while provisioning is reported by kind, never by name", async () => {
  const username = "agent-0123456789abcdef0123";
  const failing: MasAuthority["agentUser"] = async () => { throw new Error("hidden provider detail"); };
  const first = fixture({ agentUser: failing, rpc: async name => name === "matrix_agent_provision_begin" ? { state: "create", username } : null });
  const assistant = new Request("https://api.example/api/matrix/v1/assistant", { method: "POST",
    headers: { authorization: "Bearer test-human-150", "content-type": "application/json" }, body: "{}" });
  assert.equal((await first.handle(assistant, "assistant")).status, 503);
  assert.deepEqual(first.events, [{ event: "atum_matrix_provision_pending", fields: { kind: "default", reason: "mas_user_unconfirmed" } }]);
  const created = fixture({ agentUser: failing, rpc: async name => name === "matrix_agent_create_begin"
    ? { state: "create", username, displayName: "Second" } : null });
  const agents = new Request("https://api.example/api/matrix/v1/agents", { method: "POST",
    headers: { authorization: "Bearer test-human-150", "content-type": "application/json" },
    body: JSON.stringify({ requestId: id(9), displayName: "Second" }) });
  assert.equal((await created.handle(agents, "agents")).status, 503);
  assert.deepEqual(created.events, [{ event: "atum_matrix_provision_pending", fields: { kind: "agent", reason: "mas_user_unconfirmed" } }]);
  redacted([...first.events, ...created.events]);
});

test("a failing reporter never changes an outcome", async () => {
  const f = fixture({ report: () => { throw new Error("log sink down"); },
    session: async () => { throw new Error("hidden provider detail"); } });
  assert.equal((await f.handle(request("POST", { executorId }), "executor")).status, 503);
  const ok = fixture({ report: () => { throw new Error("log sink down"); } });
  const response = await ok.handle(request("POST", { executorId }), "executor");
  assert.equal(response.status, 200);
  assert.equal((await response.json()).accessToken, secret);
});
