import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { CloudAuthorityError, cloudRpcError } from "./cloud-execution-authority.ts";
import { controllerKeysList, deviceServiceRecord, deviceServicesList, deviceSshOperationInput, deviceSshOperationResult, enrollDeviceInput,
  enrollmentVerdicts, matrixControllerKeys, matrixDeviceServices, type EnrollDevice } from "./device-services.ts";
import { cloudFailure } from "./matrix-cloud-domain.ts";
import type { DomainIdentity, MasAuthority } from "./matrix-authority.ts";

type Fixture = { file: string; message?: string; expect: "accept" | "reject"; value: any };
const root = new URL("../../../../spec/device-service/v1/", import.meta.url);
const contract = JSON.parse(readFileSync(new URL("contract.json", root), "utf8")) as { fixtures: Omit<Fixture, "value">[] };
const fixtures: Fixture[] = contract.fixtures.filter(f => f.message).map(f => ({ ...f, value: JSON.parse(readFileSync(new URL(f.file, root), "utf8")) }));
const of = (message: string) => fixtures.filter(f => f.message === message);
const file = (name: string) => fixtures.find(f => f.file.endsWith(name))!.value;

test("route-code ES256 verification reaches the pack's verdict on every enrollment case", () => {
  const cases = of("case.enroll");
  assert.ok(cases.some(c => c.value.facts.previousApprovalValid) && cases.some(c => !c.value.facts.identityValid));
  for (const { value, file: name } of cases) {
    const verdicts = enrollmentVerdicts(value.request, value.stored?.approvalKey ?? null);
    assert.deepEqual(verdicts, { identityValid: value.facts.identityValid, approvalValid: value.facts.approvalValid,
      previousApprovalValid: value.facts.previousApprovalValid }, name);
  }
});

test("an altered body, a swapped key or a non-P-256 key never verifies", () => {
  const request = file("enroll.request.json") as EnrollDevice;
  assert.equal(enrollmentVerdicts({ ...request, body: { ...request.body, enrollmentEpoch: 2 } }, null).identityValid, false);
  assert.equal(enrollmentVerdicts({ ...request, sigs: { identity: request.sigs.approval, approval: request.sigs.identity } }, null).approvalValid, false);
  assert.equal(enrollmentVerdicts({ ...request, body: { ...request.body, identityKey: "MCowBQYDK2VwAyEAnrQg2n17oVay5fm66qtS9evHUu664MYQ6tZNNndIgIY" } } as EnrollDevice, null).identityValid, false);
});

test("enrollment requests and registry answers follow the pack exactly", () => {
  for (const f of of("enroll.request")) {
    if (f.expect === "accept") assert.deepEqual(enrollDeviceInput(f.value), f.value, f.file);
    else assert.throws(() => enrollDeviceInput(f.value), (e: unknown) => e instanceof CloudAuthorityError && e.status === 400, f.file);
  }
  for (const f of of("device_service.response")) assert.equal(deviceServiceRecord(f.value), f.expect === "accept", f.file);
  for (const f of of("device_services.list.response")) assert.equal(deviceServicesList(f.value), true, f.file);
  for (const f of of("controller_keys.response")) assert.equal(controllerKeysList(f.value), true, f.file);
});

test("a registry refusal is the pack's error envelope", async () => {
  assert.deepEqual(await cloudFailure(cloudRpcError({ code: "P0001", message: "matrix_denied", details: "rotation_unauthorized" })).json(),
    file("error-rotation.response.json"));
  assert.deepEqual(await cloudFailure(cloudRpcError({ code: "PT409", message: "matrix_conflict", details: "key_conflict" })).json(),
    { error: "matrix_409", details: { reason: "key_conflict" } });
  assert.deepEqual(await cloudFailure(cloudRpcError({ code: "P0001", message: "matrix_invalid", details: "unknown_controller_key" })).json(),
    { error: "matrix_400", details: { reason: "unknown_controller_key" } });
});

// ── The owner routes ────────────────────────────────────────────────────────────────
const owner: DomainIdentity = { issuer: "https://auth.test/", subject: "OWNERSUBJECT", principal: "3f9a1c7e-5b2d-4e8f-9a1b-2c3d4e5f6a7b" };
function routes(options: { open?: boolean; ownerUserId?: string; stored?: unknown; answer?: unknown } = {}) {
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const masCalls: unknown[] = [];
  const mas = { userMatrixId: async (binding: unknown) => { masCalls.push(binding); return options.ownerUserId ?? "@owner-3f9a1c7e5b2d:atumplatform.com"; } } as unknown as MasAuthority;
  const rpc = async (name: string, args: Record<string, unknown>) => {
    calls.push({ name, args });
    if (name === "device_service_registration") return options.stored ?? null;
    return options.answer;
  };
  const handle = matrixDeviceServices(rpc, { open: () => options.open !== false, mas: () => mas });
  const post = (body: unknown) => handle(owner, new Request("https://api.test/api/matrix/v1/device-services",
    { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(body) }), "device-services");
  return { calls, masCalls, handle, post };
}
const record = file("device-service.response.json");

test("a closed cloud answers 503 before any registry or MAS call", async () => {
  const r = routes({ open: false });
  assert.equal((await r.post(file("enroll.request.json"))).status, 503);
  assert.deepEqual(r.calls, []); assert.deepEqual(r.masCalls, []);
});

test("bad signatures and a foreign Matrix user are refused before the registry", async () => {
  const request = file("enroll.request.json");
  const bad = routes();
  const badResponse = await bad.post({ ...request, sigs: { ...request.sigs, identity: file("enroll-bad-identity-signature.case.json").request.sigs.identity } });
  assert.equal(badResponse.status, 400);
  assert.deepEqual(await badResponse.json(), { error: "matrix_400", details: { reason: "bad_signature" } });
  assert.deepEqual(bad.calls, []);
  const foreign = routes({ ownerUserId: "@someone-else:atumplatform.com" });
  const foreignResponse = await foreign.post(request);
  assert.equal(foreignResponse.status, 403);
  assert.deepEqual(await foreignResponse.json(), { error: "matrix_403", details: { reason: "wrong_owner" } });
  assert.deepEqual(foreign.masCalls, [{ issuer: owner.issuer, masUser: owner.subject }], "the owner's Matrix ID is read fresh from MAS");
  assert.deepEqual(foreign.calls, []);
});

test("a first enrollment is 201; the registry gets the body and no previous approval", async () => {
  const r = routes({ answer: { outcome: "enrolled", record } });
  const response = await r.post(file("enroll.request.json"));
  assert.equal(response.status, 201);
  assert.deepEqual(await response.json(), record);
  const enroll = r.calls.find(c => c.name === "device_service_enroll")!;
  assert.deepEqual(enroll.args, { p_owner: owner.principal, p_body: file("enroll.request.json").body, p_previous_verified: false });
});

test("a rotation is verified against the STORED approval key and answers 200", async () => {
  const rotation = file("enroll-rotation.case.json");
  const stored = { deviceServiceId: rotation.stored.deviceServiceId, enrollmentEpoch: 3, identityKeyId: record.identityKeyId,
    approvalKeyId: rotation.stored.approvalKeyId, approvalKey: rotation.stored.approvalKey, matrixDeviceId: "MACBOOKQ7ZK", state: "active" };
  const signed = routes({ stored, answer: { outcome: "rotated", record } });
  assert.equal((await signed.post(rotation.request)).status, 200);
  assert.equal(signed.calls.find(c => c.name === "device_service_enroll")!.args.p_previous_verified, true);
  const forged = routes({ stored, answer: { outcome: "rotated", record } });
  await forged.post(file("enroll-rotation-wrong-previous-key.case.json").request);
  assert.equal(forged.calls.find(c => c.name === "device_service_enroll")!.args.p_previous_verified, false,
    "a previous-approval signature by any other key is not a verified rotation");
  const revoked = routes({ stored: { ...stored, state: "revoked" }, answer: { outcome: "rotated", record } });
  await revoked.post(rotation.request);
  assert.equal(revoked.calls.find(c => c.name === "device_service_enroll")!.args.p_previous_verified, false, "a revoked row authorizes nothing");
});

test("a malformed registry answer is 503", async () => {
  const r = routes({ answer: { outcome: "enrolled", record: { ...record, approvalKey: "leak" } } });
  assert.equal((await r.post(file("enroll.request.json"))).status, 503);
});

test("list and revoke are exact", async () => {
  const list = routes({ answer: file("device-services.list.response.json") });
  const listed = await list.handle(owner, new Request("https://api.test/api/matrix/v1/device-services"), "device-services");
  assert.equal(listed.status, 200);
  assert.deepEqual(await listed.json(), file("device-services.list.response.json"));
  const revoke = routes({ answer: { ...record, state: "revoked", revokedAt: 1791100800000 } });
  const id = record.deviceServiceId;
  const revoked = await revoke.handle(owner, new Request(`https://api.test/api/matrix/v1/device-services/${id}`, { method: "DELETE" }), { kind: "device-service", id });
  assert.equal(revoked.status, 200);
  assert.deepEqual(revoke.calls.map(c => c.args), [{ p_owner: owner.principal, p_device_service: id }]);
  const withBody = routes({ answer: record });
  assert.equal((await withBody.handle(owner, new Request(`https://api.test/x`, { method: "DELETE", body: "{}" }), { kind: "device-service", id })).status, 400);
  assert.deepEqual(withBody.calls, []);
});

test("the controller keys are public, exact and closed with the cloud", async () => {
  const keys = file("controller-keys.response.json");
  const open = matrixControllerKeys(async () => keys, () => true);
  const response = await open(new Request("https://api.test/api/matrix/v1/cloud/controller-keys"));
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), keys);
  assert.equal((await matrixControllerKeys(async () => keys, () => false)(new Request("https://api.test/x"))).status, 503);
  assert.equal((await matrixControllerKeys(async () => ({ keys: [] }), () => true)(new Request("https://api.test/x"))).status, 503,
    "no registered key is unavailable, not an empty pin set");
  assert.equal((await open(new Request("https://api.test/x?y=1"))).status, 400);
});

test("ssh_heartbeat validates exact payload shape, calls device_service_ssh_heartbeat, and checks response", async () => {
  const deviceServiceId = record.deviceServiceId;
  for (const tunnelState of ["online", "sleeping", "offline"] as const) {
    const input = { operation: "ssh_heartbeat", deviceServiceId, enrollmentEpoch: 1, tunnelState };
    assert.deepEqual(deviceSshOperationInput(input), input);
    const answer = { ok: true, recordedAt: 1791100800123 };
    const r = routes({ answer });
    const response = await r.post(input);
    assert.equal(response.status, 200);
    assert.deepEqual(await response.json(), answer);
    assert.deepEqual(r.calls, [{ name: "device_service_ssh_heartbeat", args: { p_owner: owner.principal, p_input: input } }]);
  }

  for (const bad of [
    { operation: "ssh_heartbeat", deviceServiceId, enrollmentEpoch: 1, tunnelState: "degraded" },
    { operation: "ssh_heartbeat", deviceServiceId, enrollmentEpoch: 0, tunnelState: "online" },
    { operation: "ssh_heartbeat", deviceServiceId, enrollmentEpoch: 2147483648, tunnelState: "online" },
    { operation: "ssh_heartbeat", deviceServiceId, enrollmentEpoch: "1", tunnelState: "online" },
    { operation: "ssh_heartbeat", deviceServiceId: "not-a-uuid", enrollmentEpoch: 1, tunnelState: "online" },
    { operation: "ssh_heartbeat", deviceServiceId, enrollmentEpoch: 1, tunnelState: "online", lastHeartbeatAt: 123 },
    { operation: "ssh_heartbeat", deviceServiceId, enrollmentEpoch: 1, tunnelState: "online", recordedAt: 123 },
    { operation: "ssh_heartbeat", deviceServiceId, enrollmentEpoch: 1, tunnelState: "online", owner: owner.principal },
    { operation: "ssh_heartbeat", deviceServiceId, tunnelState: "online" },
  ]) {
    assert.throws(() => deviceSshOperationInput(bad), (e: unknown) => e instanceof CloudAuthorityError && e.status === 400);
    const r = routes({ answer: { ok: true, recordedAt: 1791100800123 } });
    const response = await r.post(bad);
    assert.equal(response.status, 400);
    assert.deepEqual(r.calls, []);
  }

  for (const badReply of [
    null,
    {},
    { ok: false, recordedAt: 1791100800123 },
    { ok: true, recordedAt: -1 },
    { ok: true, recordedAt: "1791100800123" },
    { ok: true, recordedAt: 1791100800123, extra: true },
  ]) {
    assert.throws(() => deviceSshOperationResult("ssh_heartbeat", badReply), (e: unknown) => e instanceof CloudAuthorityError && e.status === 503);
    const r = routes({ answer: badReply });
    const response = await r.post({ operation: "ssh_heartbeat", deviceServiceId, enrollmentEpoch: 1, tunnelState: "online" });
    assert.equal(response.status, 503);
  }
});

test("additive apple_pim scope is accepted on enrollment, record and list while unknown/duplicate/oversize scopes fail closed", async () => {
  const baseReq = file("enroll.request.json") as EnrollDevice;
  const fiveScopes = ["terminal", "files", "computer", "send_file", "apple_pim"];
  const withPim = { ...baseReq, body: { ...baseReq.body, scopes: fiveScopes } };
  const pimOnly = { ...baseReq, body: { ...baseReq.body, scopes: ["apple_pim"] } };

  assert.deepEqual(enrollDeviceInput(withPim), withPim);
  assert.deepEqual(enrollDeviceInput(pimOnly), pimOnly);
  assert.equal(deviceServiceRecord({ ...record, scopes: fiveScopes }), true);
  assert.equal(deviceServiceRecord({ ...record, scopes: ["apple_pim"] }), true);
  assert.equal(deviceServicesList({ deviceServices: [{ ...record, scopes: fiveScopes }] }), true);

  for (const badScopes of [
    [],
    ["apple_pim", "apple_pim"],
    ["apple_pim", "apple_script"],
    ["terminal", "osascript"],
    ["terminal", "files", "computer", "send_file", "apple_pim", "extra"],
  ]) {
    assert.throws(
      () => enrollDeviceInput({ ...baseReq, body: { ...baseReq.body, scopes: badScopes } }),
      (e: unknown) => e instanceof CloudAuthorityError && e.status === 400,
    );
    assert.equal(deviceServiceRecord({ ...record, scopes: badScopes }), false);
  }
});
