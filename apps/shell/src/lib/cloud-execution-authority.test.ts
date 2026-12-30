import assert from "node:assert/strict";
import { test } from "node:test";
import { CloudAuthorityError, cloudExecutionAuthority, cloudRpcError, controllerCredentials, credentialDigest, enrollmentInput, protocol3Input } from "./cloud-execution-authority.ts";
import { cloudFailure } from "./matrix-cloud-domain.ts";

const id = "01590000-0000-4000-8000-000000000001";
test("controller authentication accepts only a raw 43-character bearer and no browser authority", () => {
  const token = "c".repeat(43);
  const headers = new Headers({ authorization: `Bearer ${token}`, "x-atum-controller": id });
  assert.deepEqual(controllerCredentials(headers), { controller: id, credentialDigest: credentialDigest(token) });
  for (const headers of [
    new Headers(),
    new Headers({ authorization: `Bearer ${token}`, "x-atum-controller": id, "x-atum-principal": id }),
    new Headers({ authorization: `Bearer ${token}`, "x-atum-controller": id, origin: "https://browser.test" }),
    new Headers({ authorization: `Bearer ${token}`, "x-atum-controller": id, cookie: "session=x" }),
    new Headers({ authorization: `Bearer ${token}x`, "x-atum-controller": id }),
    new Headers({ authorization: `Bearer ${token}`, "x-atum-controller": "A1590000-0000-4000-8000-000000000001" }),
    new Headers({ authorization: `Basic ${token}`, "x-atum-controller": id }),
  ])
    assert.throws(() => controllerCredentials(headers), CloudAuthorityError);
});
test("enrollment keeps server identity out of the owner request", () => {
  const cloud = { requestId: id, kind: "cloud", agentPrincipal: id, ownerDevice: "OWNER1", disclosureVersion: 1 };
  assert.equal(enrollmentInput(cloud), cloud);
  for (const bad of [{ ...cloud, owner: id }, { ...cloud, agentPrincipal: "bad" }, { requestId: id, kind: "owner_reader", agentPrincipal: id, ownerDevice: "OWNER1", disclosureVersion: 1 }])
    assert.throws(() => enrollmentInput(bad), CloudAuthorityError);
});
test("protocol 3 rejects protocol 2 and unknown operations before SQL", () => {
  assert.equal(protocol3Input({ operation: "acquire", executorId: id, protocol: 3, readiness: { runtimeRevision: "64d4840438", capabilities: ["browser", "files", "models", "shell"], definitionRevision: 7 } }).protocol, 3);
  for (const input of [{ operation: "acquire", executorId: id, protocol: 2 }, { operation: "unknown", executorId: id, protocol: 3 }, { operation: "acquire", executorId: "bad", protocol: 3 }, { operation: "acquire", executorId: id, protocol: 3 }, { operation: "acquire", executorId: id, protocol: 3, readiness: { runtimeRevision: "wrong" } }])
    assert.throws(() => protocol3Input(input), CloudAuthorityError);
});
test("protocol 3 admits only the closed named-agent task binding", () => {
  const task = {
    v: 1,
    task_id: "11111111-1111-4111-8111-111111111111",
    owner: "@owner:test",
    origin_principal: "22222222-2222-4222-8222-222222222222",
    origin_user: "@origin:test",
    target_principal: "33333333-3333-4333-8333-333333333333",
    target_user: "@target:test",
    main_principal: "44444444-4444-4444-8444-444444444444",
    main_user: "@main:test",
    created_at: 1_000,
    expires_at: 1_000 + 30 * 60_000,
  };
  const claim = {
    operation: "claim", executorId: id, roomId: "!task:test", eventId: "$start", requestHash: "a".repeat(64),
    senderDevice: "agent:22222222-2222-4222-8222-222222222222", protocol: 3, admission: "automatic",
    leaseToken: id, task,
  };
  assert.equal(protocol3Input(claim), claim);
  for (const bad of [
    { ...task, role: "main" },
    { ...task, target_principal: task.origin_principal },
    { ...task, target_user: task.origin_user },
    { ...task, expires_at: task.created_at + 30 * 60_000 + 1 },
    { ...task, owner: "not-a-matrix-user" },
  ]) assert.throws(() => protocol3Input({ ...claim, task: bad }), CloudAuthorityError);
  assert.throws(() => protocol3Input({ ...claim, senderDevice: "OWNER" }), CloudAuthorityError);

  // Agent Home commits an already-dispatched task without resending the envelope;
  // SQL recovers it only from the exact invocation row.
  const complete = {
    operation: "complete", executorId: id, roomId: "!task:test", eventId: "$start", requestHash: "a".repeat(64),
    senderDevice: claim.senderDevice, protocol: 3, invocationId: id, outcome: "answered", usage: { computeSeconds: 1 },
  };
  assert.equal(protocol3Input(complete), complete);
});
test("an acquire's readiness may carry agentConversation, and only as true (0209, cloud-execution/1.3 A1)", async () => {
  const readiness = { runtimeRevision: "b1f6a4fd68", capabilities: ["browser", "files", "models", "shell"], definitionRevision: 7 };
  const acquire = (extra: Record<string, unknown>, leaseToken?: string) =>
    ({ operation: "acquire", executorId: id, protocol: 3, readiness: { ...readiness, ...extra }, ...(leaseToken ? { leaseToken } : {}) });
  // The 0.20 controller's body: the first acquire and every renewal with its lease token.
  for (const input of [acquire({ agentConversation: true }), acquire({ agentConversation: true }, id), acquire({})])
    assert.equal(protocol3Input(input), input);
  for (const value of [false, "true", 1, null, {}, [true]])
    assert.throws(() => protocol3Input(acquire({ agentConversation: value })), e => e instanceof CloudAuthorityError && e.status === 400 && e.reason === "invalid");
  for (const extra of [{ conversationReady: true }, { agentConversation: true, unknown: true }, { agentconversation: true }])
    assert.throws(() => protocol3Input(acquire(extra)), e => e instanceof CloudAuthorityError && e.status === 400 && e.reason === "invalid");
  // The key belongs to an acquire's readiness only.
  assert.throws(() => protocol3Input({ operation: "acquire", executorId: id, protocol: 3, readiness, agentConversation: true }), CloudAuthorityError);
  // A release can declare only the two graceful reasons; readiness remains acquire-only.
  const release = { operation: "release", executorId: id, protocol: 3, leaseToken: id };
  assert.equal(protocol3Input(release), release);
  const migrationRelease = { ...release, reason: "migration" };
  const deployRelease = { ...release, reason: "deploy" };
  assert.equal(protocol3Input(migrationRelease), migrationRelease);
  assert.equal(protocol3Input(deployRelease), deployRelease);
  for (const bad of [{ ...release, readiness: { ...readiness, agentConversation: true } }, { ...release, agentConversation: true },
    { operation: "release", executorId: id, protocol: 3 }, { ...release, reason: "crash" }, { ...release, reason: null }])
    assert.throws(() => protocol3Input(bad), CloudAuthorityError);
  // Both controller paths pass the body to SQL unchanged.
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const authority = cloudExecutionAuthority(async (name, args) => { calls.push({ name, args }); return { held: true }; });
  const body = acquire({ agentConversation: true });
  await authority.lease(id, body);
  await authority.operation(id, "a".repeat(64), "lease", id, body);
  assert.deepEqual(calls.map(call => call.name), ["cloud_controller_lease", "cloud_controller_operation"]);
  assert.equal(calls[0]?.args.p_input, body);
  assert.equal(calls[1]?.args.p_input, body);
});

test("authority calls only the DA RPCs with server-derived arguments", async () => {
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const authority = cloudExecutionAuthority(async (name, args) => { calls.push({ name, args }); return null; });
  await authority.assignments(id, "a".repeat(64), 4);
  await authority.lease(id, { operation: "acquire", executorId: id, protocol: 3, readiness: { runtimeRevision: "64d4840438", capabilities: ["browser", "files", "models", "shell"], definitionRevision: 7 } });
  assert.deepEqual(calls.map(call => call.name), ["cloud_controller_assignments", "cloud_controller_lease"]);
  assert.equal(calls[0]?.args.p_after, 4);
});

test("committed preference refusal becomes the closed HTTP error after the RPC completes", async () => {
  let committed = false;
  const authority = cloudExecutionAuthority(async () => { committed = true; return { _cloudError: { status: 403, reason: "not_preferred" } }; });
  await assert.rejects(authority.operation(id, "a".repeat(64), "invocations", id,
    { operation: "claim", protocol: 3, executorId: id }), e => e instanceof CloudAuthorityError && e.status === 403 && e.reason === "not_preferred");
  assert.equal(committed, true);
  for (const value of [{ _cloudError: { status: 403, reason: "provider secret" } },
    { _cloudError: { status: 403, reason: "not_preferred", secret: "x" } }, { _cloudError: { status: 403, reason: "not_preferred" }, raw: "x" }]) {
    const bad = cloudExecutionAuthority(async () => value);
    await assert.rejects(bad.operation(id, "a".repeat(64), "invocations", id,
      { operation: "claim", protocol: 3, executorId: id }), e => e instanceof CloudAuthorityError && e.status === 503 && e.reason === undefined);
  }
});

test("a committed funding denial from a dispatch becomes the same closed 403 the RPC error was", async () => {
  for (const reason of ["budget_exhausted", "trial_expired", "entitlement_required"]) {
    let committed = false;
    const authority = cloudExecutionAuthority(async () => { committed = true; return { _cloudError: { status: 403, reason } }; });
    await assert.rejects(authority.operation(id, "a".repeat(64), "invocations", id,
      { operation: "dispatch", protocol: 3, executorId: id }), e => e instanceof CloudAuthorityError && e.status === 403 && e.reason === reason);
    assert.equal(committed, true);
    await assert.rejects(authority.invocation(id, { operation: "dispatch", protocol: 3, executorId: id }),
      e => e instanceof CloudAuthorityError && e.status === 403 && e.reason === reason);
  }
});

test("only the invocation entry points accept a committed funding denial, and only in its exact shape", async () => {
  const denial = { _cloudError: { status: 403, reason: "budget_exhausted" } };
  const input = { operation: "acquire", executorId: id, protocol: 3, readiness: { runtimeRevision: "64d4840438", capabilities: ["browser", "files", "models", "shell"], definitionRevision: 7 } };
  // A lease or an identity call never produces one: it stays an opaque 503.
  await assert.rejects(cloudExecutionAuthority(async () => denial).lease(id, input),
    e => e instanceof CloudAuthorityError && e.status === 503 && e.reason === undefined);
  await assert.rejects(cloudExecutionAuthority(async () => denial).operation(id, "a".repeat(64), "lease", id, input),
    e => e instanceof CloudAuthorityError && e.status === 503 && e.reason === undefined);
  for (const value of [
    { _cloudError: { status: 402, reason: "budget_exhausted" } },
    { _cloudError: { status: 403, reason: "busy" } },
    { _cloudError: { status: 403, reason: "provider secret" } },
    { _cloudError: { status: 403, reason: "budget_exhausted", secret: "x" } },
    { _cloudError: { status: 403, reason: "budget_exhausted" }, raw: "x" },
    { _cloudError: { status: 403, reason: ["budget_exhausted"] } },
  ]) {
    const bad = cloudExecutionAuthority(async () => value);
    await assert.rejects(bad.operation(id, "a".repeat(64), "invocations", id, { operation: "dispatch", protocol: 3, executorId: id }),
      e => e instanceof CloudAuthorityError && e.status === 503 && e.reason === undefined);
    await assert.rejects(bad.invocation(id, { operation: "dispatch", protocol: 3, executorId: id }),
      e => e instanceof CloudAuthorityError && e.status === 503 && e.reason === undefined);
  }
});

test("a paused hired agent's committed renewal denial remains actionable", async () => {
  const denial = { _cloudError: { status: 403, reason: "hire_renewal_required" } };
  await assert.rejects(
    cloudExecutionAuthority(async () => denial).invocation(
      id,
      { operation: "dispatch", protocol: 3, executorId: id },
    ),
    (error: unknown) => error instanceof CloudAuthorityError
      && error.status === 403 && error.reason === "hire_renewal_required",
  );
});

test("lease responses filter the private committed-error envelope", async () => {
  const input = { operation: "acquire", executorId: id, protocol: 3, readiness: { runtimeRevision: "64d4840438", capabilities: ["browser", "files", "models", "shell"], definitionRevision: 7 } };
  for (const value of [{ _cloudError: { status: 403, reason: "provider secret" } },
    { _cloudError: { status: 403, reason: "not_preferred", secret: "x" } }]) {
    const authority = cloudExecutionAuthority(async () => value);
    await assert.rejects(authority.lease(id, input), e => e instanceof CloudAuthorityError && e.status === 503 && e.reason === undefined);
  }
  const authority = cloudExecutionAuthority(async () => ({ _cloudError: { status: 403, reason: "not_preferred" } }));
  await assert.rejects(authority.lease(id, input), e => e instanceof CloudAuthorityError && e.status === 403 && e.reason === "not_preferred");
});

test("trust passes a keyless trusted report to SQL and still refuses malformed reports", async () => {
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const authority = cloudExecutionAuthority(async (name, args) => { calls.push({ name, args }); return { state: "active", trust: "trusted" }; });
  const keyless = { report: "trusted", crossSigned: false, backupReadable: false };
  assert.deepEqual(await authority.trust(id, id, keyless), { state: "active", trust: "trusted" });
  await authority.trust(id, id, { report: "trusted", crossSigned: true, backupReadable: true });
  await authority.trust(id, id, { report: "recovery_needed", crossSigned: false, backupReadable: false });
  assert.deepEqual(calls.map(call => call.name), ["cloud_enrollment_trust", "cloud_enrollment_trust", "cloud_enrollment_trust"]);
  assert.deepEqual(calls[0]?.args, { p_controller: id, p_executor: id, p_input: keyless });
  for (const bad of [
    { report: "trusted", crossSigned: "false", backupReadable: false },
    { report: "trusted", crossSigned: false },
    { report: "trusted", crossSigned: false, backupReadable: false, extra: true },
    { report: "verified", crossSigned: true, backupReadable: true },
  ])
    await assert.rejects(authority.trust(id, id, bad), e => e instanceof CloudAuthorityError && e.status === 400);
  await assert.rejects(authority.trust(id, "bad", keyless), e => e instanceof CloudAuthorityError && e.status === 400);
  assert.equal(calls.length, 3);
});

test("each controller trust report logs one closed-code line, refused or not", async () => {
  const lines: string[] = [];
  const info = console.info;
  console.info = (line: string) => { lines.push(line); };
  try {
    const ok = cloudExecutionAuthority(async () => ({ enrollmentId: id, executorId: id, state: "active", trust: "trusted" }));
    await ok.operation(id, "a".repeat(64), "trust", id, { report: "trusted", crossSigned: false, backupReadable: false });
    const refused = cloudExecutionAuthority(async () => { throw new CloudAuthorityError(403); });
    await assert.rejects(refused.operation(id, "a".repeat(64), "trust", id, { report: "trusted", crossSigned: true, backupReadable: true }));
    await ok.operation(id, "a".repeat(64), "identity", id, {});
  } finally { console.info = info; }
  assert.deepEqual(lines, [
    "cloud_trust report=trusted facts=none state=active trust=trusted",
    "cloud_trust report=trusted facts=both state=refused trust=none",
  ]);
  assert.ok(lines.every(line => !line.includes(id)));
});

test("a daily-cap refusal is the 1.11 body, never a funding denial", async () => {
  const facts = {
    cap: { dailyProtons: 200000, timeZone: "Asia/Ho_Chi_Minh", warningPercent: 80, counts: "atum_billed_only" },
    spend: { day: "2026-10-21", usedProtons: 200123 },
  };
  const refusal = new CloudAuthorityError(403, "daily_cap_exhausted", undefined, undefined, facts);
  assert.deepEqual(await cloudFailure(refusal).json(),
    { error: "matrix_403", details: { reason: "daily_cap_exhausted", ...facts } });
  // SQL's closed detail text still becomes the reason and the policy status.
  const parsed = cloudRpcError({ code: "P0001", message: "matrix_denied", details: "daily_cap_exhausted" });
  assert.equal(parsed?.status, 403);
  assert.equal(parsed?.reason, "daily_cap_exhausted");
  assert.deepEqual(await cloudFailure(parsed!).json(),
    { error: "matrix_403", details: { reason: "daily_cap_exhausted" } });
  // Facts belong to the daily reason only; a funding denial never inherits them.
  assert.deepEqual(await cloudFailure(new CloudAuthorityError(403, "budget_exhausted", undefined, undefined, facts)).json(),
    { error: "matrix_403", details: { reason: "budget_exhausted" } });
});
