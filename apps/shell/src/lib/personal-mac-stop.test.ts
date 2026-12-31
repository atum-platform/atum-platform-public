import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { readFileSync } from "node:fs";
import test from "node:test";
import { personalMacStop, personalMacStopBindings } from "./personal-mac-stop.ts";

const v = JSON.parse(readFileSync(new URL("../../test/integration/personal-work-probe.json", import.meta.url), "utf8"));
const issuer = "https://authority.test/";
const subject = "01JDRVCMPNXQ7R8S9T0V2W3X4Y";
const sender = "PHONE123456";
const config = { issuer, nativeClientId: "mac", iosCombinedClientId: "phone", macCombinedClientId: "desktop" };
const target = { agent: randomUUID(), deviceServiceId: randomUUID(), requestId: randomUUID(),
  roomId: "!dm:authority.test", eventId: "$document" };
const { requestId, agent, deviceServiceId, roomId, eventId } = target;
const binding = { owner: randomUUID(), agent, requestId, workspaceId: randomUUID(), documentId: randomUUID(),
  model: "fixture", inputDigest: v.inputDigest, fingerprint: v.launchFingerprint, expiresAt: 1 };
const denied = { outcome: "refused", fenced: false };

function fixture() {
  const session = { active: true, sub: subject, iss: issuer, client_id: "phone", token_type: "access_token",
    nbf: 1, exp: Math.floor(Date.now()/1000) + 60,
    scope: "openid urn:atum:account urn:matrix:client:api:* urn:matrix:client:device:" + sender };
  const phone = {
    request: new Request(issuer, { headers: { authorization: "Bearer test" } }), config,
    mas: {
      async introspect() { return session; },
      async userStatus(): Promise<"active" | "locked"> { return "active"; },
    },
  };
  const row = { ...binding, host: v.host, connectionId: v.connectionId,
    providerBindingSha256: v.providerBindingSha256, principal: "personal-document:" + v.host.environmentId,
    launch: "started", document: "not_started", publish: "not_started", work: null as unknown };
  const state = { fenced: false, local: false, stops: 0, loseCommit: false, connected: true, reads: 0 };
  const run = { threadId: binding.workspaceId, runId: randomUUID(), status: "running", work: null as unknown };
  const connect = async () => {
    let locked = false, stopping = false, released = false;
    return {
      async query(sql: string, args?: unknown[]) {
        if (sql.includes("for update")) {
          assert.match(sql, /owner_id=atum\.owner_mcp_human_binding/);
          assert.doesNotMatch(sql, /personal_mac_(authority|check)|work_grants|executor_leases/);
          locked = JSON.stringify(args) === JSON.stringify([requestId, agent, deviceServiceId, roomId, eventId, sender, issuer, subject]);
          return { rows: locked ? [{ ...row }] : [] };
        }
        if (sql.includes("stopped_at is not null")) {
          const same = JSON.stringify(args) === JSON.stringify([requestId, agent, deviceServiceId, binding.owner]);
          return { rows: same && state.fenced ? [{ ...row }] : [] };
        }
        if (sql.includes("personal_mac_record")) {
          assert.ok(locked);
          assert.deepEqual(args, [requestId]);
          assert.match(sql, /'stop','stopped',null/);
          stopping = true;
        } else if (sql === "commit") {
          assert.ok(stopping);
          state.fenced = true;
          if (state.loseCommit) throw Error("lost acknowledgement");
        } else assert.ok(["begin", "set local statement_timeout='3s'", "rollback"].includes(sql));
        return { rows: [] };
      },
      release() { assert.equal(released, false); released = true; },
    };
  };
  const peer = {
    environmentId: v.host.environmentId, environmentKeyPem: v.environmentKeyPem,
    current: () => state.connected,
    async reconcile(id: string, _signal: AbortSignal): Promise<unknown> {
      assert.ok(state.fenced && state.local);
      assert.deepEqual(await callbacks.original(id), binding);
      state.reads++;
      return { ...run };
    },
    async stop(id: string, _signal: AbortSignal): Promise<unknown> {
      assert.ok(state.fenced && state.local);
      assert.deepEqual(await callbacks.fenceStop(id), binding);
      state.stops++;
      return "interrupt_requested";
    },
  };
  const scope = { connect, owner: binding.owner, agent, deviceServiceId, peer };
  const callbacks = personalMacStopBindings(scope);
  const receiver = { enabled: true, phone, connect, peer, onFence(id: string) {
    assert.equal(id, requestId);
    state.local = true;
  } };
  return { receiver, callbacks, scope, state, run, row, session, stop: () => personalMacStop(receiver, target) };
}

test("native phone owner, original sender, agent, event, turn, room and Mac are all mandatory", async () => {
  const { receiver, state, stop, session } = fixture();
  for (const patch of [{ owner: binding.owner }, { runId: "untrusted" }, { requestId: randomUUID() },
    { roomId: "!other" }, { agent: randomUUID() }, { eventId: "$other" }, { deviceServiceId: randomUUID() }])
    assert.deepEqual(await personalMacStop(receiver, { ...target, ...patch }), denied);
  assert.deepEqual(await personalMacStop({ ...receiver, enabled: false }, target), denied);
  const good = { ...session };
  for (const patch of [{ active: false }, { client_id: "desktop" }, { sub: "other" }, { exp: 2 },
    { scope: good.scope.replace(sender, "WRONG123456") }, { scope: "openid" }]) {
    Object.assign(session, good, patch);
    assert.deepEqual(await stop(), denied);
  }
  Object.assign(session, good);
  receiver.phone.mas.userStatus = async () => "locked";
  assert.deepEqual(await stop(), denied);
  receiver.phone.mas.userStatus = async () => { throw Error("MAS unavailable"); };
  assert.deepEqual(await stop(), { outcome: "uncertain", fenced: null });
  assert.ok(!state.local && !state.fenced && !state.reads);
});

test("fence before Work even after expiry and lease/grant loss. Only read-back proves interruption", async () => {
  const { callbacks, state, run, scope, stop } = fixture();
  assert.equal(await callbacks.fenceStop(requestId), null);
  assert.equal(await callbacks.original(requestId), null);
  assert.deepEqual(await stop(), { outcome: "requested", fenced: true, document: "not_started", publish: "not_started" });
  assert.deepEqual(await callbacks.fenceStop(requestId), binding);
  assert.equal(await callbacks.fenceStop(randomUUID()), null);
  for (const key of ["agent", "owner", "deviceServiceId"])
    assert.equal(await personalMacStopBindings({ ...scope, [key]: randomUUID() }).original(requestId), null);
  run.status = "interrupted";
  assert.equal((await stop()).outcome, "interrupted");
  assert.equal(state.stops, 1);
});

test("legacy phone requires the same subject on both grants. A missing Mac does not prevent cancellation", async () => {
  const { receiver, session, state } = fixture();
  const offline = async (sub: string) => personalMacStop({ ...receiver, peer: null, phone: {
    request: new Request(issuer, { headers: {
      authorization: "Bearer domain", "x-atum-matrix-authorization": "Bearer matrix",
    } }),
    config: { ...config, iosDomainClientId: "domain", iosMatrixClientId: "matrix" },
    mas: { ...receiver.phone.mas, async introspect(client_id: string) {
      return client_id === "domain" ? { ...session, client_id, scope: "openid" }
        : { ...session, client_id, sub, scope: session.scope.replace("urn:atum:account ", "") };
    } },
  } }, target);
  assert.deepEqual(await offline("different"), denied);
  assert.equal(state.fenced, false);
  assert.deepEqual(await offline(subject), { outcome: "uncertain", fenced: true, document: "not_started", publish: "not_started" });
  assert.ok(state.fenced && state.local && !state.stops);
});

test("a lost Work reply can only be recovered from the same interrupted run", async () => {
  const { receiver, run, stop, state } = fixture();
  const interrupt = receiver.peer.stop;
  receiver.peer.stop = async (...args) => {
    await interrupt(...args);
    run.status = "interrupted";
    throw Error("lost interrupt reply");
  };
  assert.equal((await stop()).outcome, "uncertain");
  assert.equal((await stop()).outcome, "interrupted");
  assert.equal(state.stops, 1);
});

test("disconnect, lost commit and restart never reopen execution or target a replacement installation", async () => {
  const { state, receiver, stop, callbacks, run } = fixture();
  state.loseCommit = true;
  assert.deepEqual(await stop(), { outcome: "uncertain", fenced: null });
  assert.ok(state.local && state.fenced);
  state.loseCommit = false;
  state.connected = false;
  assert.equal((await stop()).outcome, "uncertain");
  assert.equal(await callbacks.original(requestId), null);
  state.connected = true;
  for (const patch of [{ environmentId: randomUUID() }, { environmentKeyPem: "changed" }]) {
    const peer = { ...receiver.peer, ...patch };
    assert.equal((await personalMacStop({ ...receiver, peer }, target)).outcome, "uncertain");
  }
  assert.equal(state.reads, 0);
  run.status = "interrupted";
  assert.equal((await personalMacStop({ ...receiver, peer: { ...receiver.peer } }, target)).outcome, "interrupted");
  assert.equal(state.stops, 0);
});

test("racing completion, changed run, missing receipt and unknown outcomes remain distinct", async () => {
  for (const status of ["completed", "interrupted", "unknown", "different-run", "lost"]) {
    const { receiver, stop, run, state } = fixture();
    const native = receiver.peer.stop;
    receiver.peer.stop = async (...args) => {
      const ack = await native(...args);
      if (status === "lost") throw Error("lost interrupt reply");
      if (status === "different-run") run.runId = randomUUID();
      run.status = status === "different-run" ? "interrupted" : status;
      return ack;
    };
    assert.equal((await stop()).outcome, status === "completed" ? "already_terminal"
      : status === "interrupted" ? "interrupted" : "uncertain");
    assert.ok(state.fenced);
  }
  for (const invalid of [null, { threadId: randomUUID() }, { status: "unknown" }, { projectId: "extra" }]) {
    const { state, receiver, stop, run } = fixture();
    receiver.peer.reconcile = async () => invalid && { ...run, ...invalid };
    assert.equal((await stop()).outcome, "uncertain");
    assert.equal(state.stops, 0);
  }
});

test("previously recorded Work receipt and committed effects survive Stop without a new command", async () => {
  const { state, row, run, stop } = fixture();
  const saved = { threadId: run.threadId, runId: run.runId, fingerprint: binding.fingerprint,
    principal: row.principal, documentSha256: "b".repeat(64) };
  row.launch = row.document = run.status = "completed";
  row.publish = "unknown";
  row.work = saved;
  run.work = { ...saved, runId: randomUUID() };
  assert.equal((await stop()).outcome, "uncertain");
  run.work = saved;
  assert.deepEqual(await stop(), { outcome: "already_terminal", fenced: true, document: "completed", publish: "unknown" });
  assert.equal(state.stops, 0);
});

test("timeout aborts Work. A late read on an uncooperative transport cannot issue an interrupt", async () => {
  const { state, receiver, run, stop } = fixture();
  let finish!: (run: unknown) => void;
  const late = new Promise(resolve => { finish = resolve; });
  let signal: AbortSignal | undefined;
  receiver.peer.reconcile = async (_id, s) => { signal = s; return late; };
  assert.equal((await stop()).outcome, "uncertain");
  assert.ok(signal?.aborted && state.fenced);
  finish(run);
  await new Promise(resolve => setImmediate(resolve));
  assert.equal(state.stops, 0);
});
