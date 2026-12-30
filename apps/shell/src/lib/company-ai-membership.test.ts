import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { test } from "node:test";

import { companyAIMembershipController } from "./company-ai-membership.ts";

const controller = "75000000-0000-4000-8000-000000000001";
const company = "75000000-0000-4000-8000-000000000002";
const channel = "75000000-0000-4000-8000-000000000003";
const reader = "75000000-0000-4000-8000-000000000004";
const readerExecutor = "75000000-0000-4000-8000-000000000005";
const cos = "75000000-0000-4000-8000-000000000006";
const cosExecutor = "75000000-0000-4000-8000-000000000007";
const roomId = "!company:company-ai.test";
const digest = "a".repeat(64);
const witness = "b".repeat(64);
const bearer = "c".repeat(43);
const credentialDigest = (value: string) => createHash("sha256").update(value, "utf8").digest("hex");

const readerService = { kind: "project_reader", principal: reader, userId: "@reader:company-ai.test",
  executorId: readerExecutor, assignmentEpoch: 1 } as const;
const cosService = { kind: "company_cos", principal: cos, userId: "@cos:company-ai.test",
  executorId: cosExecutor, assignmentEpoch: 2 } as const;
const plan = { schemaVersion: 1, companyId: company, channelId: channel, roomId,
  companyGeneration: 8, channelGeneration: 4, managerAssignmentEpoch: 7,
  combinedScopeDigest: digest, desiredServiceUsers: [readerService, cosService],
  excludedServiceUsers: [], needsReconcile: true };
const observed = [
  { kind: "project_reader", principal: reader, userId: readerService.userId,
    membership: "join", joinEventId: "$reader-join:company-ai.test" },
  { kind: "company_cos", principal: cos, userId: cosService.userId,
    membership: "join", joinEventId: "$cos-join:company-ai.test" },
] as const;

function request(path: string, body?: unknown, query = "", headers: Record<string, string> = {}) {
  return new Request(`https://api.test/company-ai/${path}${query}`, {
    method: body === undefined ? "GET" : "POST",
    headers: { authorization: `Bearer ${bearer}`, "x-atum-controller": controller,
      ...(body === undefined ? {} : { "content-type": "application/json" }), ...headers },
    ...(body === undefined ? {} : { body: JSON.stringify(body) }),
  });
}

function fixture(options: { updateRequired?: boolean; work?: unknown } = {}) {
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const rpc = async (name: string, args: Record<string, unknown>) => {
    calls.push({ name, args });
    assert.equal(args.p_controller, controller);
    assert.equal(args.p_credential_digest, credentialDigest(bearer));
    if (name === "company_ai_membership_work") return options.work ?? { schemaVersion: 1, items: [plan], nextCursor: null };
    if (name === "company_ai_channel_members") return { schemaVersion: 1, companyId: company, channelId: channel,
      roomId, managerAssignmentEpoch: 7, combinedScopeDigest: digest, serviceUsers: observed };
    assert.equal(name, "company_ai_membership_reconciled");
    if (options.updateRequired) return { _error: "update_required" };
    return { schemaVersion: 1, recorded: true, companyId: company, channelId: channel, combinedScopeDigest: digest };
  };
  return { calls, handle: companyAIMembershipController(rpc, () => true) };
}

test("combined membership work carries the complete reader and CoS roster under one digest", async () => {
  const f = fixture();
  const response = await f.handle(request("membership-work"), ["membership-work"]);
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), { schemaVersion: 1, items: [plan], nextCursor: null });
  assert.deepEqual(f.calls[0]?.args, { p_controller: controller,
    p_credential_digest: credentialDigest(bearer), p_cursor: null });
});

test("channel members returns observed membership, never a caller-supplied desired roster", async () => {
  const f = fixture();
  const response = await f.handle(request("channel-members", undefined,
    `?companyId=${company}&channelId=${channel}`), ["channel-members"]);
  assert.equal(response.status, 200);
  assert.deepEqual((await response.json() as { serviceUsers: unknown }).serviceUsers, observed);
});

test("observed-only acknowledgement reaches SQL byte-for-byte and returns the frozen receipt", async () => {
  const f = fixture();
  const input = { schemaVersion: 1, operation: "reconciled", companyId: company, channelId: channel,
    roomId, managerAssignmentEpoch: 7, combinedScopeDigest: digest, policyWitness: witness,
    observedServiceUsers: observed };
  const response = await f.handle(request("membership", input), ["membership"]);
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), { schemaVersion: 1, recorded: true,
    companyId: company, channelId: channel, combinedScopeDigest: digest });
  assert.deepEqual(f.calls.at(-1)?.args.p_input, input);
});

test("a manager that omits or bans a live CoS receives update_required, not incomplete success", async () => {
  const f = fixture({ updateRequired: true });
  const response = await f.handle(request("membership", { schemaVersion: 1, operation: "reconciled",
    companyId: company, channelId: channel, roomId, managerAssignmentEpoch: 7,
    combinedScopeDigest: digest, policyWitness: witness,
    observedServiceUsers: [{ ...observed[0] }, { ...observed[1], membership: "ban", joinEventId: null }],
  }), ["membership"]);
  assert.equal(response.status, 426);
  assert.deepEqual(await response.json(), { schemaVersion: 1, error: { code: "update_required" } });
});

test("desired authority fields and unknown observation fields are refused before SQL", async () => {
  for (const input of [
    { schemaVersion: 1, operation: "reconciled", companyId: company, channelId: channel, roomId,
      managerAssignmentEpoch: 7, combinedScopeDigest: digest, policyWitness: witness,
      observedServiceUsers: observed, desiredServiceUsers: [cosService] },
    { schemaVersion: 1, operation: "reconciled", companyId: company, channelId: channel, roomId,
      managerAssignmentEpoch: 7, combinedScopeDigest: digest, policyWitness: witness,
      observedServiceUsers: [{ ...observed[0], powerLevel: 0 }, observed[1]] },
  ]) {
    const f = fixture();
    const response = await f.handle(request("membership", input), ["membership"]);
    assert.equal(response.status, 400);
    assert.deepEqual(f.calls, []);
  }
});

test("malformed provider work cannot become an empty success", async () => {
  const f = fixture({ work: { schemaVersion: 1, items: [{ ...plan, desiredServiceUsers: [cosService],
    excludedServiceUsers: [cosService] }], nextCursor: null } });
  const response = await f.handle(request("membership-work"), ["membership-work"]);
  assert.equal(response.status, 503);
  assert.deepEqual(await response.json(), { schemaVersion: 1, error: { code: "unavailable" } });
});

test("browser authority headers, bad query selectors and disabled rollout fail closed", async () => {
  const f = fixture();
  assert.equal((await f.handle(request("membership-work", undefined, "", { "x-atum-owner": company }),
    ["membership-work"])).status, 400);
  assert.equal((await f.handle(request("channel-members", undefined, `?companyId=${company}`),
    ["channel-members"])).status, 400);
  const disabled = companyAIMembershipController(async () => null, () => false);
  assert.equal((await disabled(request("membership-work"), ["membership-work"])).status, 503);
});
