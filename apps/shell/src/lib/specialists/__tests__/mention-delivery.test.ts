// @vitest-environment node
import assert from "node:assert/strict";
import { test, vi } from "vitest";

vi.mock("server-only", () => ({}));

import { deliverAddressedMentionJobs, deliverMentionJobs } from "../mention-delivery";

type QueryResult = { data: unknown; error: null | { message: string } };

function query(result: QueryResult) {
  const builder = {
    select: () => builder,
    eq: () => builder,
    maybeSingle: async () => result,
  };
  return builder;
}

function harness(results: Record<string, QueryResult>) {
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const reads: string[] = [];
  const atum = {
    rpc: async (name: string, args: Record<string, unknown>) => {
      calls.push({ name, args });
      if (name === "claim_mention_turn_jobs") {
        return {
          data: [{
            id: "job-1",
            source_message_id: "message-1",
            conversation_id: "conversation-1",
            user_id: "user-1",
            mention_owner_user_id: "user-1",
            mention_revision: 0,
            lease_token: "lease-1",
          }],
          error: null,
        };
      }
      if (name === "persist_mention_turn_reply") return { data: { state: "completed" }, error: null };
      return { data: true, error: null };
    },
    from: (table: string) => { reads.push(table); return query(results[table] ?? { data: null, error: null }); },
  };
  return {
    calls,
    reads,
    deps: {
      actorUserId: "user-1",
      accessToken: "test-token",
      requestUrl: "https://example.test/api/mention-jobs",
      service: { schema: () => atum },
      actor: { schema: () => { throw new Error("reservation must not run"); } },
    },
  };
}

for (const failingTable of ["messages", "message_mentions"]) {
  test(`a ${failingTable} preflight read error retries without spending a reservation`, async () => {
    const results: Record<string, QueryResult> = {
      messages: { data: { content: "@Atum hi", recalled_at: null, version: 1 }, error: null },
      message_mentions: {
        data: { start_offset: 0, end_offset: 5, mention_token: "@Atum", source_version: 1 },
        error: null,
      },
    };
    results[failingTable] = { data: null, error: { message: "temporary database failure" } };
    const { calls, deps } = harness(results);

    const outcome = await deliverMentionJobs(deps);

    assert.deepEqual(outcome, { unavailable: false, claimed: 1, completed: 0 });
    assert.deepEqual(calls.map(call => call.name), ["claim_mention_turn_jobs", "fail_mention_turn_job"]);
    assert.deepEqual(calls[1]?.args, {
      target_job_id: "job-1",
      target_lease_token: "lease-1",
      error_code: "preflight_unavailable",
      retryable: true,
    });
  });
}

test("an authoritative absent source still revokes the mention", async () => {
  const { calls, deps } = harness({
    messages: { data: null, error: null },
    message_mentions: { data: null, error: null },
  });

  await deliverMentionJobs(deps);

  assert.deepEqual(calls.map(call => call.name), ["claim_mention_turn_jobs", "dead_letter_mention_turn_job"]);
});

test("delivery sends only the human request, without a display-name lookup or server identifiers", async () => {
  const { calls, reads, deps } = harness({
    messages: { data: { content: "@Atum reply with OK", recalled_at: null, version: 1 }, error: null },
    message_mentions: { data: { start_offset: 0, end_offset: 5, mention_token: "@Atum", source_version: 1 }, error: null },
  });
  const fetchImpl = vi.fn<typeof fetch>(async (_url, init) => {
    assert.ok(init);
    const payload = JSON.parse(String(init.body));
    assert.ok(payload.messages[1].content.includes("@Atum reply with OK"));
    for (const id of ["job-1", "message-1", "conversation-1", "user-1", "lease-1"]) {
      assert.ok(!String(init.body).includes(id));
    }
    assert.equal((init.headers as Record<string, string>)["x-atum-reservation-id"], "reservation-1");
    return Response.json({ choices: [{ message: { content: "OK" } }] });
  });
  const actor = { schema: () => ({ rpc: async (name: string) => {
    assert.equal(name, "reserve_owner_managed_alias");
    return { data: { reservation_id: "reservation-1", claim_id: "claim-1" }, error: null };
  } }) };
  const outcome = await deliverMentionJobs({ ...deps, actor, fetchImpl });
  assert.deepEqual(outcome, { unavailable: false, claimed: 1, completed: 1 });
  assert.deepEqual(reads, ["messages", "message_mentions"]);
  assert.equal(fetchImpl.mock.calls.length, 1);
  assert.equal(calls.at(-1)?.name, "persist_mention_turn_reply");
});

test("addressed delivery uses only RPC preflight content and keeps target identity out of the model prompt", async () => {
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const atum = {
    rpc: async (name: string, args: Record<string, unknown>) => {
      calls.push({ name, args });
      if (name === "claim_addressed_turn_jobs") return { data: [{ id: "job-addressed", lease_token: "lease-addressed" }], error: null };
      if (name === "preflight_addressed_turn_job") return { data: { content: "@Lan reply with OK" }, error: null };
      if (name === "persist_addressed_turn_reply") return { data: { state: "completed" }, error: null };
      return { data: true, error: null };
    },
  };
  const fetchImpl = vi.fn<typeof fetch>(async (_url, init) => {
    const body = String(init?.body);
    assert.ok(body.includes("@Lan reply with OK"));
    assert.ok(body.includes("You are the addressed assistant"));
    for (const value of ["job-addressed", "lease-addressed", "target_dispatches", "assistant_identity"]) {
      assert.ok(!body.includes(value));
    }
    return Response.json({ choices: [{ message: { content: "OK" } }] });
  });
  const actor = { schema: () => ({ rpc: async (name: string) => {
    assert.equal(name, "reserve_owner_managed_alias");
    return { data: { reservation_id: "reservation-1", claim_id: "claim-1" }, error: null };
  } }) };

  const outcome = await deliverAddressedMentionJobs({
    actorUserId: "user-1", accessToken: "test-token", requestUrl: "https://example.test/api/mention-jobs",
    service: { schema: () => atum }, actor, fetchImpl,
  });

  assert.deepEqual(outcome, { unavailable: false, claimed: 1, completed: 1 });
  assert.equal(fetchImpl.mock.calls.length, 1);
  assert.deepEqual(calls.map((call) => call.name), [
    "claim_addressed_turn_jobs", "preflight_addressed_turn_job", "persist_addressed_turn_reply",
  ]);
});

test("a room assistant receives only its explicit quote from the fenced preflight", async () => {
  const atum = {
    rpc: async (name: string) => {
      if (name === "claim_addressed_turn_jobs") return { data: [{ id: "job-addressed", lease_token: "lease-addressed" }], error: null };
      if (name === "preflight_addressed_turn_job") return {
        data: {
          content: "@Mai help", quoted_content: "Explicitly shared message",
          context_policy: "addressed_only", private_history: "PRIVATE_HISTORY_CANARY",
        }, error: null,
      };
      if (name === "persist_addressed_turn_reply") return { data: { state: "completed" }, error: null };
      return { data: true, error: null };
    },
  };
  const fetchImpl = vi.fn<typeof fetch>(async (_url, init) => {
    const body = String(init?.body);
    assert.ok(body.includes("Explicitly shared message"));
    assert.ok(!body.includes("PRIVATE_HISTORY_CANARY"));
    return Response.json({ choices: [{ message: { content: "OK" } }] });
  });
  const actor = { schema: () => ({ rpc: async () => ({ data: { reservation_id: "reservation-1", claim_id: "claim-1" }, error: null }) }) };
  await deliverAddressedMentionJobs({
    actorUserId: "user-1", accessToken: "test-token", requestUrl: "https://example.test/api/mention-jobs",
    service: { schema: () => atum }, actor, fetchImpl,
  });
  assert.equal(fetchImpl.mock.calls.length, 1);
});
