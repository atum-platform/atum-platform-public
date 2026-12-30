import assert from "node:assert/strict";
import { test } from "node:test";

import { credentialDigest } from "./cloud-execution-authority.ts";
import { matrixCompanyRoomController } from "./matrix-company-room-controller.ts";
import { MatrixAuthorityError, type MasAuthority } from "./matrix-authority.ts";

const issuer = "https://auth.test/";
const controller = "71000000-0000-4000-8000-000000000001";
const company = "71000000-0000-4000-8000-000000000002";
const otherCompany = "71000000-0000-4000-8000-000000000003";
const project = "71000000-0000-4000-8000-000000000004";
const attempt = "71000000-0000-4000-8000-000000000005";
const managerPrincipal = "71000000-0000-4000-8000-000000000006";
const servicePrincipal = "71000000-0000-4000-8000-000000000007";
const memberPrincipal = "71000000-0000-4000-8000-000000000008";
const managerUserId = "@manager:test";
const serviceUserId = "@service:test";
const memberUserId = "@member:test";
const roomId = "!company-room:test";
const token = "c".repeat(43);

type Plan = Record<string, unknown>;

function plan(overrides: Partial<Plan> = {}): Plan {
  return {
    schemaVersion: 1,
    companyId: company,
    projectId: project,
    issuer,
    authorityGeneration: 4,
    reconciledGeneration: 3,
    displayName: "Company project",
    managerPrincipal,
    managerMasUser: "MANAGER",
    managerUserId,
    servicePrincipal,
    serviceMasUser: "SERVICE",
    serviceUserId,
    members: [{ principal: memberPrincipal, masUser: "MEMBER" }],
    attemptId: attempt,
    createState: "new",
    roomId: null,
    ...overrides,
  };
}

function request(input: Record<string, unknown>, options: { headers?: Record<string, string>; query?: string; method?: string } = {}) {
  return new Request(`https://api.test/company-rooms${options.query ?? ""}`, {
    method: options.method ?? "POST",
    headers: {
      authorization: `Bearer ${token}`,
      "x-atum-controller": controller,
      "content-type": "application/json",
      ...options.headers,
    },
    body: JSON.stringify({ companyId: company, projectId: project, input }),
  });
}

function fixture(options: {
  enabled?: boolean;
  initial?: Plan;
  result?: Plan | Record<string, unknown>;
  status?: Record<string, "active" | "locked" | "deactivated">;
  matrixId?: Record<string, string>;
  rejectReconciled?: boolean;
  statusDelay?: (binding: { issuer: string; masUser: string }) => Promise<void>;
} = {}) {
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const statusCalls: Array<{ issuer: string; masUser: string }> = [];
  const idCalls: Array<{ issuer: string; masUser: string }> = [];
  const initial = options.initial ?? plan();
  const result = options.result ?? initial;
  const mas: MasAuthority = {
    introspect: async () => null,
    session: async () => null,
    agentUser: async () => ({ id: "", matrixUser: "" }),
    userStatus: async binding => {
      statusCalls.push(binding);
      await options.statusDelay?.(binding);
      return options.status?.[binding.masUser] ?? "active";
    },
    userMatrixId: async binding => {
      idCalls.push(binding);
      return options.matrixId?.[binding.masUser] ?? ({ MANAGER: managerUserId, SERVICE: serviceUserId, MEMBER: memberUserId }[binding.masUser] ?? "@unknown:test");
    },
  };
  const rpc = async (name: string, args: Record<string, unknown>) => {
    calls.push({ name, args });
    assert.equal(name, "company_room_controller");
    const input = args.p_input as { operation?: string };
    if (input.operation === "plan") return initial;
    if (input.operation === "begin-create") return result;
    if (input.operation === "reconciled" && options.rejectReconciled) throw new MatrixAuthorityError(403);
    return result;
  };
  return { calls, statusCalls, idCalls, handle: matrixCompanyRoomController({ issuer }, mas, rpc, () => options.enabled !== false) };
}

test("company room plan performs fresh MAS checks and projects only public exact identities", async () => {
  const f = fixture({ initial: plan({ createState: "bound", roomId, reconciledGeneration: 4 }) });
  const response = await f.handle(request({ operation: "plan" }));

  assert.equal(response.status, 200);
  const body = await response.text();
  assert.deepEqual(JSON.parse(body), {
    schemaVersion: 1,
    companyId: company,
    projectId: project,
    authorityGeneration: 4,
    displayName: "Company project",
    managerPrincipal,
    managerUserId,
    servicePrincipal,
    serviceUserId,
    members: [{ principal: memberPrincipal, userId: memberUserId }],
    attemptId: attempt,
    createState: "bound",
    roomId,
    reconciledGeneration: 4,
  });
  assert.deepEqual(f.statusCalls, [
    { issuer, masUser: "MANAGER" }, { issuer, masUser: "SERVICE" }, { issuer, masUser: "MEMBER" },
  ]);
  assert.deepEqual(f.idCalls, f.statusCalls);
  assert.equal(f.calls.length, 2);
  for (const call of f.calls) {
    assert.equal(call.args.p_controller, controller);
    assert.equal(call.args.p_credential_digest, credentialDigest(token));
    assert.equal(call.args.p_company, company);
    assert.equal(call.args.p_project, project);
  }
  assert.doesNotMatch(body, /managerMasUser|serviceMasUser|issuer|MANAGER|SERVICE|MEMBER/);
});

test("begin-create consumes exactly one SQL fence and returns only its boolean decision", async () => {
  const f = fixture({ result: { schemaVersion: 1, attemptId: attempt, createAllowed: false } });
  const response = await f.handle(request({ operation: "begin-create", attemptId: attempt, authorityGeneration: 4 }));

  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), { schemaVersion: 1, attemptId: attempt, createAllowed: false });
  assert.deepEqual(f.calls.map(call => (call.args.p_input as { operation: string }).operation), ["plan", "begin-create"]);
  assert.equal(f.statusCalls.length, 3);
  assert.equal(f.idCalls.length, 3);
});

test("controller rejects disabled, mixed, query, and malformed requests before SQL or MAS", async () => {
  const cases: Array<{ request: Request; fixture: ReturnType<typeof fixture>; status: number }> = [];
  const disabled = fixture({ enabled: false });
  cases.push({ request: request({ operation: "plan" }), fixture: disabled, status: 503 });
  for (const headers of [
    { origin: "https://browser.test" }, { cookie: "session=private" }, { "x-atum-principal": managerPrincipal },
    { authorization: token }, { "x-atum-controller": "invalid" },
  ]) {
    const f = fixture(); cases.push({ request: request({ operation: "plan" }, { headers }), fixture: f, status: 401 });
  }
  const queried = fixture(); cases.push({ request: request({ operation: "plan" }, { query: "?cursor=x" }), fixture: queried, status: 400 });
  const malformed = fixture(); cases.push({ request: request({ operation: "bind", attemptId: attempt, roomId, extra: true }), fixture: malformed, status: 400 });
  for (const entry of cases) {
    assert.equal((await entry.fixture.handle(entry.request)).status, entry.status);
    assert.deepEqual(entry.fixture.calls, []);
    assert.deepEqual(entry.fixture.statusCalls, []);
  }
  const crossCompany = fixture();
  const crossResponse = await crossCompany.handle(new Request("https://api.test/company-rooms", {
    method: "POST", headers: { authorization: `Bearer ${token}`, "x-atum-controller": controller, "content-type": "application/json" },
    body: JSON.stringify({ companyId: otherCompany, projectId: project, input: { operation: "plan" } }),
  }));
  assert.equal(crossResponse.status, 503);
  assert.deepEqual(crossCompany.calls.map(call => (call.args.p_input as { operation: string }).operation), ["plan"]);
  assert.deepEqual(crossCompany.statusCalls, []);
});

test("revoked MAS identities deny the request before a mutable room operation", async () => {
  const f = fixture({ status: { SERVICE: "deactivated" } });
  const response = await f.handle(request({ operation: "bind", attemptId: attempt, roomId }));
  assert.equal(response.status, 403);
  assert.deepEqual(f.calls.map(call => (call.args.p_input as { operation: string }).operation), ["plan"]);
  assert.deepEqual(f.statusCalls, [
    { issuer, masUser: "MANAGER" }, { issuer, masUser: "SERVICE" },
  ]);
});

test("a locked human is excluded from the manager audience, invalidates readiness, and cannot ACK a partial roster", async () => {
  // A previously joined removed member is absent from this C1 projection; the
  // empty target lets the manager ban both it and the locked current member.
  const f = fixture({ status: { MEMBER: "locked" }, rejectReconciled: true });
  const projected = await f.handle(request({ operation: "plan" }));
  assert.equal(projected.status, 200);
  const publicPlan = await projected.text();
  assert.deepEqual(JSON.parse(publicPlan).members, []);
  assert.doesNotMatch(publicPlan, /"MEMBER"|locked/i);
  assert.deepEqual(f.calls.map(call => (call.args.p_input as { operation: string }).operation), ["plan", "invalidate", "plan"]);
  assert.deepEqual(f.statusCalls, [
    { issuer, masUser: "MANAGER" }, { issuer, masUser: "SERVICE" }, { issuer, masUser: "MEMBER" },
  ]);
  assert.deepEqual(f.idCalls, [
    { issuer, masUser: "MANAGER" }, { issuer, masUser: "SERVICE" },
  ]);

  const acknowledgement = await f.handle(request({ operation: "reconciled", attemptId: attempt, roomId,
    authorityGeneration: 4, memberPrincipals: [] }));
  assert.equal(acknowledgement.status, 403);
  assert.equal((f.calls.at(-1)?.args.p_input as { operation?: string }).operation, "invalidate");
  const delayed = await f.handle(request({ operation: "reconciled", attemptId: attempt, roomId,
    authorityGeneration: 4, memberPrincipals: [memberPrincipal] }));
  assert.equal(delayed.status, 403, "a delayed complete-roster ACK cannot restore readiness after a MAS lock");
  assert.equal(f.calls.some(call => (call.args.p_input as { operation?: string }).operation === "reconciled"), false);
});

test("MAS human roster resolution is bounded to eight concurrent reads", async () => {
  const members = Array.from({ length: 9 }, (_, index) => ({
    principal: `72000000-0000-4000-8000-${String(index + 1).padStart(12, "0")}`,
    masUser: `MEMBER${index + 1}`,
  }));
  const matrixId = Object.fromEntries(members.map((member, index) => [member.masUser, `@member${index + 1}:test`]));
  let inFlight = 0, peak = 0;
  const f = fixture({ initial: plan({ members }), matrixId, statusDelay: async binding => {
    if (!/^MEMBER\d+$/.test(binding.masUser)) return;
    inFlight += 1; peak = Math.max(peak, inFlight);
    await new Promise(resolve => setTimeout(resolve, 2));
    inFlight -= 1;
  } });
  assert.equal((await f.handle(request({ operation: "plan" }))).status, 200);
  assert.equal(peak, 8);
});

test("MAS Matrix IDs must match the SQL manager and service bindings and remain unique", async () => {
  for (const [matrixId, calls] of [
    { MANAGER: "@attacker:test" },
    { MEMBER: managerUserId },
  ].map((matrixId, index) => [matrixId, index === 0 ? 2 : 3] as const)) {
    const f = fixture({ matrixId });
    const response = await f.handle(request({ operation: "plan" }));
    assert.equal(response.status, 503);
    assert.deepEqual(f.calls.map(call => (call.args.p_input as { operation: string }).operation), ["plan"]);
    assert.equal(f.statusCalls.length, calls);
    assert.equal(f.idCalls.length, calls);
    assert.doesNotMatch(await response.text(), /attacker|MANAGER|SERVICE|MEMBER/);
  }
});

test("malformed or cross-company SQL plan results fail closed", async () => {
  for (const initial of [
    plan({ companyId: otherCompany }),
    plan({ members: [{ principal: memberPrincipal, masUser: "MEMBER" }, { principal: memberPrincipal, masUser: "OTHER" }] }),
    plan({ managerUserId: serviceUserId }),
    { schemaVersion: 1 },
  ]) {
    const f = fixture({ initial });
    const response = await f.handle(request({ operation: "plan" }));
    assert.equal(response.status, 503);
    assert.deepEqual(f.statusCalls, []);
  }
});

test("generation or roster changes during MAS resolution are rejected before publication", async () => {
  for (const result of [
    plan({ authorityGeneration: 5 }),
    plan({ members: [{ principal: "71000000-0000-4000-8000-000000000009", masUser: "OTHER" }] }),
  ]) {
    const f = fixture({ result });
    const response = await f.handle(request({ operation: "reconciled", attemptId: attempt, roomId, authorityGeneration: 4, memberPrincipals: [memberPrincipal] }));
    assert.equal(response.status, 403);
    assert.equal(f.calls.length, 2);
    assert.equal(f.statusCalls.length, 3);
  }
});

test("malformed begin and post-MAS SQL results never project operational or MAS data", async () => {
  const begin = fixture({ result: { schemaVersion: 1, attemptId: attempt, createAllowed: "yes" } });
  const beginResponse = await begin.handle(request({ operation: "begin-create", attemptId: attempt, authorityGeneration: 4 }));
  assert.equal(beginResponse.status, 503);

  const result = fixture({ result: plan({ issuer: "https://wrong.test/" }) });
  const resultResponse = await result.handle(request({ operation: "bind", attemptId: attempt, roomId }));
  assert.equal(resultResponse.status, 503);
  assert.doesNotMatch(await resultResponse.text(), /MANAGER|SERVICE|MEMBER|https:\/\/wrong/);
});
