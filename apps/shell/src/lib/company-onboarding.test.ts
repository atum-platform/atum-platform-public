import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { test } from "node:test";

import { companyOnboardingController } from "./company-onboarding.ts";

const controller = "68000000-0000-4000-8000-000000000001";
const intent = "68000000-0000-4000-8000-000000000002";
const company = "68000000-0000-4000-8000-000000000003";
const executor = "68000000-0000-4000-8000-000000000004";
const agent = "68000000-0000-4000-8000-000000000005";
const channel = "68000000-0000-4000-8000-000000000006";
const board = "68000000-0000-4000-8000-000000000007";
const card = "68000000-0000-4000-8000-000000000008";
const room = "!general:onboarding.test";
const transaction = `atum-company-welcome-${"a".repeat(32)}`;
const bearer = "b".repeat(43);
const digest = createHash("sha256").update(bearer, "utf8").digest("hex");
const item = { schemaVersion: 1, intentId: intent, companyId: company, executorId: executor,
  agentPrincipal: agent, agentUserId: "@chief-of-staff:onboarding.test", channelId: channel,
  roomId: room, transactionId: transaction, locale: "vi",
  body: "Chào mừng bạn! Bắt đầu với thẻ ‘Cách dùng không gian công ty’ trên bảng.",
  boardTarget: { companyId: company, boardId: board, cardId: card } };

function request(method: "GET" | "POST", query = "", body?: unknown, headers: Record<string, string> = {}) {
  return new Request(`https://api.test/company-ai/onboarding-welcome${query}`, {
    method, headers: { authorization: `Bearer ${bearer}`, "x-atum-controller": controller,
      ...(body === undefined ? {} : { "content-type": "application/json" }), ...headers },
    ...(body === undefined ? {} : { body: JSON.stringify(body) }),
  });
}

function fixture(overrides: { work?: unknown; commit?: unknown; enabled?: boolean } = {}) {
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const rpc = async (name: string, args: Record<string, unknown>) => {
    calls.push({ name, args });
    if (name === "company_onboarding_welcome_work") return overrides.work
      ?? { schemaVersion: 1, items: [item], nextCursor: null };
    assert.equal(name, "company_onboarding_welcome_commit");
    return overrides.commit ?? { schemaVersion: 1, intentId: intent, state: "published", duplicate: false };
  };
  return { calls, handle: companyOnboardingController(rpc, () => overrides.enabled !== false) };
}

test("returns the exact ready welcome and stable Matrix transaction", async () => {
  const f = fixture();
  const response = await f.handle(request("GET"), ["onboarding-welcome"]);
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), { schemaVersion: 1, items: [item], nextCursor: null });
  assert.deepEqual(f.calls, [{ name: "company_onboarding_welcome_work", args: {
    p_controller: controller, p_credential_digest: digest, p_cursor: null,
  } }]);
});

test("accepts the board fallback after the starter card is archived", async () => {
  const archived = { ...item, boardTarget: { ...item.boardTarget, cardId: null } };
  const response = await fixture({ work: { schemaVersion: 1, items: [archived], nextCursor: null } })
    .handle(request("GET"), ["onboarding-welcome"]);
  assert.equal(response.status, 200);
  assert.deepEqual((await response.json() as { items: unknown[] }).items, [archived]);
});

test("commits only the observed event for the exact returned transaction", async () => {
  const f = fixture();
  const input = { schemaVersion: 1, intentId: intent, transactionId: transaction,
    roomId: room, eventId: "$welcome:onboarding.test" };
  const response = await f.handle(request("POST", "", input), ["onboarding-welcome"]);
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), { schemaVersion: 1, intentId: intent,
    state: "published", duplicate: false });
  assert.deepEqual(f.calls[0]?.args, { p_controller: controller, p_credential_digest: digest, p_input: input });
});

test("malformed provider pages never collapse to empty success", async () => {
  for (const work of [
    { schemaVersion: 1, items: [{ ...item, roomId: "not-a-room" }], nextCursor: null },
    { schemaVersion: 1, items: Array.from({ length: 101 }, () => item), nextCursor: null },
    { schemaVersion: 1, items: [item, item], nextCursor: null },
  ]) {
    const response = await fixture({ work }).handle(request("GET"), ["onboarding-welcome"]);
    assert.equal(response.status, 503);
  }
});

test("browser authority, near misses, changed commit receipts and disabled rollout fail closed", async () => {
  assert.equal((await fixture().handle(request("GET", "", undefined, { origin: "https://evil.test" }),
    ["onboarding-welcome"])).status, 403);
  assert.equal((await fixture().handle(request("GET", "?extra=1"), ["onboarding-welcome"])).status, 400);
  assert.equal((await fixture().handle(request("GET"), ["welcome"])).status, 400);
  const changed = fixture({ commit: { schemaVersion: 1, intentId: company, state: "published", duplicate: false } });
  assert.equal((await changed.handle(request("POST", "", { schemaVersion: 1, intentId: intent,
    transactionId: transaction, roomId: room, eventId: "$welcome:onboarding.test" }),
  ["onboarding-welcome"])).status, 503);
  assert.equal((await fixture({ enabled: false }).handle(request("GET"), ["onboarding-welcome"])).status, 503);
});
