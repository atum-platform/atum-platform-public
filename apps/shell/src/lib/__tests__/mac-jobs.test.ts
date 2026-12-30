// @vitest-environment node
import { createHash, generateKeyPairSync, randomUUID, sign } from "node:crypto";
import { expect, test, vi } from "vitest";
import { MAC_JOB_SIGNATURE_ACTIONS } from "@atum/protocol";
import { matrixMacJobs, macJobRpcError, type MatrixMacJobResource } from "../mac-jobs.ts";
import { agentHomeSignedBytes } from "../matrix-agent-home.ts";
import { matrixDomainHandler, type MatrixS1Domain, type Rpc } from "../matrix-authority.ts";
const id = "11111111-1111-4111-8111-111111111111";
const owner = { principal: id, issuer: "https://mas.test/", subject: "owner" };
const now = Date.now();
const pair = generateKeyPairSync("ec", { namedCurve: "prime256v1" });
const der = pair.publicKey.export({ format: "der", type: "spki" });
const keyId = createHash("sha256").update(der).digest("base64url");
let sequence = 0;
function envelope(action: MatrixMacJobResource["action"] = "job-fire", request: Record<string, unknown> = {
  profile: "atum.controller-job-fire/1", operation: "claim", leaseToken: id,
}) {
  const body = { meta: { requestId: randomUUID(), commandId: randomUUID(), signer: "mac_executor" as const,
    signerKeyId: keyId, deviceServiceId: id, sequence: ++sequence, issuedAt: now - 1000, expiresAt: now + 60000,
    nonce: createHash("sha256").update(String(sequence)).digest("base64url"), signature: "A".repeat(86) },
  home: { ownerUserId: "@owner:test", agentPrincipal: id, homeId: id, homeEpoch: 1, executorTerm: 1,
    leaseId: id, leaseExpiresAtPlatform: now + 60000 }, request };
  body.meta.signature = sign("sha256", agentHomeSignedBytes(MAC_JOB_SIGNATURE_ACTIONS[action], body),
    { key: pair.privateKey, dsaEncoding: "ieee-p1363" }).toString("base64url");
  return body;
}
const request = (body: unknown) => new Request(`https://api.test/api/matrix/v1/agents/${id}/jobs/fire`, {
  method: "POST", headers: { "content-type": "application/json", authorization: "Bearer mas-test" }, body: JSON.stringify(body),
});
function fixture(result: unknown = { profile: "atum.controller-job-fire/1", operation: "claimed", agentPrincipal: id, fire: null }) {
  const seen = new Set<string>();
  const rpc = vi.fn<Rpc>(async (name, args) => {
    if (name === "agent_home_mac_executor_key") return args.p_owner === id ? { deviceServiceId: id,
      keyEpoch: 1, keyId, publicKey: der.toString("base64url"), status: "active", activatedAtPlatform: now - 10000, retiredAtPlatform: null } : null;
    if (name === "matrix_agent_job_replay_admit") {
      const nonce = (args.p_replay as { nonce: string }).nonce;
      if (seen.has(nonce)) return "replayed";
      seen.add(nonce); return "accepted";
    }
    return result;
  });
  const handle = matrixMacJobs(rpc, () => now);
  const send = (body: unknown, action: MatrixMacJobResource["action"] = "job-fire", who = owner) =>
    handle(who, request(body), { kind: "agent", id, action });
  return { rpc, send, handle };
}
test("valid P-256 signature admits before service RPC; replay across handler instances is refused", async () => {
  const f = fixture(); const body = envelope();
  expect((await f.send(body)).status).toBe(200);
  expect(f.rpc.mock.calls.map(c => c[0])).toEqual(["agent_home_mac_executor_key", "matrix_agent_job_replay_admit", "matrix_agent_job_fire"]);
  expect(f.rpc.mock.calls[2]![1]).toMatchObject({ p_owner: id, p_assistant: id, p_signer_key_id: keyId, p_signature_valid: true });
  const second = matrixMacJobs(f.rpc, () => now);
  expect((await second(owner, request(body), { kind: "agent", id, action: "job-fire" })).status).toBe(409);
  expect(f.rpc.mock.calls.filter(c => c[0] === "matrix_agent_job_fire")).toHaveLength(1);
});
test("bad, expired, future, cross-action signatures, client validity and wrong owner/device fail before effects", async () => {
  for (const mutate of [
    (b: ReturnType<typeof envelope>) => { b.meta.signature = "A".repeat(86); },
    (b: ReturnType<typeof envelope>) => { b.meta.expiresAt = now - 1; },
    (b: ReturnType<typeof envelope>) => { b.meta.issuedAt = now + 1; },
    (b: ReturnType<typeof envelope>) => { b.meta.deviceServiceId = randomUUID(); },
  ]) {
    const f = fixture(); const body = envelope(); mutate(body);
    expect((await f.send(body)).status).toBeGreaterThanOrEqual(400);
    expect(f.rpc.mock.calls.some(c => c[0] !== "agent_home_mac_executor_key")).toBe(false);
  }
  const f = fixture();
  expect((await f.send({ ...envelope(), signatureValid: true })).status).toBe(400);
  expect((await f.send(envelope(), "job-fire", { ...owner, principal: randomUUID() })).status).toBe(403);
  expect((await f.send(envelope("job-grant"), "job-fire")).status).toBe(401);
});
test("typed stale placement and wrong Mac refusals survive; exception details never escape", async () => {
  for (const reason of ["stale_home_epoch", "wrong_signer_location"] as const) {
    const refusal = { profile: "atum.mac-job-fire/1", code: "lease_lost", detail: { kind: "placement_authority", reason } };
    const response = await fixture(refusal).send(envelope());
    expect(response.status).toBe(409); expect(await response.json()).toEqual(refusal);
  }
  for (const [message, status] of [["matrix_invalid",400],["matrix_denied",403],["matrix_not_found",404],["matrix_conflict",409],["secret-db-text",503]] as const) {
    const handle = matrixMacJobs(async () => { throw macJobRpcError({ message }); }, () => now);
    const response = await handle(owner, request(envelope()), { kind: "agent", id, action: "job-fire" });
    expect(response.status).toBe(status); expect(await response.text()).not.toContain("secret-db-text");
  }
  // 0215 busy is a retryable wait and a duplicate dispatch a conflict; other details stay denied.
  for (const [details, status, code] of [["busy",429,"busy"],["already_dispatched",409,"conflict"],["stale_term",403,"denied"]] as const) {
    const handle = matrixMacJobs(async () => { throw macJobRpcError({ message: "matrix_denied", details }); }, () => now);
    const response = await handle(owner, request(envelope()), { kind: "agent", id, action: "job-fire" });
    expect(response.status).toBe(status); expect(await response.json()).toEqual({ profile: "atum.mac-job-fire/1", code });
  }
});
test("grant plaintext is signed but only SHA256 reaches service RPC; failures log no secret", async () => {
  const spies = [vi.spyOn(console, "log"), vi.spyOn(console, "warn"), vi.spyOn(console, "error")];
  const token = "s".repeat(43); const f = fixture({ state: "revoked" });
  expect((await f.send(envelope("job-grant", { token }), "job-grant")).status).toBe(200);
  expect(f.rpc.mock.calls[2]![1].p_input).toMatchObject({ request: { tokenDigest: createHash("sha256").update(token).digest("hex") } });
  expect(JSON.stringify(f.rpc.mock.calls)).not.toContain(token);
  const failing = matrixMacJobs(async () => { throw new Error(token); }, () => now);
  const failure = await failing(owner, request(envelope("job-grant", { token })), { kind: "agent", id, action: "job-grant" });
  expect(failure.status).toBe(503); expect(await failure.text()).not.toContain(token);
  for (const spy of spies) expect(spy).not.toHaveBeenCalled();
});
test("settlement retry with fresh signature returns stored receipt, without creating a new occurrence", async () => {
  const result = { occurrenceId: id, state: "completed", scheduleId: "job", occurrenceAt: now,
    agentPrincipal: id, executorId: id, roomId: "!r:test", outcome: "answered", transactionId: "tx" };
  const f = fixture(result);
  for (const outcome of ["answered", "failed"]) {
    const response = await f.send(envelope("job-occurrence", { operation: "complete", executorId: id,
      protocol: 3, occurrenceId: id, outcome, usage: { computeSeconds: 1 } }), "job-occurrence");
    expect(response.status).toBe(200); expect(await response.json()).toEqual(result);
  }
});
test("real MAS domain handler authenticates before signed transport and rejects cookies/inactive bearer", async () => {
  const f = fixture(); let active = true;
  const unused = async () => new Response(null, { status: 503 });
  const s1: MatrixS1Domain = { macJobs: f.handle, answering: unused, deviceServices: unused,
    serviceStatus: unused, executionPolicy: unused, modelChoice: unused, dailyCapNotice: unused, sweep: unused };
  const handle = matrixDomainHandler({ issuer: owner.issuer, nativeClientId: "native" }, {
    async introspect() { return { active, client_id: "native", sub: owner.subject, token_type: "access_token", scope: "openid", nbf: Date.now()/1000-10, exp: Date.now()/1000+60 }; },
    async userStatus() { return "active"; }, async session() { return null; }, async agentUser() { return { id: "", matrixUser: "" }; },
  }, async name => { if (name === "matrix_resolve_principal") return owner; throw Error(name); },
  undefined, undefined, undefined, undefined, () => {}, undefined, undefined, undefined,
  undefined, undefined, undefined, undefined, undefined, undefined, s1);
  const resource = { kind: "agent", id, action: "job-fire" } as const;
  expect((await handle(request(envelope()), resource)).status).toBe(200);
  const bad = request(envelope()); bad.headers.set("cookie", "session=x");
  expect((await handle(bad, resource)).status).toBe(403);
  active = false;
  expect((await handle(request(envelope()), resource)).status).toBe(401);
});
test("dispatch validates native provider grant variants", async () => {
  const model = { token: "a".repeat(43), expiresAt: now+60000, aliases: ["model"],
    ceilingMicroProtons: 100, funding: "wallet", alias: "model", model: "model",
    effort: "medium", policyDigest: "a".repeat(64), contextBudget: 1000, outputBudget: 100, maxTurnMicroProtons: 100 };
  const { effort: _effort, policyDigest: _digest, ...google } = model;
  for (const grant of [model, { ...google, googlePolicy: "limited_use_v1", latchState: "eligible" },
    { ...model, funding: "subscription", source: "opencode_go", provider: "opencode_go", connectionRevision: 1, maxTurnMicroProtons: 0 },
    { ...model, funding: "subscription", source: "chatgpt_plan", provider: "openai-codex", relayRevision: 1, relayDeviceServiceId: id, maxTurnMicroProtons: 0 }]) {
    const result = { occurrenceId: id, state: "dispatched", scheduleId: "job", occurrenceAt: now,
      agentPrincipal: id, executorId: id, roomId: "!r:test", expiresAt: now+60000,
      grants: { model: grant }, budget: { reservationId: id, funding: "wallet", ceilingMicroProtons: 100, computeSeconds: 30, firstAdmission: true } };
    const f = fixture(result);
    const response = await f.send(envelope("job-occurrence", { operation: "dispatch", executorId: id, protocol: 3,
      occurrenceId: id, leaseToken: id }), "job-occurrence");
    expect(response.status).toBe(200); expect(await response.json()).toEqual(result);
    expect(f.rpc.mock.calls[2]![0]).toBe("matrix_agent_job_occurrence");
  }

  for (const subscriptionGrant of [
    { ...model, funding: "subscription", source: "opencode_go", provider: "opencode_go", connectionRevision: 1, maxTurnMicroProtons: 0 },
    { ...model, funding: "subscription", source: "chatgpt_plan", provider: "openai-codex", relayRevision: 1, relayDeviceServiceId: id, maxTurnMicroProtons: 0 },
  ]) {
    const { provider: _p, funding: _f, ceilingMicroProtons: _c, ...stripped } = subscriptionGrant;
    const strippedResult = { occurrenceId: id, state: "dispatched", scheduleId: "job", occurrenceAt: now,
      agentPrincipal: id, executorId: id, roomId: "!r:test", expiresAt: now+60000,
      grants: { model: stripped }, budget: { reservationId: id, funding: "wallet", ceilingMicroProtons: 100, computeSeconds: 30, firstAdmission: true } };
    const response = await fixture(strippedResult).send(envelope("job-occurrence", {
      operation: "dispatch", executorId: id, protocol: 3, occurrenceId: id, leaseToken: id }), "job-occurrence");
    expect(response.status).toBe(503);
    expect(await response.json()).toEqual({ profile: "atum.mac-job-fire/1", code: "unavailable" });
  }

  const denied = matrixMacJobs(async (name, args) => {
    if (name === "agent_home_mac_executor_key") return { deviceServiceId: id, keyEpoch: 1, keyId,
      publicKey: der.toString("base64url"), status: "active", activatedAtPlatform: now - 10000, retiredAtPlatform: null };
    if (name === "matrix_agent_job_replay_admit") return args ? "accepted" : "replayed";
    throw macJobRpcError({ message: "matrix_denied", details: "provider_unavailable" });
  }, () => now);
  const deniedResponse = await denied(owner, request(envelope("job-occurrence", {
    operation: "dispatch", executorId: id, protocol: 3, occurrenceId: id, leaseToken: id })),
  { kind: "agent", id, action: "job-occurrence" });
  expect(deniedResponse.status).toBe(403);
  expect(await deniedResponse.json()).toEqual({ profile: "atum.mac-job-fire/1", code: "denied" });
});

test("snapshot uses the desktop top-level profile, signed admission, replay and expiry", async () => {
  const { request: _request, ...base } = envelope();
  const body = { ...base, profile: "atum.mac-job-snapshot/1" };
  body.meta.signature = sign("sha256", agentHomeSignedBytes("MacJobSnapshot", body),
    { key: pair.privateKey, dsaEncoding: "ieee-p1363" }).toString("base64url");
  const result = { profile: body.profile, selected: false, generation: null, managedJobIds: [] };
  const f = fixture(result);
  expect(await (await f.send(body, "job-snapshot")).json()).toEqual(result);
  expect(f.rpc.mock.calls[2]![0]).toBe("matrix_agent_job_snapshot");
  expect((await f.send(body, "job-snapshot")).status).toBe(409);
  for (const meta of [{ ...body.meta, signature: "a".repeat(86) }, { ...body.meta, expiresAt: now-1 }]) {
    const g = fixture(result);
    expect((await g.send({ ...body, meta }, "job-snapshot")).status).toBe(401);
    expect(g.rpc.mock.calls.some(c => c[0] === "matrix_agent_job_snapshot")).toBe(false);
  }
});
