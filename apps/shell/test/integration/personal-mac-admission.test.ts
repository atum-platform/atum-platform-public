import assert from "node:assert/strict";
import { createHash, generateKeyPairSync, randomBytes, randomUUID, sign } from "node:crypto";
import { readFileSync } from "node:fs";
import test from "node:test";
// @ts-ignore -- repository integration dependency has no installed declarations
import { Pool } from "pg";
import { canonicalJson, deviceSignedBytes, PERSONAL_ADMISSION_PROFILE as profile } from "@atum/protocol";
import { enrollDeviceInput, enrollmentVerdicts } from "../../src/lib/device-services.ts";
import { agentHomeSignedBytes } from "../../src/lib/matrix-agent-home.ts";
import { personalMacAdmission } from "../../src/lib/personal-mac-admission.ts";
import { personalLaunchFingerprint, probePersonalWork, type PersonalWorkConnection } from "../../src/lib/personal-work-host.ts";

const socket = process.env.ATUM_PERSONAL_TEST_SOCKET;
const hash = (s: string) => createHash("sha256").update(s).digest("hex");
const uuid = randomUUID;
const keys = generateKeyPairSync("ec", { namedCurve: "prime256v1" });
const workKeys = generateKeyPairSync("ed25519");
const environment = workKeys.publicKey.export({ format: "pem", type: "spki" }).toString().trim();

test("personal Mac receiver and native SQL races", { skip: !socket }, async t => {
  assert.match(socket!, /^\/tmp\/atum-personal\.[a-zA-Z0-9]{6}$/u);
  const pool = new Pool({ host: socket, port: Number(process.env.PGPORT), user: "postgres", database: "postgres", max: 6 });
  t.after(() => pool.end());
  const tx = await pool.connect();
  const one = async (sql: string, args: unknown[] = []) => (await tx.query(sql, args)).rows[0];
  const bindSql = "select atum_private.personal_mac_bind($1,$2,$3) as id";
  await tx.query("begin");
  const { owner, agent, v, approval, requestId, peer } = await (async () => {
    try {
      assert.equal((await one("select current_setting('atum.cloud_native_test',true) as safe")).safe, "true");
      const approvalKey = generateKeyPairSync("ec", { namedCurve: "prime256v1" });
      const body = {
        deviceServiceId: uuid(), displayName: "Mac A", platform: "macos", osVersion: "15.3",
        identityKey: keys.publicKey.export({ type: "spki", format: "der" }).toString("base64url"),
        approvalKey: approvalKey.publicKey.export({ type: "spki", format: "der" }).toString("base64url"),
        matrix: { userId: "@owner:authority.test", deviceId: "MAC-A", fingerprint: "C".repeat(43) },
        enrollmentEpoch: 1, scopes: ["files","send_file"], issuedAt: Date.now(),
        controllerKeys: ["plJGzaJ5hHeUynWfTlm_C9mDvu1-KPgOm21oBLYWsxg"],
      };
      const signature = (key: typeof keys.privateKey) => sign("sha256", deviceSignedBytes("EnrollDevice", body),
        { key, dsaEncoding: "ieee-p1363" }).toString("base64url");
      const enrollment = enrollDeviceInput({ body, sigs: {
        identity: signature(keys.privateKey), approval: signature(approvalKey.privateKey),
      } });
      assert.deepEqual(enrollmentVerdicts(enrollment, null), {
        identityValid: true, approvalValid: true, previousApprovalValid: false,
      });
      assert.equal(enrollmentVerdicts({ ...enrollment, body: { ...body, displayName: "other" } }, null).identityValid, false);
      await one("select set_config('test.enrollment',$1,true),set_config('test.environment',$2,true)", [body, environment]);
      await tx.query(readFileSync(new URL("./personal-mac-admission.sql", import.meta.url), "utf8"));
      const { owner, agent } = await one("select current_setting('test.owner') as owner,current_setting('test.agent') as agent");
      const roomId = "!dm:authority.test";
      const v = (await one("select atum_private.personal_mac_authority($1,$2,$3) v", [owner, agent, roomId])).v;
      const challenges = new Set<string>();
      const peer: PersonalWorkConnection = {
        connectionId: uuid(), environmentId: v.environmentId, environmentKeyPem: environment,
        current: () => true,
        async probe(input) {
          assert.deepEqual(Object.keys(input).sort(), ["challenge", "connectionId"]);
          assert.equal(input.connectionId, this.connectionId);
          assert.ok(!challenges.has(input.challenge));
          challenges.add(input.challenge);
          const host = { profile, capability: "encrypted_owner_dm_document", environmentId: this.environmentId,
            environmentKeySha256: hash(environment), processGeneration: 3 };
          const bytes = profile + ":probe\n" + canonicalJson({ ...input, host });
          return { host, signature: sign(null, createHash("sha256").update(bytes).digest(), workKeys.privateKey).toString("base64url") };
        },
      };
      const result = await probePersonalWork(peer);
      assert.ok(result);
      assert.equal(result.host.environmentKeySha256, v.environmentKeySha256);
      const inputDigest = hash("sealed"), providerBindingSha256 = hash("synthetic selection");
      const approval = {
        host: result.host,
        source: "encrypted_owner_dm", ownerUserId: v.ownerUserId, agentUserId: v.agentUserId, senderDevice: "OWNER",
        deviceServiceId: v.placement.location.deviceServiceId, roomId, eventId: "$one", audienceRevision: 1,
        accountEpoch: 2, connectionId: result.connectionId, inputDigest, selection: v.selection,
        provider: "approved_personal_unattended", providerBindingSha256, isolated: true,
        workPrincipal: result.workPrincipal,
        launchFingerprint: personalLaunchFingerprint(result.host, result.connectionId, inputDigest, providerBindingSha256),
        matrixSession: v.matrixSession, expiresAt: Date.now() + 300000,
      };
      const requestId = (await one(bindSql, [owner, agent, approval])).id;
      await tx.query("commit");
      return { owner, agent, v, approval, requestId, peer };
    } finally {
      await tx.query("rollback");
      tx.release();
    }
  })();
  const device = approval.deviceServiceId;
  const work = { threadId: "thread", runId: "run", documentSha256: hash("file"),
    principal: approval.workPrincipal, fingerprint: approval.launchFingerprint };
  const file = { documentId: (await pool.query("select document_id from atum_private.personal_mac_turns where request_id=$1",
    [requestId])).rows[0].document_id, documentSha256: work.documentSha256, payloadSha256: hash("outbox"),
    matrixSession: v.matrixSession, outboxId: uuid(), transactionId: uuid() };
  const proof = { owner, requestId, approval, authenticated: true, stopped: false, receivingSendFence: true,
    work: null as typeof work | null, file: null as typeof file | null };
  const receiver = {
    owner, peer, enabled: true, resolve: () => proof,
    connect: async () => {
      const c = await pool.connect();
      await c.query("set role service_role");
      return { query: c.query.bind(c), release: () => c.release(true) };
    },
  };
  let sequence = 0;
  function signed(phase = "launch", change = {}, fence = {}, host = {}) {
    const input = {
      meta: { requestId: uuid(), commandId: uuid(), signer: "mac_executor" as const, signerKeyId: v.keyId,
        deviceServiceId: device, sequence: ++sequence, issuedAt: Date.now()-500, expiresAt: Date.now()+15000,
        nonce: randomBytes(32).toString("base64url"), signature: "" },
      fence: { ownerUserId: v.ownerUserId, agentPrincipal: agent, homeId: v.placement.homeId,
        homeEpoch: v.placement.homeEpoch, executorTerm: v.executorTerm, leaseId: v.leaseId,
        leaseExpiresAtPlatform: v.leaseExpiresAtPlatform, operation: { kind: "invocation", id: requestId }, ...fence },
      host: { ...approval.host, ...host },
      check: { profile, requestId, inputDigest: approval.inputDigest, phase,
        ...(phase === "launch" ? {} : { threadId: work.threadId, runId: work.runId, documentSha256: work.documentSha256 }), ...change },
    };
    input.meta.signature = sign("sha256", agentHomeSignedBytes("PersonalAdmissionV1", input),
      { key: keys.privateKey, dsaEncoding: "ieee-p1363" }).toString("base64url");
    return input;
  }
  const check = async (input: unknown, server: Parameters<typeof personalMacAdmission>[0] = receiver) => (await personalMacAdmission(server, input)).outcome;
  const record = (phase: string, result: string, receipt: unknown = null) =>
    pool.query("select atum_private.personal_mac_record($1,$2,$3,$4)", [requestId, phase, result, receipt]);
  const race = async (phase: string) => {
    const first = signed(phase);
    const results = await Promise.all([first, signed(phase), signed(phase)].map(input => check(input)));
    assert.deepEqual(results.sort(), ["admit", "lookup", "lookup"]);
    assert.equal(await check(first), "refused");
    assert.equal(await check(signed(phase)), "lookup");
  };
  // A different key cannot impersonate the registered Mac.
  const wrongKey = generateKeyPairSync("ec", { namedCurve: "prime256v1" });
  const impostor = signed();
  impostor.meta.signature = sign("sha256", agentHomeSignedBytes("PersonalAdmissionV1", impostor),
    { key: wrongKey.privateKey, dsaEncoding: "ieee-p1363" }).toString("base64url");
  assert.equal(await check(impostor), "refused");
  assert.equal((await pool.query(bindSql,[owner,agent,approval])).rows[0].id, requestId);
  for (const patch of [{ inputDigest: hash("other") }, { audienceRevision: 2 }, { source: "company_dm" }])
    await assert.rejects(pool.query(bindSql,[owner,agent,{ ...approval,...patch }]));
  // A longer operator approval is capped at exactly 15 minutes. Repeated, because a
  // second clock read used to push the cap past the lifetime check about 40% of the time.
  const long = await pool.connect();
  try {
    await long.query("begin");
    for (let n = 0; n < 8; n++)
      await long.query(bindSql,[owner,agent,{ ...approval,eventId: "$long"+n,expiresAt: Date.now()+3600000 }]);
    assert.deepEqual((await long.query("select count(*)::int as capped from atum_private.personal_mac_turns " +
      "where expires_at-issued_at=interval '15 minutes'")).rows, [{ capped: 8 }]);
  } finally { await long.query("rollback"); long.release(); }
  assert.equal(await check(signed(), { ...receiver, enabled: false }), "refused");
  for (const change of [{ current: () => false }, { connectionId: uuid() },
    { probe: async () => ({ host: approval.host }) }, { probe: async () => { throw Error("offline"); } }]) {
    assert.equal(await check(signed(), { ...receiver, peer: { ...peer, ...change } }), "refused");
  }
  let connected = true;
  assert.equal(await check(signed(), { ...receiver, peer: { ...peer, current: () => connected },
    resolve: () => { connected = false; return proof; } }), "refused");
  assert.equal(await check(signed(), { ...receiver, resolve: () => { throw Error("offline"); } }), "refused");
  assert.equal(await check(signed(), { ...receiver, resolve: () => ({ ...proof, owner: uuid() }) }), "refused");
  assert.equal(await check(signed(), { ...receiver, owner: uuid() }), "refused");
  let reads = 0;
  assert.equal(await check(signed(), { ...receiver, resolve: () => ++reads === 1 ? proof : null }), "refused");
  assert.equal(reads, 2);
  const bad = signed();
  bad.meta.sequence++;
  for (const input of [bad, signed("document"), signed("launch",{ companyId: uuid() }), signed("launch",{ owner }),
    signed("launch",{ inputDigest: hash("other") }), signed("launch",{}, { agentPrincipal: uuid() }),
    signed("launch",{}, { executorTerm: v.executorTerm+1 }), signed("launch",{}, { leaseId: uuid() }),
    signed("launch",{}, {}, { processGeneration: 4 })]) assert.equal(await check(input), "refused");
  for (const patch of [{ connectionId: uuid() }, { accountEpoch: 3 }, { providerBindingSha256: hash("new") }, { isolated: false }])
    assert.equal(await check(signed(), { ...receiver, resolve: () => ({ ...proof, approval: { ...approval,...patch } }) }), "refused");
  const admin = await pool.connect();
  try {
    const read = () => admin.query("select atum_private.personal_mac_check($1,$2,null)", [owner, requestId]);
    for (const mutation of [
      "delete from atum_private.personal_mac_registrations",
      "update atum_private.personal_mac_registrations set room='!other:test'",
      "update atum_private.matrix_execution_policies set destination_order=array_append(destination_order,'cloud')",
      "update atum_private.agent_home_placements set location_kind='cloud',location_device_service_id=null",
      "update atum_private.device_services set enrollment_epoch=enrollment_epoch+1",
      "update atum.matrix_agents set mas_user='other'",
      "update atum.matrix_executors set device='ATUM_MAC_'||gen_random_uuid()",
      "update atum_private.agent_home_publication_publishers set publisher_id=gen_random_uuid()",
      "update atum_private.agent_home_publication_publishers set device_id='ATUM_HOME_PUBLISHER_'||repeat('A',32)",
      "update atum_private.work_device_liveness set tunnel_state='offline'",
      "update atum_private.work_routes set route_epoch=2",
      "update atum_private.work_phone_hosts set environment_id=gen_random_uuid()",
      "update atum_private.work_agent_state set excluded=true",
      "delete from atum_private.work_grants",
      "update atum_private.work_account_consents set state='off',revoked_at=now()",
      "update atum_private.agent_home_placements set home_epoch=home_epoch+1",
      "update atum_private.cloud_lease_generations set generation=generation+1",
      "update atum_private.matrix_executor_leases set expires_at=now()",
      "update atum_private.personal_mac_turns set issued_at=now()-interval '2 minutes',expires_at=now()-interval '1 minute'",
      "update atum_private.personal_mac_turns set stopped_at=now()",
      "update atum.matrix_invocations set fence=gen_random_uuid()",
      "with company as (insert into atum.principals(id,kind,state) values(gen_random_uuid(),'organization','active') returning id) " +
        "insert into atum_private.work_phone_company_hosts(device_service_id,company_principal) select device_service_id,id from atum_private.device_services,company",
    ]) {
      await admin.query("begin");
      await read();
      assert.equal((await admin.query(mutation)).rowCount, 1, mutation);
      await assert.rejects(read(), /personal_stale|personal_denied|query returned no rows/, mutation);
      await admin.query("rollback");
    }
  } finally { await admin.query("rollback"); admin.release(); }
  await race("launch");
  await record("launch","unknown");
  assert.equal(await check(signed()), "lookup");
  await assert.rejects(record("launch","completed",{ ...work, fingerprint: hash("wrong") }));
  await record("launch","completed", work);
  proof.work = work;
  assert.equal(await check(signed("publish")), "refused");
  assert.equal(await check(signed("document",{ runId: "wrong" })), "refused");
  // Start two duplicate requests while the first holds the row. Drop its
  // acknowledgement after the DB actually commits.
  const duplicates: Promise<string>[] = [];
  const lost = { ...receiver, connect: async () => {
    const client = await receiver.connect();
    return { ...client, query: async (sql: string, args?: unknown[]) => {
      if (sql === "commit") duplicates.push(check(signed("document")), check(signed("document")));
      const result = await client.query(sql, args);
      if (sql === "commit") throw Error("lost ack");
      return result;
    } };
  } };
  assert.equal(await check(signed("document"), lost), "refused");
  assert.deepEqual(await Promise.all(duplicates), ["lookup", "lookup"]);
  assert.equal(await check(signed("document")), "lookup");
  await record("document","unknown");
  assert.equal(await check(signed("document")), "lookup");
  await assert.rejects(record("document","completed",{ ...file, documentSha256: hash("wrong") }));
  await record("document","completed", file);
  proof.file = file;
  assert.equal(await check(signed("publish"), { ...receiver, resolve: () => ({ ...proof, receivingSendFence: false }) }), "refused");
  assert.equal(await check(signed("publish",{ documentSha256: hash("other") })), "refused");
  // Real 0284 enqueue and send lease, on the same signed approval. Roll back
  // the entire experiment so the independent replay race below starts fresh.
  const wire = JSON.stringify({ algorithm: "m.megolm.v1.aes-sha2", session_id: "test", ciphertext: "YQ" });
  const db = await pool.connect();
  const result = async (sql: string, args: unknown[] = []) => (await db.query(sql, args)).rows[0].result;
  const start = (digest: string) => result("select atum_private.personal_mac_start_send($1,$2,$3,$4) result",
    [owner, requestId, signed("publish"), digest]);
  try {
    await db.query("begin");
    await db.query("set local role service_role");
    assert.equal((await start(hash(wire))).outcome, "admit");
    assert.equal((await start(hash(wire))).outcome, "lookup");
    await db.query("savepoint bound");
    await assert.rejects(start(hash("replacement")), /personal_conflict/);
    await db.query("rollback to bound");
    const { meta: { commandId, sequence, nonce, issuedAt, expiresAt }, fence } = signed("publish");
    const frame = { fence, expectedPlacementRevision: v.placement.placementRevision,
      moveSerializationRevision: v.placement.placementRevision, outboxId: file.outboxId,
      roomId: approval.roomId, transactionId: file.transactionId, payloadSha256: hash(wire),
      replay: { commandId, sequence, nonce, issuedAt, expiresAt } };
    const enqueue = await result("select atum.agent_home_publication_enqueue($1,$2,$3,$4,true,'m.room.encrypted',$5,0,1) result",
      [owner, agent, frame, v.keyId, Buffer.from(wire).toString("base64")]);
    assert.equal(enqueue.state, "queued", JSON.stringify(enqueue));
    const claim = await result("select atum.agent_home_publication_claim_one($1,'sender',45) result", [file.outboxId]);
    const args = [file.outboxId, claim.rows[0].leaseToken];
    const { publisherId, publisherDeviceId } = claim.rows[0];
    assert.match(publisherDeviceId, /^ATUM_HOME_PUBLISHER_[A-F0-9]{32}$/);
    const publisher = [publisherId, publisherDeviceId];
    const pins = [...publisher, "PublisherSession"];
    const lease = (pair = pins) => result("select atum_private.personal_mac_publication_lease($1,'sender',$2,45,$3,$4,$5) result",
      [...args, ...pair]);
    const current = (pair = pins) => result("select atum_private.personal_mac_publication_current($1,'sender',$2,$3,$4,$5) result",
      [...args,...pair]);
    const mint = (pair = publisher, worker = "sender", token = args[1]) =>
      result("select atum_private.personal_mac_publisher($1,$2,$3,$4,$5,$6) result",
        [owner,requestId,...pair,worker,token]);
    assert.equal(await mint(publisher, "wrong"), false);
    assert.equal(await mint(publisher, "sender", uuid()), false);
    assert.equal((await result("select atum.agent_home_publication_lease($1,'sender',$2,45) result", args)).outcome, "refused");
    assert.equal(await mint([uuid(), publisherDeviceId]), false);
    assert.equal(await mint([publisherId, "ATUM_HOME_PUBLISHER_" + "A".repeat(32)]), false);
    assert.equal(await mint(), true);
    await db.query("savepoint reserved");
    await assert.rejects(mint(), /personal_mint_pending/, "unknown create cannot be retried without inventory");
    await db.query("rollback to reserved");
    assert.equal(await current(), false);
    await db.query("savepoint missing");
    await assert.rejects(lease(), /personal_stale/);
    await db.query("rollback to missing");
    assert.equal(await result("select atum.agent_home_publication_publisher_session($1,$2,$3,$4) result",
      [owner, agent, publisherId, pins[2]]), true);
    await db.query("savepoint cleanup");
    const clear = (session: string) => result("select atum.agent_home_publication_publisher_session_clear($1,$2,$3,$4) result",
      [owner, agent, publisherId, session]);
    assert.equal(await clear("Wrong"), false);
    assert.equal(await mint(), false);
    assert.equal(await clear(pins[2]), true);
    assert.equal(await mint(), true);
    await db.query("rollback to cleanup");
    for (const wrong of [[uuid(), pins[1], pins[2]], [publisherId, "other", pins[2]], [...publisher,"Different"]]) {
      await db.query("savepoint mismatch");
      await assert.rejects(lease(wrong), /personal_stale/);
      await db.query("rollback to mismatch");
    }
    await db.query("reset role");
    await db.query("savepoint live");
    const stop = "select atum_private.personal_mac_record($1,'stop','stopped',null)";
    for (const fault of [
      stop, "update atum_private.personal_mac_turns set expires_at=issued_at+interval '1 microsecond' where request_id=$1",
      "update atum_private.personal_mac_turns set publish='unknown' where request_id=$1",
      "update atum_private.personal_mac_turns set wire_sha256=null where request_id=$1",
      "update atum_private.personal_mac_turns set wire_sha256=repeat('0',64) where request_id=$1",
      "update atum_private.agent_home_publication_outbox set operation_id=gen_random_uuid() where operation_id=$1",
      "update atum_private.agent_home_publication_outbox set operation_kind='job' where operation_id=$1",
      "update atum_private.agent_home_publication_outbox set room_id='!wrong:test' where operation_id=$1",
      "update atum_private.agent_home_publication_outbox set transaction_id='other' where operation_id=$1",
    ]) {
      await db.query(fault, [requestId]);
      await db.query("set local role service_role");
      assert.equal(await mint(), false, fault);
      assert.deepEqual(await lease(), { outcome: "refused", reason: "stale_authority" }, fault);
      await db.query("rollback to live");
    }
    await db.query("set local role service_role");
    const sent = await lease();
    assert.equal(sent.outcome, "sending");
    assert.equal(await mint(), false);
    assert.equal(await current(), true);
    assert.equal(await current([...publisher,"Different"]), false);
    await db.query("reset role");
    await db.query("savepoint sending");
    for (const fault of [
      "update atum_private.agent_home_publication_publishers set session_id=null",
      "update atum_private.agent_home_publication_publishers set publisher_id=gen_random_uuid()",
      "update atum_private.agent_home_publication_outbox set lease_token=gen_random_uuid()",
      "update atum_private.agent_home_publication_outbox set lease_expires_at=now()",
      "update atum_private.agent_home_publication_outbox set lease_owner='changed'",
      "update atum_private.agent_home_publication_outbox set transaction_id='changed'",
      "update atum_private.agent_home_publication_outbox set executor_term=executor_term+1",
      "update atum_private.personal_mac_registrations set pending_request=gen_random_uuid()",
      "update atum_private.personal_mac_turns set wire_sha256=repeat('0',64)",
    ]) {
      await db.query(fault);
      assert.equal(await current(), false, fault);
      await db.query("rollback to sending");
    }
    await db.query("set local role service_role");
    assert.equal(Buffer.from(sent.payloadBase64, "base64").toString(), wire);
    assert.deepEqual(await lease(), { outcome: "refused", reason: "stale_authority" });
    await db.query("reset role");
    await db.query("savepoint withdrawal");
    await db.query("select atum_private.personal_mac_withdraw($1,$2,$3)", [owner,agent,v.executor]);
    assert.equal(await current(), false);
    assert.equal((await lease()).outcome, "refused");
    await db.query("rollback to withdrawal");
    await db.query(stop, [requestId]);
    assert.equal(await current(), false);
    assert.equal((await lease()).outcome, "refused");
    await db.query("savepoint stopped");
    await result("select atum.agent_home_publication_fail($1,'sender',$2,'uncertain') result", args);
    // 0281 retains ambiguous sends for an hour before settling them as
    // uncertain. During that interval no worker may reissue the event.
    assert.equal(await result("select state='sending' and lease_token is null and next_attempt_at>=created_at+interval '60 minutes' as result " +
      "from atum_private.agent_home_publication_outbox where outbox_id=$1", [file.outboxId]), true);
    assert.deepEqual(await result("select atum.agent_home_publication_claim_one($1,'other',45) result", [file.outboxId]), { rows: [] });
    await db.query("rollback to stopped");
    assert.equal((await result("select atum.agent_home_publication_complete($1,'sender',$2,'$already-sent') result", args)).outcome, "published");
  } finally { await db.query("rollback"); db.release(true); }
  await race("publish");
  await record("publish","unknown");
  assert.equal(await check(signed("publish")), "lookup");
  await record("publish","completed",{ transactionId: file.transactionId, eventId: "$sent" });
  assert.equal(await check(signed("publish")), "lookup");
  assert.deepEqual((await pool.query("select state,transaction_id,published_event from atum.matrix_invocations where fence=$1",
    [requestId])).rows, [{ state: "completed", transaction_id: file.transactionId, published_event: "$sent" }]);
  // Make the revoker win and prove the in-flight receiver actually blocks.
  const writer = await pool.connect();
  try {
    await writer.query("begin");
    await writer.query("update atum_private.device_services set state='revoked',revoked_at=now() where device_service_id=$1", [device]);
    const pending = check(signed("publish"));
    const deadline = Date.now()+2000;
    while (!(await pool.query("select 1 from pg_stat_activity where $1=any(pg_blocking_pids(pid))", [writer.processID])).rowCount)
      assert.ok(Date.now()<deadline, "claim did not wait on revocation");
    await writer.query("commit");
    assert.equal(await pending, "refused");
  } finally { await writer.query("rollback"); writer.release(); }
  assert.equal(await check(signed("publish")), "refused");
  assert.equal((await pool.query("select atum_private.personal_mac_withdraw($1,$2,$3) b",
    [owner,agent,v.executor])).rows[0].b.action, "revoke");
  assert.equal((await pool.query("select stopped_at is not null stopped from atum_private.personal_mac_turns where request_id=$1",
    [requestId])).rows[0].stopped, true);
  await record("stop","stopped");
  assert.equal((await pool.query("select publish from atum_private.personal_mac_turns where request_id=$1", [requestId])).rows[0].publish, "completed");
});
