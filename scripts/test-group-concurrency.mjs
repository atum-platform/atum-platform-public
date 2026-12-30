// Real overlapping PostgreSQL sessions, used only by the isolated G1 runner.
import { spawn, execFileSync } from "node:child_process";
import { randomUUID } from "node:crypto";
import assert from "node:assert/strict";

const container = "supabase_db_atum-group-foundation";
const psqlArgs = ["exec", "-i", container, "psql", "-XAt", "-v", "ON_ERROR_STOP=1", "-U", "postgres", "-d", "postgres"];
const ids = Array.from({ length: 34 }, () => randomUUID());
const rooms = [];
const moonApp = "00000000-0000-4000-8000-000000000002";
const moonVersion = randomUUID();
const moonVersionLabel = `g3-concurrency-${moonVersion}`;
const moonSubject = randomUUID();
const moonInstallation = randomUUID();
const moonLink = randomUUID();
const raceAssistant = randomUUID();
let originalMoonVersion = null;
const quote = (value) => `'${String(value).replaceAll("'", "''")}'`;
const id = (index) => quote(ids[index]);
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
function sql(statement) {
  return execFileSync("docker", psqlArgs, { input: statement, encoding: "utf8", stdio: ["pipe", "pipe", "pipe"] }).trim();
}
function session(name) {
  const process = spawn("docker", psqlArgs, { stdio: ["pipe", "pipe", "pipe"] });
  let stdout = "";
  let stderr = "";
  process.stdout.on("data", (data) => { stdout += data; });
  process.stderr.on("data", (data) => { stderr += data; });
  const done = new Promise((resolve) => process.on("close", (code) => resolve({ code, stdout, stderr })));
  process.stdin.write(`set application_name=${quote(name)}; set statement_timeout='8s';\n`);
  return { process, done, output: () => stdout };
}
async function until(check, label) {
  const deadline = Date.now() + 6_000;
  while (Date.now() < deadline) {
    if (check()) return;
    await sleep(30);
  }
  throw new Error(`group_concurrency_timeout:${label}`);
}
async function interleave({ name, held, contender, finish, expectedError }) {
  const a = session(`${name}-holder`);
  const b = session(`${name}-contender`);
  try {
    a.process.stdin.write(`begin; ${held}; select 'G1_LOCK_HELD';\n`);
    await until(() => a.output().includes("G1_LOCK_HELD"), `${name}:holder`);
    b.process.stdin.end(`${contender};\n`);
    await until(() => sql(`select count(*) from pg_stat_activity where application_name=${quote(`${name}-contender`)} and wait_event_type='Lock'`) === "1", `${name}:contender_waiting`);
    a.process.stdin.end(`${finish}; commit;\n`);
    const [first, second] = await Promise.all([a.done, b.done]);
    assert.equal(first.code, 0, `${name}:holder:${first.stderr}`);
    if (expectedError) {
      assert.notEqual(second.code, 0, `${name}:unauthorized contender succeeded`);
      assert.ok(second.stderr.includes(expectedError), `${name}:expected ${expectedError}: ${second.stderr}`);
      assert.ok(!second.stderr.includes("deadlock detected"), `${name}:deadlock`);
    } else assert.equal(second.code, 0, `${name}:contender:${second.stderr}`);
    console.log(`GROUP_CONCURRENCY_OK ${name}`);
    return { first, second };
  } finally {
    a.process.stdin.end(); b.process.stdin.end();
    a.process.kill(); b.process.kill();
  }
}
// Account deletion owns an auth row before the trigger can acquire a room.
// An old room-first writer waits on that row and forms a deadlock cycle. The
// fixed helper returns a retryable error instead; no partial mutation commits.
async function accountDeletionRace(name, actor, room, contender) {
  const a = session(`${name}-delete`)
  const b = session(`${name}-writer`)
  let writerFinished = false
  b.done.then(() => { writerFinished = true })
  try {
    a.process.stdin.write(`begin; select id from auth.users where id=${id(actor)} for update; select 'G1_AUTH_HELD';\n`)
    await until(() => a.output().includes('G1_AUTH_HELD'), `${name}:auth`)
    b.process.stdin.end(`${contender};\n`)
    await until(() => writerFinished || sql(`select count(*) from pg_stat_activity where application_name=${quote(`${name}-writer`)} and wait_event_type='Lock'`) === '1', `${name}:writer`)
    a.process.stdin.end(`delete from auth.users where id=${id(actor)}; commit;\n`)
    const [deleted, written] = await Promise.all([a.done, b.done])
    assert.ok(!`${deleted.stderr} ${written.stderr}`.includes('deadlock detected'), `${name}:deadlock detected`)
    assert.equal(deleted.code, 0, `${name}:delete:${deleted.stderr}`)
    assert.notEqual(written.code, 0, `${name}:writer crossed pending deletion`)
    assert.ok(/temporarily_unavailable|forbidden/.test(written.stderr), `${name}:unexpected rejection:${written.stderr}`)
    assert.equal(sql(`select count(*) from auth.users where id=${id(actor)}`), '0')
    console.log(`GROUP_CONCURRENCY_OK ${name}`)
  } finally { a.process.stdin.end(); b.process.stdin.end(); a.process.kill(); b.process.kill() }
}
function createRoom(members) {
  const room = JSON.parse(sql(`select atum.create_group_conversation(${id(0)},'Concurrent room',array[${members.map((n) => id(n)).join(",")}]::uuid[],gen_random_uuid())`)).conversation_id;
  rooms.push(room);
  return quote(room);
}
const send = (actor, room, text) => `select atum.desktop_send_message(${id(actor)},${room},gen_random_uuid(),${quote(text)},'en',null,'{}',repeat('a',64))`;
const remove = (actor, room, target) => `select atum.remove_group_participant(${id(actor)},${room},${id(target)},gen_random_uuid())`;
const add = (actor, room, target) => `select atum.add_group_participant(${id(actor)},${room},${id(target)},gen_random_uuid())`;
const specialistEpoch = (room, specialist = "moon") => sql(`select membership_epoch from atum.conversation_participants
  where conversation_id=${room} and participant_type='specialist' and specialist=${quote(specialist)} and left_at is null`);
const moonMention = (room) => quote(JSON.stringify({ contract: "atum.addressed-mentions/1", targets: [{
  target: { type: "specialist", id: "moon" }, revision: Number(specialistEpoch(room)), start_offset: 0, end_offset: 5,
}]})) + "::jsonb";
const assistantMention = () => quote(JSON.stringify({ contract: "atum.addressed-mentions/1", targets: [{
  target: { type: "assistant", id: raceAssistant }, revision: 1, start_offset: 0, end_offset: 8,
}]})) + "::jsonb";
const enqueueMoon = (actor, room, messageId, quotedMessage = "null") =>
  `select atum.desktop_enqueue_room_addressed_message(${id(actor)},${room},${quote(messageId)},'@Moon','en',${moonMention(room)},null,${quotedMessage})`;
const enqueueAssistant = (actor, room, messageId) =>
  `select atum.desktop_enqueue_room_addressed_message(${id(actor)},${room},${quote(messageId)},'@RaceBot','en',${assistantMention()},null,null)`;
const addMoon = (actor, room) => `select atum.add_group_specialist(${id(actor)},${room},'moon',gen_random_uuid())`;
const removeMoon = (actor, room) => `select atum.remove_group_specialist(${id(actor)},${room},'moon',gen_random_uuid())`;
function claimRoomJob(sourceMessageId) {
  const claimed = sql(`select json_build_object('id',j.id,'lease',j.lease_token)
    from atum.claim_addressed_room_jobs(1,30) j where j.source_message_id=${quote(sourceMessageId)}`);
  return JSON.parse(claimed);
}
async function revocationRace({ name, held, persist, assertion }) {
  const a = session(`${name}-revoker`);
  const b = session(`${name}-persist`);
  try {
    a.process.stdin.write(`begin; ${held}; select 'G3_REVOCATION_HELD';\n`);
    await until(() => a.output().includes("G3_REVOCATION_HELD"), `${name}:revoker`);
    b.process.stdin.end(`${persist};\n`);
    await until(() => sql(`select count(*) from pg_stat_activity where application_name=${quote(`${name}-persist`)} and wait_event_type='Lock'`) === "1", `${name}:persist_waiting`);
    a.process.stdin.end("commit;\n");
    const [revoked, completed] = await Promise.all([a.done, b.done]);
    assert.equal(revoked.code, 0, `${name}:revoker:${revoked.stderr}`);
    assert.equal(completed.code, 0, `${name}:persist:${completed.stderr}`);
    assert.ok(!`${revoked.stderr} ${completed.stderr}`.includes("deadlock detected"), `${name}:deadlock`);
    assertion();
    console.log(`GROUP_CONCURRENCY_OK ${name}`);
  } finally { a.process.stdin.end(); b.process.stdin.end(); a.process.kill(); b.process.kill(); }
}
async function assistantInversionRace({ name, room, enqueue, assistantId }) {
  const writer = session(`${name}-room-writer`);
  const retire = session(`${name}-retire`);
  try {
    writer.process.stdin.write(`begin; select atum.lock_group_conversation(${room}); select 'G3_ROOM_HELD';\n`);
    await until(() => writer.output().includes("G3_ROOM_HELD"), `${name}:room`);
    retire.process.stdin.end(`begin; update atum.assistants set status='retired',lifecycle_revision=2 where id=${quote(assistantId)}; commit;\n`);
    await until(() => sql(`select count(*) from pg_stat_activity where application_name=${quote(`${name}-retire`)} and wait_event_type='Lock'`) === "1", `${name}:retire_waiting`);
    writer.process.stdin.end(`${enqueue};\n`);
    const writerResult = await writer.done;
    const retireResult = await retire.done;
    assert.notEqual(writerResult.code, 0, `${name}:writer unexpectedly enqueued through retirement`);
    assert.ok(/temporarily_unavailable|40001/.test(writerResult.stderr), `${name}:expected retryable conflict:${writerResult.stderr}`);
    assert.equal(retireResult.code, 0, `${name}:retire:${retireResult.stderr}`);
    assert.ok(!`${writerResult.stderr} ${retireResult.stderr}`.includes("deadlock detected"), `${name}:deadlock`);
    console.log(`GROUP_CONCURRENCY_OK ${name}`);
  } finally { writer.process.stdin.end(); retire.process.stdin.end(); writer.process.kill(); retire.process.kill(); }
}
try {
  // Refuse to run accidentally against the shared development or hosted DB.
  assert.equal(sql("select count(*) from atum_private.group_runtime_settings where creation_enabled"), "1");
  sql(`insert into auth.users(id,email,created_at,updated_at) values ${ids.map((u) => `(${quote(u)},${quote(`g1-concurrent-${u}@example.test`)},now(),now())`).join(",")};
    insert into atum.handles(user_id,handle,display_name) values ${ids.map((u, n) => `(${quote(u)},${quote(`gc-${u.slice(0, 18)}`)},'Concurrency ${n}')`).join(",")};
    insert into atum.contacts(owner_user_id,contact_user_id) values ${ids.slice(1).map((u) => `(${id(0)},${quote(u)})`).join(",")};
    insert into atum.account_memberships(user_id,status,email_verified) values (${id(0)},'active',true);`);
  originalMoonVersion = sql(`select coalesce(active_version_id::text,'') from atum.apps where id=${quote(moonApp)}`);
  sql(`insert into atum.app_versions(id,app_id,version,runtime_kind,runtime_base_url,protocol_version,
      manifest_digest,config_digest,status,conformance_status,conformance_evidence_digest)
    values(${quote(moonVersion)},${quote(moonApp)},${quote(moonVersionLabel)},'remote','https://moon.example',0,
      repeat('a',64),repeat('b',64),'approved','passed',repeat('c',64));
    update atum.apps set active_version_id=${quote(moonVersion)},status='active' where id=${quote(moonApp)};
    insert into atum.app_subjects(id,app_id,user_id,subject_token)
      values(${quote(moonSubject)},${quote(moonApp)},${id(0)},'ps_' || repeat('R',43));
    insert into atum.app_installations(id,app_id,user_id,subject_id,link_epoch)
      values(${quote(moonInstallation)},${quote(moonApp)},${id(0)},${quote(moonSubject)},1);
    insert into atum.app_account_links(id,app_id,installation_id,subject_id,established_app_version_id,
      external_account_ref,link_origin,authority_state,linked_at)
      values(${quote(moonLink)},${quote(moonApp)},${quote(moonInstallation)},${quote(moonSubject)},${quote(moonVersion)},
        repeat('r',43),'explicit','active',now());
    insert into atum.assistants(id,owner_user_id,display_name,avatar,is_default,lifecycle_revision)
      values(${quote(raceAssistant)},${id(0)},'RaceBot','R',false,1);
    update atum_private.group_runtime_settings set addressing_enabled=true;`);
  const ensureGroup = (actor, members) => `select atum.ensure_group_conversation(${id(actor)},null,array[${members.map(id).join(',')}]::uuid[],'{}','{}','ordinary',gen_random_uuid())`;
  const reusedCreate = await interleave({ name: 'same-roster-concurrent-create',
    held: ensureGroup(0, [1, 2]), contender: ensureGroup(1, [2, 0]), finish: 'select 1' });
  const created = JSON.parse(reusedCreate.first.stdout.split('\n').find(line => line.startsWith('{')));
  const opened = JSON.parse(reusedCreate.second.stdout.split('\n').find(line => line.startsWith('{')));
  rooms.push(created.conversation_id);
  assert.equal(opened.conversation_id, created.conversation_id);
  assert.equal(created.reused, false);
  assert.equal(opened.reused, true);
  assert.equal(sql(`select count(*) from atum.conversation_membership_events where conversation_id=${quote(created.conversation_id)}`), '1');
  const reuseRoom = quote(created.conversation_id);
  const changedRoster = await interleave({ name: 'membership-change-before-reuse',
    held: `select atum.lock_group_conversation(${reuseRoom}); ${add(0, reuseRoom, 3)}`,
    contender: ensureGroup(0, [1, 2]), finish: 'select 1' });
  const replacement = JSON.parse(sql(ensureGroup(0, [1, 2])));
  const afterWait = JSON.parse(changedRoster.second.stdout.split('\n').find(line => line.startsWith('{')));
  assert.equal(afterWait.reused, false);
  assert.notEqual(afterWait.conversation_id, created.conversation_id);
  assert.equal(replacement.conversation_id, afterWait.conversation_id);
  rooms.push(replacement.conversation_id);
  assert.notEqual(replacement.conversation_id, created.conversation_id);

  const room = createRoom([1, 2]);
  const blockedPairRoom = quote(sql(`select atum.ensure_direct_conversation(${id(2)},${id(3)})`));
  const admittedPairRoom = quote(sql(`select atum.ensure_direct_conversation(${id(2)},${id(4)})`));
  await interleave({ name: "block-before-admission",
    held: `select atum.set_conversation_block(${id(2)},${blockedPairRoom},true)`,
    contender: add(0, room, 3), finish: "select 1", expectedError: "group_admission_blocked" });
  assert.equal(sql(`select atum.is_active_conversation_member(${id(3)},${room})`), "f");
  await interleave({ name: "admission-before-block", held: add(0, room, 4),
    contender: `select atum.set_conversation_block(${id(2)},${admittedPairRoom},true)`, finish: "select 1" });
  assert.equal(sql(`select atum.is_active_conversation_member(${id(4)},${room})`), "t");
  assert.equal(sql(`select atum.is_blocked_between(${id(2)},${id(4)})`), "t");
  sql(send(4, room, "later block keeps room participation"));
  sql(`select atum.set_conversation_block(${id(2)},${admittedPairRoom},false)`);
  await interleave({ name: "remove-before-send", held: `select atum.lock_group_conversation(${room}); ${remove(0, room, 1)}`,
    contender: send(1, room, "must not publish"), finish: "select 1", expectedError: "forbidden" });
  assert.equal(sql(`select count(*) from atum.messages where conversation_id=${room} and content='must not publish'`), "0");
  await interleave({ name: "send-before-remove", held: `select atum.lock_group_conversation(${room}); ${send(2, room, "committed before removal")}`,
    contender: remove(0, room, 2), finish: "select 1" });
  assert.equal(sql(`select count(*) from atum.messages where conversation_id=${room} and content='committed before removal'`), "1");
  // Transfer wins the room lock; stale-owner writes must recheck authority.
  sql(`delete from atum.blocks where blocker_user_id=${id(2)} and blocked_user_id=${id(3)}; ${add(0, room, 1)}`);
  await interleave({ name: "transfer-before-admission", held: `select atum.lock_group_conversation(${room}); select atum.transfer_group_owner(${id(0)},${room},${id(1)},gen_random_uuid())`,
    contender: add(0, room, 3), finish: "select 1", expectedError: "forbidden" });
  assert.equal(sql(`select user_id from atum.conversation_participants where conversation_id=${room} and role='owner' and left_at is null`), ids[1]);
  const capped = createRoom(Array.from({ length: 30 }, (_, n) => n + 1));
  await interleave({ name: "concurrent-cap", held: `select atum.lock_group_conversation(${capped}); ${add(0, capped, 31)}`,
    contender: add(0, capped, 32), finish: "select 1", expectedError: "group_member_limit" });
  assert.equal(sql(`select count(*) from atum.conversation_participants where conversation_id=${capped} and left_at is null`), "32");
  // Account deletion waits behind an in-progress owner transfer, then sees the
  // committed owner and deterministically transfers again in the same room.
  const deletion = createRoom([1, 2]);
  await interleave({ name: "transfer-before-owner-deletion", held: `select atum.lock_group_conversation(${deletion}); select atum.transfer_group_owner(${id(0)},${deletion},${id(1)},gen_random_uuid())`,
    contender: `delete from auth.users where id=${id(1)}`, finish: "select 1" });
  assert.equal(sql(`select count(*) from atum.conversation_participants where conversation_id=${deletion} and left_at is null and role='owner'`), "1");
  const editDeletion = createRoom([5, 6]);
  const editMessage = JSON.parse(sql(send(5, editDeletion, 'before account deletion'))).message.id;
  await accountDeletionRace('actor-delete-before-edit', 5, editDeletion,
    `select atum.desktop_edit_message(${id(5)},${quote(editMessage)},'must not edit',1,gen_random_uuid(),repeat('a',64))`);
  const peerDeletion = createRoom([6, 7]);
  await accountDeletionRace('peer-delete-before-send', 7, peerDeletion, send(6, peerDeletion, 'must not send across deletion'));
  const historicalReportRoom = createRoom([8, 9]);
  const historicalReportMessage = JSON.parse(sql(send(8, historicalReportRoom, 'historical report evidence'))).message.id;
  sql(remove(0, historicalReportRoom, 8));
  await accountDeletionRace('historical-author-delete-before-report', 8, historicalReportRoom,
    `select atum.report_group_conversation(${id(9)},${historicalReportRoom},gen_random_uuid(),null,${quote(historicalReportMessage)},'spam',null)`);
  const reportRemovalRoom = createRoom([10, 11]);
  await interleave({ name: 'remove-before-report', held: remove(0, reportRemovalRoom, 10),
    contender: `select atum.report_group_conversation(${id(10)},${reportRemovalRoom},gen_random_uuid(),${id(11)},null,'spam',null)`,
    finish: 'select 1', expectedError: 'forbidden' });
  assert.equal(sql(`select count(*) from atum.reports where conversation_id=${reportRemovalRoom}`), '0');

  // G3 addressing locks the room before source/job rows.  Exercise both
  // directions of specialist removal and enqueue, then retain the terminal
  // row so a re-admission cannot revive the old invocation.
  // Earlier G1 account-deletion coverage consumes members 1, 5, 7 and 8;
  // member 3 remains a live contact for the G3 room fixture.
  const addressedRoom = createRoom([3]);
  sql(addMoon(0, addressedRoom));
  const removeWinsMessage = randomUUID();
  await interleave({ name: 'g3-specialist-remove-before-enqueue',
    held: `select atum.lock_group_conversation(${addressedRoom}); ${removeMoon(0, addressedRoom)}`,
    contender: enqueueMoon(0, addressedRoom, removeWinsMessage), finish: 'select 1', expectedError: 'specialist_not_addressable' });
  assert.equal(sql(`select count(*) from atum.messages where id=${quote(removeWinsMessage)}`), '0');
  sql(addMoon(0, addressedRoom));
  const enqueueWinsMessage = randomUUID();
  await interleave({ name: 'g3-enqueue-before-specialist-remove',
    held: `select atum.lock_group_conversation(${addressedRoom}); ${enqueueMoon(0, addressedRoom, enqueueWinsMessage)}`,
    contender: removeMoon(0, addressedRoom), finish: 'select 1' });
  assert.equal(sql(`select last_error_code from atum.addressed_turn_jobs where source_message_id=${quote(enqueueWinsMessage)}`), 'specialist_revoked');
  assert.equal(sql(`select status from atum.addressed_turn_jobs where source_message_id=${quote(enqueueWinsMessage)}`), 'dead_lettered');
  sql(addMoon(0, addressedRoom));

  // Claims skip a room held by another transaction instead of waiting behind
  // source work.  Once released, the same pending job is leaseable exactly once.
  const heldClaimMessage = randomUUID();
  sql(enqueueMoon(0, addressedRoom, heldClaimMessage));
  const claimHolder = session('g3-claim-held-room');
  try {
    claimHolder.process.stdin.write(`begin; select atum.lock_group_conversation(${addressedRoom}); select 'G3_CLAIM_ROOM_HELD';\n`);
    await until(() => claimHolder.output().includes('G3_CLAIM_ROOM_HELD'), 'g3-claim-held-room:holder');
    assert.equal(sql(`select count(*) from atum.claim_addressed_room_jobs(1,30)`), '0', 'held room is skipped by specialist cron');
    claimHolder.process.stdin.end('commit;\n');
    const released = await claimHolder.done;
    assert.equal(released.code, 0, `g3-claim-held-room:holder:${released.stderr}`);
  } finally { claimHolder.process.stdin.end(); claimHolder.process.kill(); }
  const heldClaim = claimRoomJob(heldClaimMessage);
  assert.ok(heldClaim.id && heldClaim.lease, 'released room has one specialist lease');
  sql(`select atum.fail_addressed_turn_job(${quote(heldClaim.id)},${quote(heldClaim.lease)},'test_cleanup',false)`);
  console.log('GROUP_CONCURRENCY_OK g3-claim-skips-held-room');

  // Completion must lose to the authoritative revoker.  The persisted output
  // is never inserted after a specialist departure, quote edit, or quote recall.
  const removalPersistMessage = randomUUID();
  sql(enqueueMoon(0, addressedRoom, removalPersistMessage));
  const removalPersist = claimRoomJob(removalPersistMessage);
  await revocationRace({ name: 'g3-specialist-remove-before-persist',
    held: removeMoon(0, addressedRoom),
    persist: `select atum.persist_addressed_turn_reply(${quote(removalPersist.id)},${quote(removalPersist.lease)},gen_random_uuid(),'must not publish')`,
    assertion: () => {
      assert.equal(sql(`select last_error_code from atum.addressed_turn_jobs where id=${quote(removalPersist.id)}`), 'specialist_revoked');
      assert.equal(sql(`select count(*) from atum.messages where conversation_id=${addressedRoom} and content='must not publish'`), '0');
    } });
  sql(addMoon(0, addressedRoom));
  const editQuote = JSON.parse(sql(send(0, addressedRoom, 'quote edit authority'))).message.id;
  const editPersistMessage = randomUUID();
  sql(enqueueMoon(0, addressedRoom, editPersistMessage, quote(JSON.stringify({ message_id: editQuote, source_version: 1 })) + '::jsonb'));
  const editPersist = claimRoomJob(editPersistMessage);
  await revocationRace({ name: 'g3-quote-edit-before-persist',
    held: `update atum.messages set content='quote changed',version=2 where id=${quote(editQuote)}`,
    persist: `select atum.persist_addressed_turn_reply(${quote(editPersist.id)},${quote(editPersist.lease)},gen_random_uuid(),'quote edit must not publish')`,
    assertion: () => {
      assert.equal(sql(`select last_error_code from atum.addressed_turn_jobs where id=${quote(editPersist.id)}`), 'quote_revoked');
      assert.equal(sql(`select count(*) from atum.messages where conversation_id=${addressedRoom} and content='quote edit must not publish'`), '0');
    } });
  const recallQuote = JSON.parse(sql(send(0, addressedRoom, 'quote recall authority'))).message.id;
  const recallPersistMessage = randomUUID();
  sql(enqueueMoon(0, addressedRoom, recallPersistMessage, quote(JSON.stringify({ message_id: recallQuote, source_version: 1 })) + '::jsonb'));
  const recallPersist = claimRoomJob(recallPersistMessage);
  await revocationRace({ name: 'g3-quote-recall-before-persist',
    held: `update atum.messages set recalled_at=clock_timestamp() where id=${quote(recallQuote)}`,
    persist: `select atum.persist_addressed_turn_reply(${quote(recallPersist.id)},${quote(recallPersist.lease)},gen_random_uuid(),'quote recall must not publish')`,
    assertion: () => {
      assert.equal(sql(`select last_error_code from atum.addressed_turn_jobs where id=${quote(recallPersist.id)}`), 'quote_revoked');
      assert.equal(sql(`select count(*) from atum.messages where conversation_id=${addressedRoom} and content='quote recall must not publish'`), '0');
    } });

  // Retirement takes the assistant row first.  A room-first enqueue must use
  // NOWAIT and return 40001, allowing the retirement to finish without a
  // lock-manager deadlock.
  const inversionRoom = createRoom([2]);
  const inversionSource = randomUUID();
  sql(enqueueAssistant(0, inversionRoom, inversionSource));
  await assistantInversionRace({ name: 'g3-assistant-retirement-room-inversion', room: inversionRoom,
    enqueue: enqueueAssistant(0, inversionRoom, randomUUID()), assistantId: raceAssistant });
  assert.equal(sql(`select status from atum.assistants where id=${quote(raceAssistant)}`), 'retired');
  const measured = JSON.parse(sql(`explain (analyze,buffers,format json) select user_id from atum.conversation_participants where conversation_id=${capped} and left_at is null`))[0];
  console.log(`GROUP_MEMBER_QUERY_MEASURED rows=${measured.Plan["Actual Rows"]} execution_ms=${measured["Execution Time"]} shared_hit_blocks=${measured.Plan["Shared Hit Blocks"]}`);
  console.log("GROUP_CONCURRENCY_COMPLETE scenarios=20");
} finally {
  sql(`update atum_private.group_runtime_settings set addressing_enabled=false;
    delete from atum.app_account_links where id=${quote(moonLink)};
    delete from atum.app_installations where id=${quote(moonInstallation)};
    delete from atum.app_subjects where id=${quote(moonSubject)};
    delete from atum.assistants where id=${quote(raceAssistant)};`);
  if (rooms.length) sql(`delete from atum.conversations where id in (${rooms.map(quote).join(",")})`);
  if (originalMoonVersion) {
    sql(`update atum.apps set active_version_id=${quote(originalMoonVersion)} where id=${quote(moonApp)};
      delete from atum.app_trust_events where app_version_id=${quote(moonVersion)};
      delete from atum.app_versions where id=${quote(moonVersion)};`);
  }
  sql(`update atum.account_memberships set status='deleted',deleted_at=clock_timestamp(),suspension_reason='test cleanup'
    where user_id in (${ids.map(quote).join(",")}) and status<>'deleted';`);
  sql(`delete from auth.users where id in (${ids.map(quote).join(",")})`);
}
