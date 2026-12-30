import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { test } from "node:test";
import { hostChats } from "./host-chats.ts";
import { authenticateSupervisor } from "./connection-mint.ts";
import { BoundaryError, bridgeHeader, bridgeVersion } from "./connection-device-flow.ts";
import type { MatrixChatsDomain, ChatsAnswer } from "./matrix-chats.ts";
import { MatrixAuthorityError, type Rpc } from "./matrix-authority.ts";
import { domainRpcError } from "./domain-rpc-error.ts";

const owner = "46500000-0000-4000-8000-000000000001";
const agent = "46500000-0000-4000-8000-000000000002";
const computer = "46500000-0000-4000-8000-000000000003";
const incarnation = "46500000-0000-4000-8000-000000000004";
const issuer = "https://mas.test/";
const runtime = "synthetic-runtime";
const binding = { owner, agent, computer, incarnation, generation: 1, audience: "owner",
  runtime: "hermes", state: "active", desired: "running" };
const identity = { ...binding, issuer, ownerMasUser: "OWNER", masUser: "AGENT" };
const envelope = (payload: unknown = { op: "list" }) => ({ owner, agent, generation: 1,
  operationId: "operation-one", processCredentialId: "a".repeat(64), effectId: "effect-one",
  source: { kind: "schedule", job: "morning-brief", scheduledAt: 1_794_528_000_000 }, payload });
function request(body: unknown = envelope(), headers: Record<string, string> = {}, query = "") {
  return new Request(`https://shell.test/api/matrix/v1/cloud/host/chats${query}`, { method: "POST",
    headers: { [bridgeHeader]: bridgeVersion, authorization: "Bearer synthetic-host-secret",
      "x-atum-computer": computer, "x-atum-incarnation": incarnation,
      "x-atum-runtime-credential": runtime, "content-type": "application/json", ...headers },
    body: JSON.stringify(body) });
}
function fixture(options: { answer?: ChatsAnswer; afterRead?: () => void } = {}) {
  const state = { binding: { ...binding }, identity: { ...identity }, revoked: false, allowed: true,
    ownerStatus: "active", agentStatus: "active" };
  const calls: unknown[] = [];
  const chats: MatrixChatsDomain = async (who, payload, context) => {
    calls.push({ who, payload, context }); options.afterRead?.();
    return options.answer ?? { status: 200, body: { rooms: [], truncated: false } };
  };
  const authenticate = authenticateSupervisor({
    enrollments: async () => state.allowed ? [{ computer, incarnation, owners: [owner],
      digest: createHash("sha256").update("synthetic-host-secret").digest("hex") }] : [],
    checkRuntime: async credential => {
      assert.equal(credential, runtime);
      if (state.revoked) throw new BoundaryError(403);
      return state.binding;
    },
  });
  const rpc: Rpc = async (name, args) => {
    assert.equal(name, "agent_runtime_chats_binding");
    assert.deepEqual(args, { p_credential: runtime, p_issuer: issuer });
    if (state.revoked) throw new BoundaryError(403);
    return state.identity;
  };
  const handle = hostChats({ issuer, authenticateSupervisor: authenticate, rpc, chats,
    mas: { userStatus: async ({ masUser }) => masUser === "OWNER" ? state.ownerStatus as "active" : state.agentStatus as "active" } });
  return { state, calls, handle };
}

test("scheduled list/read/search use the authenticated runtime owner, not a turn event", async () => {
  for (const payload of [{ op: "list", unreadOnly: true }, { op: "read", id: "!owner:chat.test" },
    { op: "search", query: "follow up" }]) {
    const f = fixture();
    const response = await f.handle(request(envelope(payload)));
    assert.equal(response.status, 200);
    assert.equal(response.headers.get(bridgeHeader), bridgeVersion);
    assert.equal(response.headers.get("cache-control"), "no-store");
    assert.deepEqual(await response.json(), { rooms: [], truncated: false });
    assert.deepEqual(f.calls, [{ who: { principal: owner, issuer, masUser: "OWNER" }, payload,
      context: { route: "cloud", agent, source: "schedule" } }]);
  }
});

test("owner turns use exactly the same reader and scope, with distinct audit source", async () => {
  const f = fixture();
  const body = { ...envelope(), source: { kind: "owner_turn", room: "!dm:chat.test", event: "$turn" } };
  assert.equal((await f.handle(request(body))).status, 200);
  assert.deepEqual(f.calls, [{ who: { principal: owner, issuer, masUser: "OWNER" }, payload: { op: "list" },
    context: { route: "cloud", agent, source: "owner_turn" } }]);
});

test("foreign owner/agent/epoch and untrusted, old-path or revoked bindings never read", async () => {
  const cases: Array<(f: ReturnType<typeof fixture>) => void> = [
    f => { f.state.revoked = true; }, f => { f.state.allowed = false; },
    f => { f.state.binding.owner = agent; }, f => { f.state.binding.agent = owner; },
    f => { f.state.binding.generation = 2; }, f => { f.state.binding.runtime = "controller"; },
    f => { f.state.binding.desired = "stopped"; }, f => { f.state.binding.audience = "company"; },
    f => { f.state.identity.owner = agent; }, f => { f.state.identity.agent = owner; },
    f => { f.state.identity.generation = 2; }, f => { f.state.identity.issuer = "https://foreign.test/"; },
    f => { f.state.identity.incarnation = owner; }, f => { f.state.ownerStatus = "locked"; },
    f => { f.state.agentStatus = "deactivated"; },
  ];
  for (const arrange of cases) {
    const f = fixture(); arrange(f);
    assert.equal((await f.handle(request())).status, 403);
    assert.deepEqual(f.calls, []);
  }
});

test("revocation, same-generation replacement, enrollment loss and MAS loss during I/O discard data", async () => {
  for (const change of ["revoked", "allowed", "generation", "identity", "mas"] as const) {
    const f = fixture({ afterRead: () => {
      if (change === "revoked") f.state.revoked = true;
      if (change === "allowed") f.state.allowed = false;
      if (change === "generation") f.state.binding.generation++;
      if (change === "identity") f.state.identity.ownerMasUser = "REPLACED";
      if (change === "mas") f.state.ownerStatus = "locked";
    } });
    const response = await f.handle(request());
    assert.equal(response.status, 403, change);
    assert.deepEqual(await response.json(), { state: "refused" });
    assert.equal(f.calls.length, 1);
  }
});

test("only the enrolled host plus runtime credential may attest source and binding", async () => {
  for (const headers of [{ authorization: "Bearer synthetic-process" }, { "x-atum-runtime-credential": "" },
    { origin: "https://evil.test" }, { cookie: "session=owner" }, { "x-atum-principal": owner }]) {
    const f = fixture();
    assert.ok([401, 403].includes((await f.handle(request(envelope(), headers))).status));
    assert.deepEqual(f.calls, []);
  }
});

test("strict bounded read-only payload and trusted envelope: no model authority or write operations", async () => {
  for (const body of [{ ...envelope(), owner: agent }, { ...envelope(), agent: owner }, { ...envelope(), generation: 0 },
    { ...envelope(), source: { kind: "schedule" } }, { ...envelope(), source: { kind: "schedule", job: "brief", scheduledAt: true } },
    { ...envelope(), extra: "ignored?" }, envelope({ op: "send", id: "!a:b" }), envelope({ op: "list", owner }),
    envelope({ op: "search", query: "x".repeat(9000) })]) {
    const f = fixture();
    assert.ok([400, 403].includes((await f.handle(request(body))).status));
    assert.deepEqual(f.calls, []);
  }
  const f = fixture();
  assert.equal((await f.handle(request(envelope(), {}, "?owner=foreign"))).status, 400);
  assert.equal((await f.handle(request(envelope(), { [bridgeHeader]: "wrong" }))).status, 409);
  assert.equal((await f.handle(request(envelope(), { "content-type": "text/plain" }))).status, 400);
});

test("reader's closed errors and Retry-After survive; unknown authority is unavailable, never empty", async () => {
  for (const answer of [{ status: 404, body: { error: "not_found" } },
    { status: 503, body: { error: "unavailable" } },
    { status: 429, body: { error: "rate_limited" }, headers: { "Retry-After": "17" } }]) {
    const f = fixture({ answer }); const response = await f.handle(request());
    assert.equal(response.status, answer.status);
    assert.deepEqual(await response.json(), answer.body);
    assert.equal(response.headers.get("retry-after"), answer.headers?.["Retry-After"] ?? null);
  }
  const f = fixture(); f.state.ownerStatus = "unknown";
  const response = await f.handle(request());
  assert.equal(response.status, 503);
  assert.deepEqual(await response.json(), { state: "unavailable" });
});

test("G12 denials are typed refusals; contention and unknown SQL failures remain unavailable", () => {
  for (const message of ["runtime_credential_denied", "runtime_stale", "runtime_ineligible", "matrix_denied"]) {
    const failure = domainRpcError("agent_runtime_chats_binding", { code: "P0001", message });
    assert.ok(failure instanceof MatrixAuthorityError);
    assert.equal(failure.status, 403);
  }
  for (const error of [{ code: "40001", message: "runtime_stale" }, { code: "XX000", message: "unknown" },
    { code: "XX000", message: "runtime_stale" }]) {
    const failure = domainRpcError("agent_runtime_chats_binding", error);
    assert.ok(failure instanceof MatrixAuthorityError);
    assert.equal(failure.status, 503);
  }
});
