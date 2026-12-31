import assert from "node:assert/strict";
import { generateKeyPairSync, randomUUID } from "node:crypto";
import { readFileSync } from "node:fs";
import test from "node:test";
import { personalMacEnrollment } from "../../src/lib/personal-mac-enrollment.ts";
// @ts-ignore -- repository integration dependency has no installed declarations
import { Pool } from "pg";

const socket = process.env.ATUM_PERSONAL_TEST_SOCKET;
const prerequisites = readFileSync(new URL("./personal-mac-admission.sql", import.meta.url), "utf8")
  .split("-- Synthetic MAS only.")[0]!;
const room = "!personal:authority.test";

test("personal reservation serializes native create, initialization, renewal and withdrawal", { skip: !socket }, async t => {
  assert.match(socket!, /^\/tmp\/atum-personal\.[a-zA-Z0-9]{6}$/u);
  const pool = new Pool({ host: socket, port: Number(process.env.PGPORT), user: "postgres", database: "postgres", max: 3 });
  const first = await pool.connect(), second = await pool.connect();
  t.after(async () => { first.release(true); second.release(true); await pool.end(); });
  const query = async (sql: string, args: unknown[] = []) => (await first.query(sql, args)).rows[0];
  assert.equal((await query("select current_setting('atum.cloud_native_test',true) safe")).safe, "true");
  const setup = async (name = randomUUID().replaceAll("-", ""), hostDevice = "MAC-A") => {
    const key = generateKeyPairSync("ec", { namedCurve: "prime256v1" });
    await first.query("begin");
    await query("select set_config('test.identity',$1,true),set_config('test.matrix_source',$2,true),set_config('test.approval',$3,true)", [
      key.publicKey.export({ type: "spki", format: "der" }).toString("hex"),
      { hostDevice, ownerSubject: name, ownerUserId: "@owner-" + name + ":authority.test",
        masUser: "agent" + name, agentUserId: "@agent-" + name + ":authority.test" },
      generateKeyPairSync("ec", { namedCurve: "prime256v1" }).publicKey.export({ type: "spki", format: "der" }).toString("base64url"),
    ]);
    await first.query(prerequisites);
    const { o, a, d } = await query("select current_setting('test.owner') o,current_setting('test.agent') a,current_setting('test.service') d");
    await first.query("commit");
    return [o,a,d,randomUUID(),room] as [string,string,string,string,string];
  };
  await t.test("coordinator crosses the database boundary on create, rotate and revoke", async () => {
    const subject = randomUUID().replaceAll("-", ""), hostDevice = "MACOWNER00001";
    const [principal, agent, deviceServiceId, executorId] = await setup(subject, hostDevice);
    const issuer = "https://authority.test/", actor = "agent" + subject, agentUserId = "@agent-" + subject + ":authority.test";
    const deviceId = "ATUM_MAC_" + executorId, sessionId = "IssuedSession";
    const actions: string[] = [], initializers: boolean[] = [];
    let expires = Math.floor(Date.now() / 1000) + 1800;
    const scope = (id: string) => "urn:matrix:client:api:* urn:matrix:client:device:" + id;
    let active = false, publisher = "";
    const host = personalMacEnrollment({ owner: { principal, issuer, subject }, agent, deviceServiceId, executorId,
      roomId: room, hostDevice, agentUserId }, {
      enabled: true, config: { issuer, nativeClientId: "native", macCombinedClientId: "combined" },
      pg: first,
      rpc: async (name, args) => {
        if (name === "matrix_executor_mas_binding") return (await query(
          "select atum.matrix_executor_mas_binding(p_owner=>$1,p_executor=>$2,p_agent=>$3,p_enroll=>$4) v",
          [args.p_owner,args.p_executor,args.p_agent,args.p_enroll])).v;
        assert.equal(name,"matrix_executor_revoked");
        return (await query("select atum.matrix_executor_revoked($1,$2,$3) v", [args.p_owner,args.p_executor,args.p_session])).v;
      },
      // Only identity, transport and signer responses are synthetic in this test.
      async verifyHost() { return { request: new Request(issuer, { headers: { authorization: "Bearer host" } }), current: () => true }; },
      mas: {
        userStatus: async () => "active",
        synapseJoinedRooms: async () => [room],
        // A document send may hold the registered publisher's own session during renewal.
        personalActorSessions: async () => [
          ...(active ? [{ id: sessionId, humanName: "test", scope: scope(deviceId) }] : []),
          ...(publisher ? [{ id: "PublisherSession", humanName: "test", scope: scope(publisher) }] : []),
        ],
        personalSessionStatus: async () => active ? "active" : "revoked",
        introspect: async token => ({ active: true, token_type: "access_token", nbf: 1, exp: expires,
          ...(token === "host" ? { sub: subject, client_id: "combined", scope: "openid urn:atum:account " + scope(hostDevice) }
            : { sub: actor, scope: scope(deviceId) }) }),
        async session(kind) {
          actions.push(kind);
          active = kind !== "revoke";
          if (kind === "rotate") expires += 600;
          return { data: { id: sessionId, attributes: { access_token: "issued", expires_at: new Date(expires * 1000).toISOString() } } };
        },
      },
      whoami: async () => ({ user_id: agentUserId, device_id: deviceId }),
      adopt(credential, init) {
        assert.equal(credential.deviceId,deviceId);
        initializers.push(!!init);
        return true;
      },
      close() { actions.push("close"); },
    });
    await host.enroll();
    assert.equal((await query("select atum.matrix_executor_lease($1,jsonb_build_object('operation','acquire','executorId',$2::uuid,'protocol',2)) b",
      [principal, executorId])).b.held, true);
    await query("select atum.matrix_agent_home_read($1,$2)",[principal,agent]);
    publisher = (await query("select publisher_device d from atum_private.personal_mac_registrations where executor=$1",
      [executorId])).d;
    assert.match(publisher, /^ATUM_HOME_PUBLISHER_[0-9A-F]{32}$/u);
    await host.renew();
    await host.withdraw();
    assert.deepEqual(actions, ["create","rotate","close","revoke"]);
    assert.deepEqual(initializers, [true,false]);
    assert.equal((await query("select state from atum.matrix_executors where id=$1", [executorId])).state, "revoked");
  });

  const enroll = "select atum_private.personal_mac_enroll($1,$2,$3,$4,$5) b";
  const initialize = "select atum_private.personal_mac_initialize($1,$2,$3,$4,$5) b";
  const renew = "select atum_private.personal_mac_renew($1,$2,$3,$4,$5) b";
  const withdraw = "select atum_private.personal_mac_withdraw($1,$2,$3) b";
  const finish = "select atum_private.personal_mac_finish($1,$2,$3,$4,$5) ok";
  const ordinary = "select atum.matrix_local_executor_begin($1,$2,'enroll',$3,'MAC-A') b";
  const cloud = "insert into atum.matrix_executors(owner,id,agent,kind,state,device,operation_id) " +
    "values($1,$2,$3,'cloud','creating','CLOUD-'||$2::uuid,gen_random_uuid())";
  // Prove a conflicting transaction really waited before checking its result.
  const commitAgainst = async (sql: string, args: unknown[], error?: RegExp) => {
    const pending = second.query(sql, args);
    const checked = error ? assert.rejects(pending, error) : pending;
    const deadline = Date.now()+4000;
    while (!(await pool.query("select 1 where $1=any(pg_blocking_pids($2))", [first.processID, second.processID])).rowCount)
      assert.ok(Date.now()<deadline, "contender never blocked");
    await first.query("commit");
    return await checked;
  };
  for (const path of [ordinary,cloud]) {
    const tuple = await setup();
    const [o,a,,x] = tuple;
    await first.query("begin");
    const created = await query(path, [o,x,a]);
    await commitAgainst(enroll, [o,a,tuple[2],randomUUID(),room], /personal_reserved/);
    if (path===ordinary) {
      assert.equal(created.b.action, "create");
      assert.equal((await query("select atum.matrix_executor_finish($1,$2,$3,'Ordinary',now()+interval '30 min') ok",
        [o,x,created.b.operationId])).ok, true);
      assert.equal((await query(ordinary,[o,x,a])).b.action, "rotate");
    }
  }
  const tuple = await setup();
  const [o,a,d,x] = tuple;
  const scope = [o,a,x];
  const refused = async (mutation: string, args: string[], sql = enroll, values: unknown[] = tuple) => {
    await first.query("begin");
    try {
      assert.equal((await first.query(mutation, args)).rowCount, 1);
      await assert.rejects(query(sql, values), /personal_|query returned no rows|matrix_denied/);
    } finally { await first.query("rollback"); }
  };
  const cloudOnly = "update atum_private.agent_home_cloud_only_settings set enabled=true";
  await refused(cloudOnly, []);
  await refused("update atum_private.device_services set matrix_user_id='@other:authority.test' where device_service_id=$1",[d]);
  await refused("insert into atum_private.agent_home_publication_publishers(owner_principal,agent_principal,publisher_id,device_id) " +
    "values($1,$2,gen_random_uuid(),'ATUM_HOME_PUBLISHER_'||repeat('A',32))",[o,a]);
  await refused("insert into atum_private.agent_home_placements(home_id,owner_principal,agent_principal,location_kind," +
    "location_device_service_id,home_epoch,placement_revision,selected_generation,rollback_floor_generation) " +
    "values(gen_random_uuid(),$1,$2,'mac',$3,1,1,1,1)",[o,a,d]);
  await assert.rejects(query(enroll,[randomUUID(),a,d,x,room]));
  await assert.rejects(query(enroll,[o,a,randomUUID(),x,room]));
  await first.query("begin");
  const b = (await query(enroll,tuple)).b;
  assert.equal(b.deviceId, "ATUM_MAC_"+x);
  assert.equal(b.sessionId, null);
  await commitAgainst(cloud,[o,randomUUID(),a],/personal_reserved/);
  await assert.rejects(query(enroll,tuple), /personal_reserved/);
  await assert.rejects(query(ordinary,[o,randomUUID(),a]), /personal_reserved/);
  await assert.rejects(query(initialize,tuple));
  const issued = [o,x,b.operationId,"Session",new Date(Date.now()+1200000)];
  await refused(cloudOnly,[],finish,issued);
  await refused("update atum_private.device_services set enrollment_epoch=2 where device_service_id=$1",[d],finish,issued);
  await assert.rejects(query(finish,[o,x,null,...issued.slice(3)]));
  await assert.rejects(query(finish.replace("atum_private.personal_mac_finish","atum.matrix_executor_finish"),issued),/personal_reserved/);
  assert.equal((await query(finish,issued)).ok, true);
  await refused(cloudOnly,[],initialize);
  await first.query("begin");
  const identity = await query("select atum.matrix_agent_identity($1,$2) b",[o,x]);
  assert.equal(identity.b.initializer,true);
  await commitAgainst(initialize,tuple,/personal_denied/);
  await assert.rejects(query(initialize,tuple), /personal_denied/);
  await assert.rejects(query(ordinary,[o,x,a]), /personal_reserved/);
  await assert.rejects(query("select atum.matrix_executor_begin($1,$2,'enroll')",[o,x]),/personal_reserved/);
  await assert.rejects(query(renew,tuple));
  const lease = await query("select atum.matrix_executor_lease($1,jsonb_build_object('operation','acquire','executorId',$2::uuid,'protocol',2)) b",[o,x]);
  assert.equal(lease.b.held,true);
  await query("select atum.matrix_agent_home_read($1,$2)",[o,a]);
  // No turn exists yet. Even an unrelated job with a fresh lease is fenced.
  await first.query("begin");
  const job = await query("insert into atum_private.agent_home_publication_outbox(outbox_id,home_id,owner_principal," +
    "agent_principal,home_epoch,executor_term,lease_id,operation_kind,operation_id,placement_revision,room_id," +
    "transaction_id,payload_sha256,state,lease_owner,lease_token,lease_expires_at) " +
    "select gen_random_uuid(),home_id,$1,$2,home_epoch,1,gen_random_uuid(),'job',gen_random_uuid(),placement_revision,$3," +
    "'job',repeat('0',64),'admitted','worker',gen_random_uuid(),now()+interval '1 minute' " +
    "from atum_private.agent_home_placements where agent_principal=$2 returning outbox_id,lease_token",[o,a,room]);
  const claim = [job.outbox_id,job.lease_token];
  await first.query("set local role service_role");
  assert.equal((await query("select atum.agent_home_publication_lease($1,'worker',$2) b",claim)).b.outcome,"refused");
  assert.equal((await query("select atum_private.personal_mac_publication_lease($1,'worker',$2,45,gen_random_uuid(),'A','B') b",
    claim)).b.outcome,"refused");
  await first.query("rollback");
  await assert.rejects(query(renew,[o,a,d,x,"!other:test"]));
  await refused("update atum_private.matrix_execution_policies set destination_order=array_append(destination_order,'cloud') where agent=$1",[a],renew);
  await first.query("begin");
  await query("update atum.matrix_agents set answering_mode='local' where principal=$1",[a]);
  await query("update atum_private.matrix_execution_policies set destination_order=array_append(destination_order,'cloud') where agent=$1",[a]);
  await assert.rejects(query(renew,tuple),/personal_denied/);
  await first.query("rollback");
  await first.query("begin");
  const rotated = (await query(renew,tuple)).b;
  assert.equal(rotated.action,"rotate");
  assert.equal(rotated.deviceId,b.deviceId);
  assert.equal(rotated.sessionId,"Session");
  await commitAgainst(renew,tuple,/matrix_pending/);
  const updated = [o,x,rotated.operationId,"Session",new Date(Date.now()+1800000)];
  await assert.rejects(query(finish,[o,x,rotated.operationId,"Different",updated[4]]));
  await refused("update atum_private.matrix_executor_leases set acquired_at=clock_timestamp(),token=gen_random_uuid() where executor=$1",
    [x],finish,updated);
  assert.equal((await query(finish,updated)).ok,true);
  await first.query("begin");
  assert.equal((await query(withdraw,scope)).b.action,"revoke");
  await commitAgainst(renew,tuple,/personal_stale/);
  assert.equal((await query("select count(*)::int n from atum_private.matrix_executor_leases where executor=$1",[x])).n,0);
  await query("select atum.matrix_executor_revoked($1,$2,'Session')",[o,x]);
  await assert.rejects(query(ordinary,[o,randomUUID(),a]),/personal_reserved/);
  assert.equal((await query(withdraw,scope)).b.action,"done");

  // A late create result remains available for cleanup with the switch closed.
  const next = await setup();
  await first.query("begin");
  const late = (await query(enroll,next)).b;
  await commitAgainst(ordinary,[next[0],randomUUID(),next[1]],/personal_reserved/);
  await first.query("begin");
  await first.query(cloudOnly);
  const target = [next[0],next[1],next[3]];
  assert.equal((await query(withdraw,target)).b.action,"pending");
  assert.equal((await query(finish,[next[0],next[3],late.operationId,"Late",issued[4]])).ok,false);
  assert.equal((await query(withdraw,target)).b.sessionId,"Late");
  await query("select atum.matrix_executor_revoked($1,$2,'Late')",[next[0],next[3]]);
  await first.query("rollback");
});
