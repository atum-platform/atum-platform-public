import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import test from "node:test";
import { masAuthority } from "./matrix-authority.ts";
import { personalMacEnrollment } from "./personal-mac-enrollment.ts";

const owner = { issuer: "https://issuer.test/", subject: "Owner1", principal: randomUUID() };
const agent = randomUUID(), deviceServiceId = randomUUID(), executorId = randomUUID();
const roomId = "!room:test", hostDevice = "HOSTDEVICE01", agentUserId = "@agent:test";
const target = { owner, agent, deviceServiceId, executorId, roomId, hostDevice, agentUserId };
const deviceId = "ATUM_MAC_" + executorId, actor = "Agent1", sessionId = "Session1";
const identity = { agentPrincipal: agent, executorId, userId: agentUserId, deviceId };
const publisherDevice = "ATUM_HOME_PUBLISHER_" + "A".repeat(32);
const scope = (id: string) => "urn:matrix:client:api:* urn:matrix:client:device:" + id;
const expected = /personal_mac_unconfirmed/;

test("bounded operator inventory rejects incomplete pages and preserves the general device allowlist", async () => {
  let page: unknown = { data: [] };
  let reads = 0;
  const fake = async (url: URL | string) => {
    const path = new URL(url).pathname;
    if (path === "/.well-known/openid-configuration")
      return Response.json({ issuer: owner.issuer, token_endpoint: owner.issuer + "token" });
    if (path === "/token") return Response.json({ access_token: "synthetic", token_type: "Bearer", expires_in: 60 });
    assert.equal(path, "/api/admin/v1/personal-sessions");
    assert.equal(new URL(url).searchParams.get("filter[actor_user]"), actor);
    reads++;
    return Response.json(page);
  };
  const mas = masAuthority({ issuer: owner.issuer, nativeClientId: "native", adminBaseUrl: "https://admin.test/",
    introspectionClientId: "reader", introspectionClientSecret: "fixture", operatorClientId: "operator",
    operatorClientSecret: "fixture" }, { pooledFetch: fake, freshFetch: fake });
  await assert.rejects(mas.personalSessions!({ masUser: actor, deviceId }));
  assert.equal(reads, 0);
  await assert.rejects(mas.personalActorSessions!(actor));
  page = { data: [], links: { next: null } };
  assert.deepEqual(await mas.personalActorSessions!(actor), []);
  assert.equal(reads, 2);
});

function fixture() {
  const events: string[] = [];
  const state = {
    cloud: false, current: true, locked: false, round: 0, lease: randomUUID(), lost: "", wrong: "",
    status: "absent", session: null as string | null, revoked: false, exp: Math.floor(Date.now()/1000) + 1800,
    extra: "",
    hook: (_name: string) => {},
  };
  const event = (name: string) => {
    events.push(name);
    state.hook(name);
    if (name === state.lost) throw Error("sensitive upstream details");
  };
  const canonical = { issuer: owner.issuer, agentPrincipal: agent, appId: null, masUser: actor };
  let operationId = randomUUID();
  const begin = (action: string) => ({ ...canonical, ...identity, operationId, action, sessionId: state.session });
  const deps: Parameters<typeof personalMacEnrollment>[1] = {
    enabled: true,
    config: { issuer: owner.issuer, nativeClientId: "native", macCombinedClientId: "combined" },
    async verifyHost(_action, pins) {
      assert.deepEqual(pins, target);
      event("proof");
      return { request: new Request(owner.issuer, { headers: { authorization: "Bearer host" } }),
        current: () => state.current };
    },
    mas: {
      async introspect(token) {
        const host = token === "host";
        event(host ? "owner" : "agent");
        return { active: true, token_type: "access_token", nbf: 1, exp: state.exp + (host ? 0 : state.round),
          ...(host || !state.round ? { iss: owner.issuer } : {}),
          ...(host ? { sub: owner.subject, client_id: "combined", scope: "openid urn:atum:account " + scope(hostDevice) }
            : { sub: actor, scope: scope(deviceId) + " " + scope(deviceId).replaceAll("matrix:", "matrix:org.matrix.msc2967.") }),
          ...(!host && state.wrong === "expiry" ? { exp: state.exp + 2 } : {}),
          ...(!host && state.wrong === "actor" ? { sub: "Other" } : {}),
          ...(!host && state.wrong === "issuer" ? { iss: "https://other.test/" } : {}),
          ...(!host && state.wrong === "scope" ? { scope: scope(deviceId) + " " + scope("OTHER") } : {}),
          ...(!host && state.wrong === "extra" ? { scope: scope(deviceId) + " urn:mas:admin" } : {}),
          ...(host && state.wrong === "owner" ? { sub: "Other" } : {}),
          ...(host && state.wrong === "host" ? { scope: "openid urn:atum:account " + scope("OTHERDEVICE") } : {}) };
      },
      async userStatus({ masUser }) {
        event("status:" + masUser);
        return state.locked && masUser === actor ? "locked" : "active";
      },
      async synapseJoinedRooms(user) {
        assert.equal(user, agentUserId);
        return state.wrong === "rooms" ? [roomId, "!other:test"] : [roomId];
      },
      async personalActorSessions(user) {
        event("inventory");
        assert.equal(user, actor);
        return [
          ...(state.session || state.wrong === "inventory" ? [{ id: sessionId, humanName: "test", scope: scope(deviceId) }] : []),
          ...(state.extra ? [{ id: "Other1", humanName: "test",
            scope: scope(state.extra).replaceAll("matrix:", "matrix:org.matrix.msc2967.") }] : []),
        ];
      },
      async personalSessionStatus(id) {
        assert.equal(id, sessionId);
        event("readback");
        return state.revoked && state.wrong !== "revoke" ? "revoked" : "active";
      },
      async session(kind, binding) {
        if (kind === "revoke") {
          assert.equal(binding.sessionId, sessionId);
          event("revoke");
          state.revoked = true;
          return;
        }
        assert.equal(binding.deviceId, deviceId);
        assert.equal(binding.masUser, actor);
        assert.equal(binding.executorId, executorId);
        assert.equal(state.status, kind === "create" ? "creating" : "rotating");
        event(kind);
        state.exp += 60;
        return { data: { id: state.wrong === "session" ? "Wrong" : sessionId, attributes: {
          access_token: "issued", expires_at: new Date(state.exp * 1000).toISOString(),
        } } };
      },
    },
    async rpc(name, args) {
      if (name === "matrix_executor_mas_binding") {
        assert.deepEqual(args, { p_owner: owner.principal, p_executor: executorId, p_agent: agent, p_enroll: true });
        return canonical;
      }
      if (name === "matrix_suspend_mas_participant") { event("suspend"); return true; }
      assert.equal(name, "matrix_executor_revoked");
      assert.equal(args.p_session, sessionId);
      assert.equal(state.session, sessionId);
      assert.equal(state.status, "revoking");
      state.status = "revoked";
      event("terminal");
    },
    pg: { async query(sql, args) {
      const rows = (result: unknown) => ({ rows: [{ result }] });
      assert.ok(!args.includes("issued"));
      if (sql.includes("agent_home_cloud_only_status")) {
        event("guard");
        if (state.cloud || (args[7] && (args[7] !== state.status || args[8] !== operationId || args[9] !== state.session)))
          return { rows: [] };
        return rows({ lease: state.lease, term: 2, publisher: publisherDevice });
      }
      const name = /atum_private.personal_mac_(\w+)\(/.exec(sql)?.[1];
      if (name === "withdraw") {
        assert.deepEqual(args, [owner.principal, agent, executorId]);
        event(name);
        if (state.status === "revoked") return rows(begin("done"));
        state.status = "revoking";
        return rows(begin(state.session ? "revoke" : "pending"));
      }
      if (name === "finish") {
        assert.deepEqual(args, [owner.principal, executorId, operationId, sessionId, new Date((state.exp + Math.min(0, state.round)) * 1000).toISOString()]);
        state.session = sessionId;
        if (state.status === "revoking") { event("late"); return rows(false); }
        state.status = "active";
        event("finish");
        return rows(state.wrong !== "finish");
      }
      assert.deepEqual(args, [owner.principal, agent, deviceServiceId, executorId, roomId]);
      if (name === "initialize") {
        event(name);
        assert.equal(state.status, "active");
        return rows({ ...identity, initializer: state.wrong !== "initializer" });
      }
      assert.equal(state.status, name === "enroll" ? "absent" : "active");
      operationId = randomUUID();
      state.status = name === "enroll" ? "creating" : "rotating";
      event(name!);
      return rows({ ...begin(name === "enroll" ? "create" : "rotate"),
        ...(state.wrong === "binding" ? { deviceId: "ATUM_AGENT_OTHER" } : {}) });
    } },
    async whoami(token) {
      assert.equal(token, "issued");
      event("whoami");
      return { user_id: agentUserId, device_id: state.wrong === "whoami" ? "OTHER" : deviceId };
    },
    adopt(credential, initializer) {
      assert.equal(state.status, "active");
      assert.deepEqual(credential, { ...identity, accessToken: "issued", expiresAt: (state.exp + Math.min(0, state.round)) * 1000, sessionId });
      assert.deepEqual(initializer, events.includes("renew") ? null : { ...identity, initializer: true });
      event("adopt");
      return true;
    },
    close() { event("close"); },
  };
  return { deps, state, events, ...personalMacEnrollment(target, deps) };
}

test("one reservation and initializer, same-session renewal, local fence before cloud-only withdrawal", async () => {
  const f = fixture();
  assert.equal(await f.enroll(), undefined);
  await assert.rejects(f.enroll(), expected);
  await f.renew();
  f.state.cloud = true;
  f.state.current = false;
  f.deps.enabled = false;
  await f.withdraw();
  assert.deepEqual(f.events.filter(e => !/^(status:|owner|agent|guard|proof|inventory|readback)/.test(e)),
    ["enroll", "create", "whoami", "finish", "initialize", "adopt",
      "renew", "rotate", "whoami", "finish", "adopt", "close", "withdraw", "revoke", "terminal"]);
});

test("personal sessions without iss use the earlier expiry across MAS rounding and rotation", async () => {
  const f = fixture();
  f.state.round = 1;
  await f.enroll();
  f.state.round = -1;
  await f.renew();
  assert.equal(f.events.filter(e => e === "adopt").length, 2);
  await f.withdraw();
});

test("disabled, wrong host, stale account, incomplete inventory or nonreserved binding never mint", async () => {
  for (const which of ["disabled", "owner", "host", "locked", "cloud", "inventory", "binding", "proof"]) {
    const f = fixture();
    f.deps.enabled = which !== "disabled";
    f.state.current = which !== "proof";
    f.state.locked = which === "locked";
    f.state.cloud = which === "cloud";
    f.state.wrong = which;
    await assert.rejects(f.enroll(), expected);
    assert.ok(!f.events.includes("create"), which);
    if (which === "inventory") assert.ok(!f.events.includes("enroll"));
    if (which === "locked") assert.ok(f.events.includes("suspend"));
    if (which === "disabled") assert.deepEqual(f.events, []);
  }
});

test("bad issued identity, mismatched initializer or lost finish fences, records and revokes without release", async () => {
  for (const which of ["actor", "issuer", "expiry", "scope", "extra", "whoami", "finish", "initializer", "lost"]) {
    const f = fixture();
    f.state.wrong = which;
    if (which === "lost") f.state.lost = "finish";
    await assert.rejects(f.enroll(), expected);
    assert.ok(!f.events.includes("adopt"), which);
    assert.equal(f.state.status, "revoked");
    assert.deepEqual(f.events.slice(-6), ["close", "withdraw", "late", "revoke", "readback", "terminal"]);
  }
});

test("unknown begin or create parks the executor and never retries mint", async () => {
  for (const lost of ["enroll", "create"]) {
    const f = fixture();
    f.state.lost = lost;
    await assert.rejects(f.enroll(), expected);
    await assert.rejects(f.enroll(), expected);
    assert.equal(f.events.filter(e => e === "create").length, lost === "create" ? 1 : 0);
    assert.equal(f.state.status, "creating");
    assert.ok(!f.events.includes("adopt"));
  }
});

test("host loss, cloud-only or lease replacement during a wait prevents adoption and preserves cleanup", async () => {
  for (const when of ["enroll", "create", "whoami", "initialize", "finish", "rotate"]) {
    const f = fixture();
    if (when === "rotate") await f.enroll();
    f.state.hook = name => {
      if (name !== when) return;
      if (when === "rotate") f.state.lease = randomUUID();
      else if (when === "finish") f.state.cloud = true;
      else f.state.current = false;
    };
    await assert.rejects(when === "rotate" ? f.renew() : f.enroll(), expected);
    assert.equal(f.events.filter(e => e === "adopt").length, when === "rotate" ? 1 : 0);
    if (when === "enroll") assert.ok(!f.events.includes("create"));
    else assert.equal(f.state.status, "revoked");
  }
});

test("ambiguous or substituted rotation only revokes the known session, and revoke requires terminal proof", async () => {
  for (const which of ["rotate", "session", "revoke"]) {
    const f = fixture();
    await f.enroll();
    f.state.wrong = which;
    if (which === "revoke") {
      await assert.rejects(f.withdraw(), /withdraw_unconfirmed/);
      assert.equal(f.state.status, "revoking");
      assert.ok(!f.events.includes("terminal"));
    } else {
      if (which === "rotate") f.state.lost = "rotate";
      await assert.rejects(f.renew(), expected);
      assert.equal(f.events.filter(e => e === "create").length, 1);
      assert.equal(f.state.status, "revoked");
    }
  }
});

test("withdrawal during MAS create wins, records the late ID and never adopts it", async () => {
  const f = fixture();
  let release!: () => void, entered!: () => void;
  const paused = new Promise<void>(resolve => { release = resolve; });
  const started = new Promise<void>(resolve => { entered = resolve; });
  const session = f.deps.mas.session;
  f.deps.mas.session = async (action, binding) => {
    const value = await session(action, binding);
    if (action === "create") { entered(); await paused; }
    return value;
  };
  const pending = f.enroll();
  await started;
  await assert.rejects(f.enroll(), expected);
  await assert.rejects(f.withdraw(), /withdraw_unconfirmed/);
  release();
  await assert.rejects(pending, expected);
  assert.ok(!f.events.includes("adopt"));
  assert.equal(f.state.status, "revoked");
  assert.equal(f.events.filter(name => name === "create").length, 1);
});

test("Synapse must confirm the agent's sole authorized room before mint, renewal and adoption", async () => {
  for (const phase of ["initial", "whoami", "initialize", "renew", "rotate"]) {
    const f = fixture();
    const renewal = phase === "renew" || phase === "rotate";
    if (renewal) await f.enroll();
    if (phase === "initial") f.state.wrong = "rooms";
    f.state.hook = name => { if (name === phase) f.state.wrong = "rooms"; };
    await assert.rejects(renewal ? f.renew() : f.enroll(), expected);
    if (phase === "initial") assert.ok(!f.events.includes("enroll"));
    else assert.equal(f.state.status, "revoked");
    if (phase === "renew") assert.ok(!f.events.includes("rotate"));
    assert.equal(f.events.filter(e => e === "adopt").length, renewal ? 1 : 0);
  }
});

test("renewal tolerates the registered publisher's own session for the actor and no other device", async () => {
  const first = fixture();
  first.state.extra = publisherDevice;
  await assert.rejects(first.enroll(), expected);
  assert.ok(!first.events.includes("enroll"));
  const f = fixture();
  await f.enroll();
  f.state.extra = publisherDevice;
  await f.renew();
  assert.equal(f.events.filter(e => e === "adopt").length, 2);
  f.state.extra = "ATUM_AGENT_OTHER";
  await assert.rejects(f.renew(), expected);
  assert.equal(f.events.filter(e => e === "rotate").length, 1);
  assert.equal(f.state.status, "revoked");
});
