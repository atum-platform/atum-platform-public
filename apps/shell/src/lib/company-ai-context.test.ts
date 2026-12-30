import assert from "node:assert/strict";
import { test } from "node:test";

import { companyAIContextController } from "./company-ai-context.ts";
import { MatrixAuthorityError } from "./matrix-authority.ts";

const controller = "75000000-0000-4000-8000-000000000001";
const executor = "75000000-0000-4000-8000-000000000002";
const company = "75000000-0000-4000-8000-000000000003";
const channel = "75000000-0000-4000-8000-000000000004";
const sibling = "75000000-0000-4000-8000-000000000005";
const task = "75000000-0000-4000-8000-000000000006";
const source = "75000000-0000-4000-8000-000000000007";
const bearer = "b".repeat(43);
const leaseToken = "l".repeat(64);
const scopeDigest = "c".repeat(64);

function request(headers: Record<string, string> = {}) {
  return new Request("https://api.test/context", { method: "POST", headers: {
    authorization: `Bearer ${bearer}`, "x-atum-controller": controller,
    "content-type": "application/json", ...headers,
  }, body: JSON.stringify({ schemaVersion: 1, taskId: task, leaseToken }) });
}

function response(channelId = channel) {
  return { schemaVersion: 1, scope: { companyId: company, channelId: channel,
    threadRootEventId: "$root:company-ai.test", historyScope: "channel_shared_history",
    scopeDigest, authorityGeneration: 8, channelGeneration: 4, sourceGeneration: 2,
    requesterMembershipEpoch: 3, channelAdmissionGeneration: 5, correctionRevision: 0 },
  evidence: [{ excerpt: "Release B is funded by the company.", citation: { kind: "channel", sourceId: source,
    channelId, eventId: "$evidence:company-ai.test", at: "2026-10-27T01:00:00Z" },
    assertion: "source", sourceEpoch: 1, publicationGeneration: 2, revisionDigest: "d".repeat(64) }],
  coverage: { state: "live", asOf: "2026-10-27T01:00:00Z", gaps: [] },
  validUntil: "2026-10-27T01:05:00Z" } as const;
}

test("context returns the frozen destination-bound evidence document", async () => {
  const handle = companyAIContextController(async name => {
    assert.equal(name, "company_ai_context"); return response();
  }, () => true);
  const result = await handle(request(), [executor, "context"]);
  assert.equal(result.status, 200);
  assert.deepEqual(await result.json(), response());
});

test("sibling-channel evidence is refused at the Shell boundary without leaking its excerpt", async () => {
  const handle = companyAIContextController(async () => response(sibling), () => true);
  const result = await handle(request(), [executor, "context"]);
  assert.equal(result.status, 403);
  const text = await result.text();
  assert.doesNotMatch(text, /Release B|evidence|75000000-0000-4000-8000-000000000005/u);
});

test("source revocation and forged room headers fail closed", async () => {
  const stale = companyAIContextController(async () => { throw { _error: "source_stale" }; }, () => true);
  assert.equal((await stale(request(), [executor, "context"])).status, 409);
  let calls = 0;
  const guarded = companyAIContextController(async () => { calls++; return response(); }, () => true);
  assert.equal((await guarded(request({ "x-atum-room": "!sibling:company-ai.test" }), [executor, "context"])).status, 400);
  assert.equal(calls, 0);
});

test("channel-roster/1 uses the same controller task authority without caller channel selectors", async () => {
  const roster = {schemaVersion: 1, companyId: company, channelId: channel,
    members: [{userId: "@alice:test", handle: "alice", kind: "human", role: "owner"}]};
  const handle = companyAIContextController(async (name, input) => {
    assert.equal(name, "company_ai_channel_roster_v1");
    assert.equal(input.p_controller, controller);
    assert.equal(input.p_executor, executor);
    assert.deepEqual(input.p_input, {schemaVersion: 1, taskId: task, leaseToken});
    return roster;
  }, () => true);
  const result = await handle(request(), [executor, "channel-roster"]);
  assert.equal(result.status, 200);
  assert.deepEqual(await result.json(), roster);
  assert.equal((await handle(request({"x-atum-channel": sibling}), [executor, "channel-roster"])).status, 400);
});

test("failed roster reads remain failures, never empty successful rosters", async () => {
  const handle = companyAIContextController(async () => {throw {_error: "denied"};}, () => true);
  assert.equal((await handle(request(), [executor, "channel-roster"])).status, 403);
});

test("channel-roster-v2 authenticates controller via SQL BEFORE returning 404 roster_v2_absent when disabled", async () => {
  // Authenticated controller gets 404 roster_v2_absent when flag is OFF (and never calls v2 RPC or leaks context).
  const called: string[] = [];
  const disabled = companyAIContextController(async (name, input) => {
    called.push(name);
    assert.equal(name, "company_ai_context");
    assert.equal(input.p_controller, controller);
    assert.equal(input.p_executor, executor);
    assert.deepEqual(input.p_input, { schemaVersion: 1, taskId: task, leaseToken });
    return response();
  }, () => true, () => false);
  const res = await disabled(request(), [executor, "channel-roster-v2"]);
  assert.equal(res.status, 404);
  const bodyText = await res.text();
  assert.deepEqual(JSON.parse(bodyText), { error: "roster_v2_absent" });
  assert.doesNotMatch(bodyText, /Release B|evidence/u);
  assert.deepEqual(called, ["company_ai_context"]);

  // Invalid/revoked controller bearer (domainRpc MatrixAuthorityError(403)) gets 403 denied when flag is OFF, NOT 404.
  const deniedError = companyAIContextController(async (name) => {
    assert.equal(name, "company_ai_context");
    throw new MatrixAuthorityError(403);
  }, () => true, () => false);
  const deniedRes = await deniedError(request(), [executor, "channel-roster-v2"]);
  assert.equal(deniedRes.status, 403);
  assert.deepEqual(await deniedRes.json(), { schemaVersion: 1, error: { code: "denied" } });

  // Invalid/revoked controller bearer (_error: "denied") also gets 403 denied when flag is OFF, NOT 404.
  const deniedSentinel = companyAIContextController(async () => {
    throw { _error: "denied" };
  }, () => true, () => false);
  const sentinelRes = await deniedSentinel(request(), [executor, "channel-roster-v2"]);
  assert.equal(sentinelRes.status, 403);
  assert.deepEqual(await sentinelRes.json(), { schemaVersion: 1, error: { code: "denied" } });

  // Missing/malformed headers are refused 403 before SQL or flag evaluation.
  let unauthCalls = 0;
  const guarded = companyAIContextController(async () => { unauthCalls += 1; return response(); }, () => true, () => false);
  const unauth = await guarded(new Request("https://api.test/v2", { method: "POST", body: "{}" }), [executor, "channel-roster-v2"]);
  assert.equal(unauth.status, 403);
  assert.equal(unauthCalls, 0);
});

test("channel-roster-v2 returns v2 members with human channelLead/title/reportsTo when enabled while keeping v1 untouched", async () => {
  const rosterV2 = {
    schemaVersion: 2,
    companyId: company,
    channelId: channel,
    members: [
      {
        userId: "@alice:test",
        handle: "alice",
        kind: "human",
        role: "owner",
        channelLead: false,
        title: "Founder",
        reportsTo: "@bob:test",
      },
      {
        userId: "@bob:test",
        handle: "bob",
        kind: "human",
        role: "admin",
        channelLead: true,
        title: "SENTINEL-RED-MANAGER",
        reportsTo: null,
      },
      {
        userId: "@cos:test",
        handle: null,
        kind: "assistant",
        role: "company_cos",
      },
    ],
  };
  const handle = companyAIContextController(async (name, input) => {
    assert.equal(name, "company_ai_channel_roster_v2");
    assert.equal(input.p_controller, controller);
    assert.equal(input.p_executor, executor);
    assert.deepEqual(input.p_input, { schemaVersion: 1, taskId: task, leaseToken });
    return rosterV2;
  }, () => true, () => true);

  const res = await handle(request(), [executor, "channel-roster-v2"]);
  assert.equal(res.status, 200);
  assert.deepEqual(await res.json(), rosterV2);
  assert.equal((await handle(request({ "x-atum-channel": sibling }), [executor, "channel-roster-v2"])).status, 400);

  // Malformed v2 response (e.g., assistant with title) fails closed 503.
  const bad = companyAIContextController(async () => ({
    ...rosterV2,
    members: [{ userId: "@cos:test", handle: null, kind: "assistant", role: "company_cos", title: "Invalid" }],
  }), () => true, () => true);
  assert.equal((await bad(request(), [executor, "channel-roster-v2"])).status, 503);
});
