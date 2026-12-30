import assert from "node:assert/strict";
import test from "node:test";
import { companyS2SessionWithdrawal } from "./company-s2-session-withdrawal.ts";
import { masAuthority, type MasAuthority, type Rpc } from "./matrix-authority.ts";

const agent = "a0000000-0000-4000-8000-000000000001";
const other = "a0000000-0000-4000-8000-000000000002";
const item = { agent, reason: null, revoke: ["A"] };
const page = { schemaVersion: 1, items: [item], next: null, busy: 0 };
const ack = { schemaVersion: 1, revoked: true };

function fixture(ids = ["A"]) {
  const calls: string[] = [];
  const mas = {
    async session(action: string, { sessionId }: { sessionId: string }) { calls.push(action + sessionId); },
    async personalSessionStatus(id: string) { calls.push("read" + id); return "revoked"; },
  } as MasAuthority;
  const rpc: Rpc = async (name, args) => {
    if (name === "company_s2_session_withdrawal_claim") {
      calls.push("claim");
      return { ...page, items: [{ ...item, revoke: ids }] };
    }
    assert.equal(name, "company_s2_session_revoked");
    assert.equal(args.p_agent, agent);
    calls.push("ack" + args.p_session_id);
    return ack;
  };
  return { rpc, mas, calls };
}

test("both MAS operations are mandatory before the first claim", async () => {
  for (const method of ["session", "personalSessionStatus"]) {
    const f = fixture();
    Reflect.deleteProperty(f.mas, method);
    await assert.rejects(companyS2SessionWithdrawal(f), /s2_withdrawal_not_configured/);
    assert.deepEqual(f.calls, []);
  }
});

test("empty claim makes no MAS calls", async () => {
  const f = fixture();
  const result = await companyS2SessionWithdrawal({ ...f, rpc: async () => ({ ...page, items: [] }) });
  assert.deepEqual(f.calls, []);
  assert.deepEqual(result, { busy: 0, revoked: 0, unconfirmed: 0, unknownSession: 0, transient: 0, failed: 0,
    ackFailed: 0, ackRefused: 0, circuitOpen: false, deadline: false });
});

test("reject the entire malformed page before even the first revoke", async () => {
  const badItems = [
    { ...item, extra: 0 }, { ...item, agent: "bad" }, { ...item, reason: "attention" },
    ...[[], ["A", "A"], ["a-b"], [""], ["a".repeat(256)], Array.from({ length: 65 }, (_, i) => String(i))]
      .map(revoke => ({ ...item, revoke })),
  ];
  for (const raw of [
    null, { ...page, schemaVersion: 2 }, { ...page, extra: true }, { ...page, next: "bad" },
    { ...page, busy: -1 }, { ...page, busy: 0.5 }, { ...page, busy: Number.MAX_SAFE_INTEGER + 1 },
    { ...page, items: Array(17).fill(item) }, ...badItems.map(bad => ({ ...page, items: [item, bad] })),
  ]) {
    const f = fixture();
    await assert.rejects(companyS2SessionWithdrawal({ ...f, rpc: async () => raw }), /s2_withdrawal_claim_invalid/);
    assert.deepEqual(f.calls, []);
  }
});

test("each ID is revoked, confirmed and acknowledged in order", async () => {
  const f = fixture(["A", "B"]);
  assert.equal((await companyS2SessionWithdrawal(f)).revoked, 2);
  assert.deepEqual(f.calls, ["claim", "revokeA", "readA", "ackA", "revokeB", "readB", "ackB"]);
});

test("a failed session does not block later IDs, active is never acknowledged", async () => {
  const f = fixture(["A", "B", "C"]);
  f.mas.personalSessionStatus = async id => {
    if (id === "B") throw new Error("malformed");
    return "revoked";
  };
  const result = await companyS2SessionWithdrawal(f);
  assert.equal(result.failed, 1);
  assert.equal(result.revoked, 2);
  assert.deepEqual(f.calls, ["claim", "revokeA", "ackA", "revokeB", "revokeC", "ackC"]);
  const active = fixture();
  active.mas.personalSessionStatus = async () => "active";
  assert.equal((await companyS2SessionWithdrawal(active)).unconfirmed, 1);
  assert.deepEqual(active.calls, ["claim", "revokeA"]);
});

test("an ambiguous revoke requires a fresh positive read even after idempotent recovery", async () => {
  for (const final of ["active", "revoked"] as const) {
    const f = fixture();
    f.mas.session = async () => { throw new Error("lost response"); };
    let reads = 0;
    f.mas.personalSessionStatus = async () => ++reads === 1 ? "revoked" : final;
    assert.equal((await companyS2SessionWithdrawal(f)).revoked, Number(final === "revoked"));
    assert.equal(reads, 2);
  }
});

test("store failures and refused ack shapes count separately", async () => {
  const f = fixture(["A", "B", "C", "D"]);
  const result = await companyS2SessionWithdrawal({ ...f, rpc: async (name, args) => {
    if (args.p_session_id === "A") throw new Error("s2_withdrawal_store_unavailable");
    if (args.p_session_id === "B") return { ...ack, extra: true };
    if (args.p_session_id === "C") return { ...ack, revoked: false };
    return f.rpc(name, args);
  } });
  assert.equal(result.ackFailed, 1);
  assert.equal(result.ackRefused, 2);
  assert.equal(result.revoked, 1);
});

test("advance over busy pages and stop at the deadline mid-page", async () => {
  const f = fixture(["A", "B"]);
  let clock = 0;
  const result = await companyS2SessionWithdrawal({ ...f, pageLimit: 1, deadlineMs: 10, now: () => clock,
    rpc: async (name, args) => {
      if (args.p_after === null) return { ...page, items: [], next: agent, busy: 1 };
      if (args.p_after) {
        assert.deepEqual(args, { p_after: agent, p_limit: 1 });
        return { ...page, items: [{ agent: other, reason: "pair_retired", revoke: ["A", "B"] }] };
      }
      assert.equal(name, "company_s2_session_revoked");
      assert.deepEqual(args, { p_agent: other, p_session_id: "A" });
      clock = 10;
      return ack;
    } });
  assert.deepEqual(f.calls, ["revokeA", "readA"]);
  assert.equal(result.revoked, 1);
  assert.equal(result.busy, 1);
  assert.equal(result.deadline, true);
});

// Exercise the production MAS client's private transient error, 409 handling and
// resource identity checks with no network traffic or operator credentials.
function client(respond: (path: string) => Response) {
  const fetcher = async (input: string | URL) => {
    const path = new URL(input).pathname;
    if (path.endsWith("openid-configuration")) return Response.json({
      issuer: "https://mas.example/", token_endpoint: "https://mas.example/oauth2/token",
    });
    if (path.endsWith("/token")) return Response.json({ access_token: "fake", token_type: "Bearer", expires_in: 60 });
    return respond(path);
  };
  return masAuthority({ issuer: "https://mas.example/", nativeClientId: "native", introspectionClientId: "reader",
    introspectionClientSecret: "fake", operatorClientId: "operator", operatorClientSecret: "fake",
    adminBaseUrl: "https://admin.example/" }, { pooledFetch: fetcher, freshFetch: fetcher, readRetryDelayMs: 0 });
}

test("duplicate cron run confirms MAS 409 then reads the same resource again before ack", async () => {
  const f = fixture();
  let writes = 0, reads = 0;
  f.mas = client(path => {
    if (path.endsWith("/A/revoke")) return new Response(null, { status: ++writes === 1 ? 204 : 409 });
    assert.equal(path, "/api/admin/v1/personal-sessions/A");
    reads++;
    return Response.json({ data: { type: "personal-session", id: "A", attributes: { revoked_at: "2026-01-01T00:00:00Z" } } });
  });
  for (let i = 0; i < 2; i++) assert.equal((await companyS2SessionWithdrawal(f)).revoked, 1);
  assert.deepEqual(f.calls, ["claim", "ackA", "claim", "ackA"]);
  assert.deepEqual([writes, reads], [2, 3]);
});

test("MAS 404 stays unknown and a malformed read stays failed", async () => {
  const f = fixture(["A", "B"]);
  f.mas = client(path => path.endsWith("/revoke") ? new Response(null, { status: 204 })
    : path.endsWith("/A") ? new Response(null, { status: 404 }) : Response.json({ data: {} }));
  const result = await companyS2SessionWithdrawal(f);
  assert.equal(result.unknownSession, 1);
  assert.equal(result.failed, 1);
  assert.deepEqual(f.calls, ["claim"]);
});

test("three consecutive transient MAS reads open the circuit after the client's bounded repeats", async () => {
  const f = fixture(["A", "B", "C", "D"]);
  let reads = 0, writes = 0;
  f.mas = client(path => {
    if (path.endsWith("/revoke")) { writes++; return new Response(null, { status: 204 }); }
    reads++;
    return new Response(null, { status: path.endsWith("/A") ? 503 : path.endsWith("/B") ? 429 : 408 });
  });
  const result = await companyS2SessionWithdrawal(f);
  assert.equal(result.circuitOpen, true);
  assert.equal(result.transient, 3);
  assert.deepEqual([writes, reads], [3, 6]);
  assert.deepEqual(f.calls, ["claim"]);
});
