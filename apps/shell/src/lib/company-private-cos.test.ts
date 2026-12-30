import assert from "node:assert/strict";
import test from "node:test";
import { COMPANY_PRIVATE_COS_RETENTION_NOTICE, companyPrivateCosNative } from "./company-private-cos.ts";

const company = "37700000-0000-4000-8000-000000000001";
const member = "37700000-0000-4000-8000-000000000002";
const incarnation = "37700000-0000-4000-8000-000000000003";
const actor = { issuer: "https://issuer.invalid", subject: "member", principal: member };
const uncreated = { schemaVersion: 1, state: "uncreated", greetingState: "pending",
  pair: { companyPrincipal: company, memberPrincipal: member, membershipIncarnation: incarnation } };
const accepted = { schemaVersion: 2, profile: "atum.company-private-cos/1.1", state: "preparing",
  greetingState: "pending", operationId: "37700000-0000-4000-8000-000000000004",
  pair: { companyPrincipal: company, memberPrincipal: member, membershipIncarnation: incarnation } };

test("retention copy records completion only after every live and backup copy is verified gone",()=>{
  assert.equal(COMPANY_PRIVATE_COS_RETENTION_NOTICE,
    "Your private Chief of Staff is retired when you leave. After the 30-day retention period, its private home and memory are erased automatically, and backup copies are removed as they expire. We record completion only after we verify every copy is gone.");
});

function request(path: string, method = "GET", body?: unknown, headers: Record<string, string> = {}) {
  return new Request(`https://atum.invalid${path}`, {
    method,
    headers: { ...(body === undefined ? {} : { "content-type": "application/json" }), ...headers },
    ...(body === undefined ? {} : { body: JSON.stringify(body) }),
  });
}

test("own GET derives member authority and never provisions", async () => {
  const calls: unknown[] = [];
  const handle = companyPrivateCosNative(async (name, args) => {
    calls.push({ name, args }); return uncreated;
  }, () => true);
  const response = await handle(actor, request(`/api/matrix/v1/companies/${company}/private-cos`),
    { action: "private-cos-view", companyId: company });
  assert.equal(response.status, 200);
  assert.deepEqual(calls, [{ name: "company_private_cos_read",
    args: { p_actor: member, p_company: company } }]);
});

test("ensure accepts only frozen triggers and returns an honest 202 while queued", async () => {
  const calls: unknown[] = [];
  const handle = companyPrivateCosNative(async (name, args) => {
    calls.push({ name, args }); return accepted;
  }, () => true);
  const input = { schemaVersion: 1, requestId: "37700000-0000-4000-8000-000000000004",
    action: "ensure", trigger: "dm_open" };
  const response = await handle(actor, request(`/api/matrix/v1/companies/${company}/private-cos`, "POST", input,
    { "Atum-Company-Wire": "1.1" }),
    { action: "private-cos-ensure", companyId: company });
  assert.equal(response.status, 202);
  assert.deepEqual(await response.json(), accepted);
  assert.deepEqual(calls, [{ name: "company_private_cos_ensure",
    args: { p_actor: member, p_company: company, p_input: input } }]);
  const denied = await handle(actor, request(`/api/matrix/v1/companies/${company}/private-cos`, "POST",
    { ...input, trigger: "sidebar_render" }), { action: "private-cos-ensure", companyId: company });
  assert.equal(denied.status, 400);
  assert.equal(calls.length, 1);
});

test("v1 refuses async ensure and 1.1 exposes a binding-free preparing GET", async () => {
  const input = { schemaVersion: 1, requestId: "37700000-0000-4000-8000-000000000004",
    action: "ensure", trigger: "dm_open" };
  const handle = companyPrivateCosNative(async (name) =>
    name === "company_private_cos_ensure" ? accepted : accepted, () => true);
  const v1Ensure = await handle(actor,
    request(`/api/matrix/v1/companies/${company}/private-cos`, "POST", input),
    { action: "private-cos-ensure", companyId: company });
  assert.equal(v1Ensure.status, 426);
  assert.deepEqual(await v1Ensure.json(), { schemaVersion: 1, error: { code: "update_required" } });
  const v1Get = await handle(actor, request(`/api/matrix/v1/companies/${company}/private-cos`),
    { action: "private-cos-view", companyId: company });
  assert.equal(v1Get.status, 426);
  const v11Get = await handle(actor, request(`/api/matrix/v1/companies/${company}/private-cos`, "GET", undefined,
    { "Atum-Company-Wire": "1.1" }), { action: "private-cos-view", companyId: company });
  assert.equal(v11Get.status, 200);
  assert.deepEqual(await v11Get.json(), accepted);
});

test("admin budget is the only native request allowed to select a member", async () => {
  const input = { schemaVersion: 1, requestId: "37700000-0000-4000-8000-000000000005",
    memberPrincipal: member, expectedRevision: 1, allowanceMicroProtons: 5_000_000 };
  const handle = companyPrivateCosNative(async (name, args) => {
    assert.equal(name, "company_private_cos_budget_configure");
    assert.deepEqual(args, { p_actor: member, p_company: company, p_input: input });
    return { schemaVersion: 1, companyPrincipal: company, memberPrincipal: member,
      allowanceMicroProtons: 5_000_000, revision: 2 };
  }, () => true);
  const response = await handle(actor, request(`/api/matrix/v1/companies/${company}/private-cos/budget`, "POST", input),
    { action: "private-cos-budget", companyId: company });
  assert.equal(response.status, 200);
});

test("disabled T5 and malformed route identities fail closed", async () => {
  const off = companyPrivateCosNative(async () => uncreated, () => false);
  assert.equal((await off(actor, request("https://atum.invalid"),
    { action: "private-cos-view", companyId: company })).status, 503);
  const on = companyPrivateCosNative(async () => uncreated, () => true);
  assert.equal((await on(actor, request("https://atum.invalid"),
    { action: "private-cos-view", companyId: "not-a-uuid" })).status, 400);
});

test("S1 multi-room wire adapter preserves frozen v1/v1.1/v1.3 ready view and never returns ready triple through POST", async () => {
  const readyView = {
    schemaVersion: 1,
    state: "ready",
    pair: { companyPrincipal: company, memberPrincipal: member, membershipIncarnation: incarnation },
    greetingState: "pending",
    binding: {
      scope: {
        pair: { companyPrincipal: company, memberPrincipal: member, membershipIncarnation: incarnation },
        authorityEpoch: 1,
        contextEpoch: 1,
        homeGeneration: 1,
      },
      agentPrincipal: "37700000-0000-4000-8000-000000000010",
      agentUserId: "@evelyn:example.invalid",
      executorId: "37700000-0000-4000-8000-000000000011",
      homeId: "37700000-0000-4000-8000-000000000012",
      roomId: "!dm-s1:example.invalid",
      storeGeneration: 1,
      profileDigest: "a".repeat(64),
    },
  };
  const input = {
    schemaVersion: 1,
    requestId: "37700000-0000-4000-8000-000000000004",
    action: "ensure",
    trigger: "dm_open",
  };
  // GET with wire 1.3 returns ready view with shared bot identity & real storage_id.
  const handle = companyPrivateCosNative(async (name) =>
    name === "company_private_cos_ensure" ? accepted : readyView, () => true);
  const getRes = await handle(actor,
    request(`/api/matrix/v1/companies/${company}/private-cos`, "GET", undefined, { "Atum-Company-Wire": "1.3" }),
    { action: "private-cos-view", companyId: company });
  assert.equal(getRes.status, 200);
  assert.deepEqual(await getRes.json(), readyView);

  // POST with wire 1.3 ALWAYS returns 202 preparing receipt; wire 1 re-reads readyView (200).
  const post13 = await handle(actor,
    request(`/api/matrix/v1/companies/${company}/private-cos`, "POST", input, { "Atum-Company-Wire": "1.3" }),
    { action: "private-cos-ensure", companyId: company });
  assert.equal(post13.status, 202);
  assert.deepEqual(await post13.json(), accepted);

  const post1 = await handle(actor,
    request(`/api/matrix/v1/companies/${company}/private-cos`, "POST", input),
    { action: "private-cos-ensure", companyId: company });
  assert.equal(post1.status, 200);
  assert.deepEqual(await post1.json(), readyView);

  const delayed = companyPrivateCosNative(async name => name === "company_private_cos_ensure"
    ? { ...accepted, pair: { ...accepted.pair, membershipIncarnation: company } } : readyView, () => true);
  assert.equal((await delayed(actor, request("/private-cos", "POST", input),
    { action: "private-cos-ensure", companyId: company })).status, 503);

  // If SQL erroneously returned a ready triple directly from POST, Shell fails closed 503.
  const badPost = companyPrivateCosNative(async () => readyView, () => true);
  assert.equal((await badPost(actor,
    request(`/api/matrix/v1/companies/${company}/private-cos`, "POST", input, { "Atum-Company-Wire": "1.3" }),
    { action: "private-cos-ensure", companyId: company })).status, 503);
});
