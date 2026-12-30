import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { test } from "node:test";

import { companyAIIdentityController, companyAIIdentityNative, type CompanyAIMasAuthority } from "./company-ai-identity.ts";
import { MatrixAuthorityError } from "./matrix-authority.ts";

const issuer = "https://company-ai.test/";
const controller = "75000000-0000-4000-8000-000000000001";
const company = "75000000-0000-4000-8000-000000000002";
const agent = "75000000-0000-4000-8000-000000000003";
const executor = "75000000-0000-4000-8000-000000000004";
const home = "75000000-0000-4000-8000-000000000005";
const holder = "75000000-0000-4000-8000-000000000006";
const requestId = "75000000-0000-4000-8000-000000000007";
const operationId = "75000000-0000-4000-8000-000000000008";
const actor = { issuer, subject: "OWNER", principal: "75000000-0000-4000-8000-000000000009" };
const bearer = "c".repeat(43);
const leaseToken = "l".repeat(64);
const accessToken = "a".repeat(32);
const userId = "@agent-0123456789abcdef0123:company-ai.test";
const masUser = "01COMPANYAI";
const sessionId = "COMPANYAISESSION";
const credentialDigest = (value: string) => createHash("sha256").update(value, "utf8").digest("hex");

function publicBinding(overrides: Record<string, unknown> = {}) {
  return {
    schemaVersion: 1,
    owner: { kind: "company", companyId: company },
    agentPrincipal: agent,
    agentUserId: userId,
    executorId: executor,
    deviceId: "COMPANY_COS_DEVICE",
    assignmentEpoch: 1,
    assignmentState: "active",
    homeId: home,
    homeEpoch: 1,
    executorTerm: 1,
    storeGeneration: 1,
    custodyGeneration: 0,
    sessionState: "creating",
    trustState: "pending",
    capabilityProfile: "company_cited_answer",
    ...overrides,
  };
}

function privateBinding(overrides: Record<string, unknown> = {}) {
  return { binding: publicBinding(overrides), _issuer: issuer, _masUser: masUser, _sessionId: null };
}

const rotateBody = { schemaVersion: 1, operation: "rotate", assignmentEpoch: 1, homeEpoch: 1,
  holderId: holder, leaseToken, storeGeneration: 1 };

/** A routine rotation runs against an executor that already holds a live session. */
function liveBinding() {
  return { ...privateBinding({ sessionState: "active" }), _sessionId: sessionId };
}

function controllerRequest(path: string, body?: unknown, query = "", headers: Record<string, string> = {}) {
  return new Request(`https://api.test/company-ai/${path}${query}`, {
    method: body === undefined ? "GET" : "POST",
    headers: {
      authorization: `Bearer ${bearer}`,
      "x-atum-controller": controller,
      ...(body === undefined ? {} : { "content-type": "application/json" }),
      ...headers,
    },
    ...(body === undefined ? {} : { body: JSON.stringify(body) }),
  });
}

function fixture(options: { profileFailure?:boolean; pausedHandle?:boolean; provision?: boolean; provider?: "ok" | "throw" | "503" | "malformed" | "bad-token";
  locked?: boolean; report?: (line: string) => void; live?: boolean; commit?: "throw" | "denied"; staleBegin?: boolean;
  retain?: "throw" | "fresh"; afterRotate?: "locked" | "remapped" | "epoch_moved" } = {}) {
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const masCalls: string[] = [];
  let rotated = false;
  let workReads = 0;
  const mas: CompanyAIMasAuthority = {
    ...(options.profileFailure ? {userProfile:async()=>{masCalls.push("profile-read");throw Error("offline")}}:{}),
    agentUser: async (username, displayName) => {
      masCalls.push(`user:${username}:${displayName}`);
      return { id: masUser, matrixUser: userId };
    },
    userStatus: async () => options.locked || rotated && options.afterRotate === "locked" ? "locked" : "active",
    userMatrixId: async () => rotated && options.afterRotate === "remapped" ? "@someone-else:company-ai.test" : userId,
    session: async action => {
      masCalls.push(`session:${action}`);
      if (action === "revoke") return null;
      if (action === "rotate") rotated = true;
      if (options.provider === "throw") throw new Error("private provider detail");
      if (options.provider === "503") throw new MatrixAuthorityError(503, undefined, undefined, undefined, "mas_unavailable");
      if (options.provider === "malformed") return { errors: [{ title: "private provider detail" }] };
      return { data: { id: sessionId, attributes: {
        access_token: options.provider === "bad-token" ? "short" : accessToken,
        expires_at: new Date(Date.now() + 60_000).toISOString(),
      } } };
    },
  };
  const rpc = async (name: string, args: Record<string, unknown>) => {
    calls.push({ name, args });
    if (name === "company_ai_read") return {
      schemaVersion: 1, companyId: company,
      agent: { principal: agent, userId, displayName: "Chief of Staff" },
      enabled: true, revision: 1, state: "preparing", canManage: true,
    };
    if (name === "company_ai_configure") return {
      schemaVersion: 1, companyId: company,
      agent: { principal: agent, userId, displayName: "Chief of Staff" },
      enabled: false, revision: 2, state: "paused", canManage: true,
    };
    if (name === "company_ai_assignment_work") {
      workReads++;
      if (options.provision && workReads === 1) return { schemaVersion: 1, items: [], nextCursor: null,
        _identityWork: [{ companyId: company, agentPrincipal: agent, executorId: executor,
          username: "agent-0123456789abcdef0123", displayName: "Chief of Staff", assignmentEpoch: 1 }] };
      return { schemaVersion: 1, items: [privateBinding()], nextCursor: null, _identityWork: [] };
    }
    if (name === "company_ai_identity_bound") return privateBinding();
    if (name === "company_ai_identity_bound_named") return {...privateBinding(),_handle:options.pausedHandle?null:{handle:"company_cos_bot",generation:1}};
    if (name === "company_ai_session_rotate_begin") {
      assert.equal(args.p_controller, controller);
      assert.equal(args.p_credential_digest, credentialDigest(bearer));
      assert.equal(args.p_executor, executor);
      assert.deepEqual(args.p_input, rotateBody);
      return { ...(options.live ? liveBinding() : privateBinding()), operationId, action: "rotate",
        providerAllowed: !options.staleBegin };
    }
    if (name === "company_ai_session_retain") {
      assert.equal(args.p_controller, controller);
      assert.equal(args.p_executor, executor);
      if (options.retain === "throw") throw new MatrixAuthorityError(503);
      return { schemaVersion: 1, retained: options.retain !== "fresh" };
    }
    assert.equal(name, "company_ai_controller");
    assert.equal(args.p_controller, controller);
    assert.equal(args.p_credential_digest, credentialDigest(bearer));
    assert.equal(args.p_executor, executor);
    const resource = String(args.p_resource);
    const input = args.p_input as Record<string, unknown>;
    if (resource === "plan") return rotated && options.afterRotate === "epoch_moved"
      ? { ...liveBinding(), binding: publicBinding({ sessionState: "active", assignmentEpoch: 2 }) }
      : options.live ? liveBinding() : privateBinding();
    if (resource === "lease") return { schemaVersion: 1, state: "held", executorId: executor, holderId: holder,
      leaseToken, leaseGeneration: 2, assignmentEpoch: 1, homeEpoch: 1,
      acquiredAtMs: Date.now() - 100, expiresAtMs: Date.now() + 90_000 };
    if (resource === "custody") return { schemaVersion: 1, state: "published", executorId: executor,
      assignmentEpoch: 1, homeEpoch: 1, storeGeneration: 1, custodyGeneration: 1,
      sealedCiphertext: String(input.sealedCiphertext ?? "sealed") };
    if (resource === "session_begin") {
      assert.notEqual(input.operation, "rotate", "a rotate never uses 0321 session_begin");
      return { ...(options.live ? liveBinding() : privateBinding()), operationId, action: input.operation,
        providerAllowed: true };
    }
    if (resource === "session_commit") {
      if (options.commit === "throw") throw new MatrixAuthorityError(503, undefined, undefined, undefined, "store_unavailable");
      if (options.commit === "denied") throw new MatrixAuthorityError(403);
      return { schemaVersion: 1, committed: true };
    }
    if (resource === "session_abandon") return { schemaVersion: 1, abandoned: true };
    if (resource === "session_revoked") return { schemaVersion: 1, revoked: true };
    throw new Error(`unexpected resource ${resource}`);
  };
  return { calls, masCalls, native: companyAIIdentityNative(rpc, () => true),
    controller: companyAIIdentityController({ issuer, ...(options.report ? { report: options.report } : {}) }, mas, rpc, () => true) };
}

test("native read and owner off-switch carry only the frozen company view/configure fields", async () => {
  const f = fixture();
  const read = await f.native(actor, new Request(`https://api.test/companies/${company}/ai`), company);
  assert.equal(read.status, 200);
  assert.deepEqual(await read.json(), { schemaVersion: 1, companyId: company,
    agent: { principal: agent, userId, displayName: "Chief of Staff" },
    enabled: true, revision: 1, state: "preparing", canManage: true });
  const configured = await f.native(actor, new Request(`https://api.test/companies/${company}/ai`, {
    method: "POST", headers: { "content-type": "application/json" },
    body: JSON.stringify({ schemaVersion: 1, requestId, expectedRevision: 1, enabled: false }),
  }), company);
  assert.equal(configured.status, 200);
  assert.deepEqual(f.calls.at(-1), { name: "company_ai_configure", args: {
    p_actor: actor.principal, p_company: company,
    p_input: { schemaVersion: 1, requestId, expectedRevision: 1, enabled: false },
  } });
});

test("assignment work finishes one durable provider identity and strips every private field", async () => {
  const f = fixture({ provision: true });
  const response = await f.controller(controllerRequest("work"), ["work"]);
  assert.equal(response.status, 200);
  const text = await response.text();
  assert.deepEqual(JSON.parse(text), { schemaVersion: 1, items: [publicBinding()], nextCursor: null });
  assert.doesNotMatch(text, /_issuer|_masUser|_sessionId|01COMPANYAI|username/u);
  assert.deepEqual(f.masCalls, ["user:agent-0123456789abcdef0123:Chief of Staff"]);
  const finish = f.calls.find(call => call.name === "company_ai_identity_bound");
  assert.deepEqual(finish?.args, { p_controller: controller, p_credential_digest: credentialDigest(bearer),
    p_company: company, p_agent: agent, p_executor: executor, p_issuer: issuer,
    p_mas_user: masUser, p_matrix_user: userId });
});

test("already-bound assignment retry is read-only at the provider and preserves the same CoS", async () => {
  const f = fixture();
  const response = await f.controller(controllerRequest("work"), ["work"]);
  assert.equal(response.status, 200);
  assert.equal((await response.json() as { items: Array<{ agentPrincipal: string }> }).items[0]?.agentPrincipal, agent);
  assert.deepEqual(f.masCalls, []);
});

test("lease and custody validate the company assignment/home fences before SQL", async () => {
  const f = fixture();
  const lease = await f.controller(controllerRequest(`${executor}/lease`, {
    schemaVersion: 1, operation: "acquire", assignmentEpoch: 1, homeEpoch: 1, holderId: holder,
  }), [executor, "lease"]);
  assert.equal(lease.status, 200);
  assert.equal((await lease.json() as { state: string }).state, "held");
  const custody = await f.controller(controllerRequest(`${executor}/custody`, {
    schemaVersion: 1, operation: "put", assignmentEpoch: 1, homeEpoch: 1, holderId: holder,
    leaseToken, storeGeneration: 1, expectedGeneration: 0, sealedCiphertext: "sealed",
  }), [executor, "custody"]);
  assert.equal(custody.status, 200);
  assert.equal((await custody.json() as { custodyGeneration: number }).custodyGeneration, 1);
  const stale = await f.controller(controllerRequest(`${executor}/lease`, {
    schemaVersion: 1, operation: "acquire", assignmentEpoch: 2, homeEpoch: 1, holderId: holder,
  }), [executor, "lease"]);
  assert.equal(stale.status, 403);
});

test("session emits the one-time token only after provider, fresh binding and SQL commit", async () => {
  const f = fixture();
  const response = await f.controller(controllerRequest(`${executor}/session`, {
    schemaVersion: 1, operation: "create", assignmentEpoch: 1, homeEpoch: 1,
    holderId: holder, leaseToken, storeGeneration: 1,
  }), [executor, "session"]);
  assert.equal(response.status, 200);
  const body = await response.json() as Record<string, unknown>;
  assert.equal(body.accessToken, accessToken);
  assert.equal(body.agentUserId, userId);
  assert.deepEqual(f.masCalls, ["session:create"]);
  assert.deepEqual(f.calls.filter(call => call.name === "company_ai_controller")
    .map(call => call.args.p_resource), ["plan", "session_begin", "plan", "session_commit"]);
});

test("unknown or malformed provider session outcomes become durable uncertain work and leak no secret", async () => {
  for (const provider of ["throw", "bad-token"] as const) {
    const f = fixture({ provider });
    const response = await f.controller(controllerRequest(`${executor}/session`, {
      schemaVersion: 1, operation: "create", assignmentEpoch: 1, homeEpoch: 1,
      holderId: holder, leaseToken, storeGeneration: 1,
    }), [executor, "session"]);
    assert.equal(response.status, 503);
    assert.doesNotMatch(await response.text(), /COMPANYAISESSION|aaaaaaaa/u);
    assert.ok(f.calls.some(call => call.args.p_resource === "session_abandon"));
  }
});

test("an abandoned session leaves one closed, secret-free failure code for diagnosis", async () => {
  for (const [provider, code] of [["throw", "provider_internal"], ["bad-token", "provider_response_invalid"]] as const) {
    const lines: string[] = [];
    const f = fixture({ provider, report: line => lines.push(line) });
    const response = await f.controller(controllerRequest(`${executor}/session`, {
      schemaVersion: 1, operation: "create", assignmentEpoch: 1, homeEpoch: 1,
      holderId: holder, leaseToken, storeGeneration: 1,
    }), [executor, "session"]);
    assert.equal(response.status, 503);
    assert.equal(lines.length, 1);
    assert.match(lines[0]!, new RegExp(`^\\[company-ai\\] session_abandoned action=create code=${code} `
      + "revoke=(revoked|no_session|revoke_failed|acknowledge_failed) operation=[0-9a-f-]{36}$", "u"));
    assert.doesNotMatch(lines[0]!, /COMPANYAISESSION|aaaaaaaa|private provider detail|01COMPANYAI|@agent-/u);
  }
});

const resources = (f: ReturnType<typeof fixture>) => f.calls.map(call =>
  call.name === "company_ai_controller" ? String(call.args.p_resource) : call.name);

test("an unknown-outcome routine rotation keeps the live session: no revoke, no attention, retried next cycle", async () => {
  for (const [fault, code, status] of [
    [{ provider: "throw" }, "provider_internal", 503],
    [{ provider: "503" }, "provider_mas_unavailable", 503],
    [{ provider: "malformed" }, "provider_response_invalid", 503],
    [{ provider: "bad-token" }, "provider_response_invalid", 503],
    [{ commit: "throw" }, "commit_refused", 503],
    // A delayed request whose epoch an Off/On superseded: SQL refuses its commit (lease fence).
    [{ commit: "denied" }, "commit_refused", 403],
  ] as const) {
    const lines: string[] = [];
    const f = fixture({ live: true, ...fault, report: line => lines.push(line) });
    const response = await f.controller(controllerRequest(`${executor}/session`, rotateBody), [executor, "session"]);
    assert.equal(response.status, status, code);
    assert.doesNotMatch(await response.text(), /COMPANYAISESSION|aaaaaaaa|private provider detail/u);
    assert.deepEqual(f.masCalls, ["session:rotate"], `${code}: the live session is never revoked`);
    assert.ok(!resources(f).includes("session_abandon"), `${code}: no terminal attention transition`);
    assert.ok(!resources(f).includes("session_revoked"), code);
    const retain = f.calls.find(call => call.name === "company_ai_session_retain");
    assert.deepEqual(retain?.args.p_input, { schemaVersion: 1, operationId, sessionId, stale: false }, code);
    assert.deepEqual(lines, [`[company-ai] session_rotation_kept code=${code} retain=retained operation=${operationId}`]);
  }
});

test("a known post-issuance withdrawal revokes the exact session; a moved fence keeps it", async () => {
  for (const afterRotate of ["locked", "remapped"] as const) {
    const f = fixture({ live: true, afterRotate });
    const response = await f.controller(controllerRequest(`${executor}/session`, rotateBody), [executor, "session"]);
    assert.equal(response.status, 503, afterRotate);
    assert.doesNotMatch(await response.text(), /aaaaaaaa/u);
    assert.deepEqual(f.masCalls, ["session:rotate", "session:revoke"], `${afterRotate}: the exact session is revoked`);
    assert.ok(resources(f).includes("session_abandon"), afterRotate);
    assert.ok(!resources(f).includes("company_ai_session_retain"), afterRotate);
  }
  const moved = fixture({ live: true, afterRotate: "epoch_moved" });
  const response = await moved.controller(controllerRequest(`${executor}/session`, rotateBody), [executor, "session"]);
  assert.equal(response.status, 403, "an Off/On fence race is refused");
  assert.deepEqual(moved.masCalls, ["session:rotate"], "but the still-authorised session is kept");
  assert.ok(resources(moved).includes("company_ai_session_retain"));
  assert.ok(!resources(moved).includes("session_abandon"));
});

test("the next cycle rotates the kept session and returns a fresh token", async () => {
  const f = fixture({ live: true });
  const response = await f.controller(controllerRequest(`${executor}/session`, rotateBody), [executor, "session"]);
  assert.equal(response.status, 200);
  assert.equal((await response.json() as { accessToken: string }).accessToken, accessToken);
  assert.deepEqual(f.masCalls, ["session:rotate"]);
  assert.ok(!resources(f).includes("company_ai_session_retain"));
});

test("a failed retain is reported, still never revokes, and leaves the operation for stale takeover", async () => {
  const lines: string[] = [];
  const f = fixture({ live: true, provider: "503", retain: "throw", report: line => lines.push(line) });
  const response = await f.controller(controllerRequest(`${executor}/session`, rotateBody), [executor, "session"]);
  assert.equal(response.status, 503);
  assert.deepEqual(f.masCalls, ["session:rotate"]);
  assert.match(lines[0]!, / retain=retain_failed /u);
});

test("a rotate begins only through the fenced rotate-begin, which owns stale and expired recovery", async () => {
  const f = fixture({ live: true });
  const response = await f.controller(controllerRequest(`${executor}/session`, rotateBody), [executor, "session"]);
  assert.equal(response.status, 200);
  assert.deepEqual(resources(f), ["plan", "company_ai_session_rotate_begin", "plan", "session_commit"]);
  const owned = fixture({ live: true, staleBegin: true });
  const refused = await owned.controller(controllerRequest(`${executor}/session`, rotateBody), [executor, "session"]);
  assert.equal(refused.status, 503, "a pending rotate a live request may still own is not driven twice");
  assert.deepEqual(owned.masCalls, []);
  assert.ok(!resources(owned).includes("company_ai_session_retain"));
});

test("an unknown create still fails closed: abandon, and revoke a session the provider named", async () => {
  const f = fixture({ commit: "throw" });
  const response = await f.controller(controllerRequest(`${executor}/session`, { ...rotateBody, operation: "create" }),
    [executor, "session"]);
  assert.equal(response.status, 503);
  assert.deepEqual(f.masCalls, ["session:create", "session:revoke"]);
  assert.ok(resources(f).includes("session_abandon"));
  assert.ok(!resources(f).includes("company_ai_session_retain"));
});

test("disabled gates, browser-mixed authority and malformed native inputs fail before effect RPCs", async () => {
  const f = fixture();
  const mixed = await f.controller(controllerRequest("work", undefined, "", { "x-atum-company": company }), ["work"]);
  assert.equal(mixed.status, 400);
  const malformed = await f.native(actor, new Request(`https://api.test/companies/${company}/ai`, {
    method: "POST", headers: { "content-type": "application/json" },
    body: JSON.stringify({ schemaVersion: 1, requestId, expectedRevision: 1, enabled: false, owner: actor.principal }),
  }), company);
  assert.equal(malformed.status, 400);
  const disabled = companyAIIdentityController({ issuer }, {} as CompanyAIMasAuthority, async () => null, () => false);
  assert.equal((await disabled(controllerRequest("work"), ["work"])).status, 503);
});

test("locked provider identity is unavailable, never projected as an empty assignment page", async () => {
  const f = fixture({ locked: true });
  const response = await f.controller(controllerRequest("work"), ["work"]);
  assert.equal(response.status, 503);
  assert.deepEqual(await response.json(), { schemaVersion: 1, error: { code: "unavailable" } });
});

test("native authority errors use the frozen generic envelope", async () => {
  const handler = companyAIIdentityNative(async () => { throw { status: 403 }; }, () => true);
  const response = await handler(actor, new Request(`https://api.test/companies/${company}/ai`), company);
  assert.equal(response.status, 403);
  assert.deepEqual(await response.json(), { schemaVersion: 1, error: { code: "denied" } });
});

test('CoS provisioning uses the name just set, never reads profile back, and accepts paused null handle',async()=>{
 const f=fixture({provision:true,profileFailure:true,pausedHandle:true});
 assert.equal((await f.controller(controllerRequest('work'),['work'])).status,200);
 assert.ok(!f.masCalls.includes('profile-read'));
 assert.equal(f.calls.find(c=>c.name==='company_ai_identity_bound_named')?.args.p_display_name,'Chief of Staff');
});
