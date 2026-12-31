import assert from "node:assert/strict";
import { createHash, generateKeyPairSync, randomBytes, randomUUID, sign } from "node:crypto";
import { readFileSync } from "node:fs";
import test from "node:test";
// @ts-ignore -- repository integration dependency has no installed declarations
import { Pool } from "pg";
import { PERSONAL_ADMISSION_PROFILE as profile } from "@atum/protocol";
import { agentHomeSignedBytes } from "../../src/lib/matrix-agent-home.ts";
import { personalMacAdmission } from "../../src/lib/personal-mac-admission.ts";

const socket = process.env.ATUM_PERSONAL_TEST_SOCKET;
const hash = (s: string) => createHash("sha256").update(s).digest("hex");
const uuid = randomUUID;
const keys = generateKeyPairSync("ec", { namedCurve: "prime256v1" });
const environment = generateKeyPairSync("ed25519").publicKey.export({ format: "pem", type: "spki" }).toString().trim();

test("personal Mac receiver and native SQL races", { skip: !socket }, async t => {
  assert.match(socket!, /^\/tmp\/atum-personal\.[a-zA-Z0-9]{6}$/u);
  const pool = new Pool({ host: socket, port: Number(process.env.PGPORT), user: "postgres", database: "postgres", max: 6 });
  t.after(() => pool.end());
  const tx = await pool.connect();
  const one = async (sql: string, args: unknown[] = []) => (await tx.query(sql, args)).rows[0];
  const bindSql = "select atum_private.personal_mac_bind($1,$2,$3) as id";
  await tx.query("begin");
  const { owner, agent, v, approval, requestId } = await (async () => {
    try {
      assert.equal((await one("select current_setting('atum.cloud_native_test',true) as safe")).safe, "true");
      await one("select set_config('test.identity',$1,true),set_config('test.environment',$2,true)",
        [keys.publicKey.export({ type: "spki", format: "der" }).toString("hex"), environment]);
      await tx.query(readFileSync(new URL("./personal-mac-admission.sql", import.meta.url), "utf8"));
      const { owner, agent } = await one("select current_setting('test.owner') as owner,current_setting('test.agent') as agent");
      const roomId = "!dm:authority.test";
      const v = (await one("select atum_private.personal_mac_authority($1,$2,$3) v", [owner, agent, roomId])).v;
      const approval = {
        host: { profile, capability: "encrypted_owner_dm_document", environmentId: v.environmentId,
          environmentKeySha256: hash(environment), processGeneration: 3 },
        source: "encrypted_owner_dm", ownerUserId: v.ownerUserId, agentUserId: v.agentUserId, senderDevice: "OWNER",
        deviceServiceId: v.placement.location.deviceServiceId, roomId, eventId: "$one", audienceRevision: 1,
        accountEpoch: 2, connectionId: uuid(), inputDigest: hash("sealed"), selection: v.selection,
        provider: "approved_personal_unattended", providerBindingSha256: hash("synthetic selection"), isolated: true,
        workPrincipal: "test", launchFingerprint: hash("launch"), matrixSession: v.matrixSession, expiresAt: Date.now() + 300000,
      };
      const requestId = (await one(bindSql, [owner, agent, approval])).id;
      await tx.query("commit");
      return { owner, agent, v, approval, requestId };
    } finally {
      await tx.query("rollback");
      tx.release();
    }
  })();
  const device = approval.deviceServiceId;
  const work = { threadId: "thread", runId: "run", documentSha256: hash("file"), principal: "test", fingerprint: hash("launch") };
  const file = { documentId: (await pool.query("select document_id from atum_private.personal_mac_turns where request_id=$1",
    [requestId])).rows[0].document_id, documentSha256: work.documentSha256, payloadSha256: hash("outbox"),
    matrixSession: v.matrixSession, outboxId: uuid(), transactionId: uuid() };
  const proof = { owner, requestId, approval, authenticated: true, stopped: false, receivingSendFence: true,
    work: null as typeof work | null, file: null as typeof file | null };
  const receiver = {
    owner, enabled: true, resolve: () => proof,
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
  await record("stop","stopped");
  assert.equal((await pool.query("select publish from atum_private.personal_mac_turns where request_id=$1", [requestId])).rows[0].publish, "completed");
});
