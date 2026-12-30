import assert from "node:assert/strict";
import test from "node:test";
import { dailyCapNoticeInput, dailyCapNoticeResult, matrixDailyCapNotice } from "./daily-cap-notice.ts";
import { MatrixAuthorityError } from "./matrix-authority.ts";

const owner = { issuer: "https://issuer.test", subject: "owner", principal: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa" };
const agent = "11111111-1111-4111-8111-111111111111";
const claimToken = "22222222-2222-4222-8222-222222222222";
const noticeKey = `daily-cap-notice:${agent}:2026-10-21:eighty_percent`;
const profile = "atum.daily-cap-notice/1";

function request(body: unknown, method = "POST") {
  return new Request(`https://api.test/api/matrix/v1/agents/${agent}/daily-cap-notice`, {
    method,
    headers: { "content-type": "application/json" },
    ...(body === undefined ? {} : { body: JSON.stringify(body) }),
  });
}

test("claim and published bodies are closed and exact", () => {
  assert.deepEqual(dailyCapNoticeInput({ profile, operation: "claim", claimToken }, false),
    { profile, operation: "claim", claimToken });
  assert.deepEqual(dailyCapNoticeInput({ profile, operation: "published", claimToken, noticeKey,
    publishedEvent: "$event:test" }, false),
    { profile, operation: "published", claimToken, noticeKey, publishedEvent: "$event:test" });
  for (const bad of [
    { profile, operation: "claim" },
    { profile, operation: "claim", claimToken, extra: true },
    { profile, operation: "published", claimToken, noticeKey },
    { profile, operation: "published", claimToken, noticeKey: "not-a-key", publishedEvent: "$event:test" },
    { profile: "atum.daily-cap-notice/2", operation: "claim", claimToken },
  ]) assert.throws(() => dailyCapNoticeInput(bad, false));
});

test("the controller body must name its own executor; the owner body must not", () => {
  const executor = "33333333-3333-4333-8333-333333333333";
  assert.deepEqual(dailyCapNoticeInput({ executorId: executor, profile, operation: "claim", claimToken }, true),
    { executorId: executor, profile, operation: "claim", claimToken });
  assert.throws(() => dailyCapNoticeInput({ profile, operation: "claim", claimToken }, true));
});

test("claim answers are closed and carry no cap, spend or remaining figure", () => {
  assert.deepEqual(dailyCapNoticeResult({ profile, state: "none" }), { profile, state: "none" });
  assert.deepEqual(dailyCapNoticeResult({ profile, state: "held" }), { profile, state: "held" });
  assert.deepEqual(dailyCapNoticeResult({ profile, state: "published" }), { profile, state: "published" });
  const claim = dailyCapNoticeResult({ profile, state: "claim", noticeKey, kind: "eighty_percent", day: "2026-10-21" });
  assert.deepEqual(claim, { profile, state: "claim", noticeKey, kind: "eighty_percent", day: "2026-10-21" });
  for (const bad of [
    { profile, state: "claim", noticeKey, kind: "eighty_percent", day: "2026-10-21", usedProtons: 1 },
    { profile, state: "claim", noticeKey, kind: "eighty_percent" },
    { profile, state: "claim", noticeKey: "wrong", kind: "eighty_percent", day: "2026-10-21" },
    { profile, state: "claim", noticeKey, kind: "exhausted", day: "2026-10-21" },
    { profile, state: "none", cap: {} },
  ]) assert.throws(() => dailyCapNoticeResult(bad));
});

test("the owner route calls the owner wrapper with the bearer owner and path agent", async () => {
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const handle = matrixDailyCapNotice(async (name, args) => {
    calls.push({ name, args });
    return { profile, state: "claim", noticeKey, kind: "eighty_percent", day: "2026-10-21" };
  }, { open: () => true });
  const response = await handle(owner, request({ profile, operation: "claim", claimToken }), agent);
  assert.equal(response.status, 200);
  assert.deepEqual(calls, [{ name: "matrix_model_daily_notice", args: {
    p_owner: owner.principal, p_agent: agent, p_input: { profile, operation: "claim", claimToken },
  } }]);
});

test("the owner route refuses a closed owner, a non-POST and a malformed body before RPC", async () => {
  let calls = 0;
  const closed = matrixDailyCapNotice(async () => { calls += 1; }, { open: () => false });
  assert.equal((await closed(owner, request({ profile, operation: "claim", claimToken }), agent)).status, 503);
  const open = matrixDailyCapNotice(async () => { calls += 1; }, { open: () => true });
  assert.equal((await open(owner, request(undefined, "GET"), agent)).status, 400);
  assert.equal((await open(owner, request({ profile, operation: "claim" }), agent)).status, 400);
  assert.equal(calls, 0);
});

test("a foreign-agent SQL refusal stays a 403 with no details", async () => {
  const handle = matrixDailyCapNotice(async () => { throw new MatrixAuthorityError(403); }, { open: () => true });
  const response = await handle(owner, request({ profile, operation: "claim", claimToken }), agent);
  assert.equal(response.status, 403);
  assert.deepEqual(await response.json(), { error: "matrix_403" });
});
