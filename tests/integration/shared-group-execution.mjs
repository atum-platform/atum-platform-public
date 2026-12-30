// Disposable real-Postgres proof. No mock queue, reservation, or publisher.
import assert from "node:assert/strict";
import { execFileSync, spawn } from "node:child_process";
import { randomUUID, randomBytes, createHash } from "node:crypto";
import { registerWorkspaceProvider } from "../../apps/shell/test/e2e/register-provider.ts";
import { TurnSharedGroupRequestSchema } from "@atum/protocol";
// Dedicated disposable local or CI projects only. These scenarios mutate seeded
// fixture settings and run after the rollback/browser suites, before teardown.
const db =
  process.env.CI_DATABASE_URL ??
  "postgresql://postgres:postgres@127.0.0.1:58322/postgres";
const endpoint = new URL(db);
assert.ok(
  ["postgres:", "postgresql:"].includes(endpoint.protocol) &&
    endpoint.hostname === "127.0.0.1" &&
    ((["56322", "58322"].includes(endpoint.port) && endpoint.pathname === "/postgres") ||
      (process.env.ATUM_APP_REGISTRATION_SEAM === "1" && ["55322", "56322", "57322"].includes(endpoint.port) && /^\/atum_appreg_[a-f0-9]+$/.test(endpoint.pathname))) &&
    !endpoint.search &&
    !endpoint.hash,
  "shared product scenarios require the dedicated loopback disposable database",
);
const q = (v) => (v === null ? "null" : `'${String(v).replaceAll("'", "''")}'`);
const j = (v) => `${q(JSON.stringify(v))}::jsonb`;
function sql(text) {
  return execFileSync("psql", [db, "-XqAt", "-v", "ON_ERROR_STOP=1"], {
    input: text,
    encoding: "utf8",
    stdio: ["pipe", "pipe", "pipe"],
  }).trim();
}
function value(text) {
  return JSON.parse(sql(text));
}
function reject(text, reason) {
  try {
    sql(text);
    assert.fail(`expected ${reason}`);
  } catch (e) {
    assert.match(String(e.stderr ?? e.message), new RegExp(reason));
  }
}
function concurrent(text) {
  return new Promise((resolve, reject) => {
    const p = spawn("psql", [db, "-XqAt", "-v", "ON_ERROR_STOP=1"]);
    let out = "",
      err = "";
    p.stdout.on("data", (x) => (out += x));
    p.stderr.on("data", (x) => (err += x));
    p.on("close", (code) =>
      code ? reject(new Error(err)) : resolve(out.trim()),
    );
    p.stdin.end(text);
  });
}
let count = 0;
function pass(name) {
  count++;
  console.log(`SHARED_PRODUCT_OK ${name}`);
}
assert.equal(
  sql("select current_setting('server_version_num')::integer >= 170000"),
  "t",
);
assert.equal(
  sql(
    "select exists(select 1 from information_schema.columns where table_schema='atum' and table_name='conversations' and column_name='last_shared_order')",
  ),
  "t",
);
const owner = randomUUID(),
  sam = randomUUID(),
  outsider = randomUUID(),
  profile = randomUUID(),
  assistant = randomUUID();
const persona =
  "You are Harbor, an advisor who compares practical tradeoffs. When making a recommendation, name the benefit and one limitation. Your public sign-off is Steady steps.";
for (const [id, name] of [
  [owner, "Alex"],
  [sam, "Sam"],
  [outsider, "Other"],
])
  sql(
    `insert into auth.users(id,email,email_confirmed_at,created_at,updated_at) values(${q(id)},${q(id + "@example.test")},now(),now(),now()); insert into atum.handles(user_id,handle,display_name) values(${q(id)},${q("proof-" + id.slice(0, 8))},${q(name)}); insert into atum.account_memberships(user_id,status,email_verified) values(${q(id)},'active',true);`,
  );
sql(
  `insert into atum.contacts(owner_user_id,contact_user_id) values(${q(owner)},${q(sam)});
   update atum_private.account_membership_runtime_settings set data_access_enforced=false;
   update atum_private.beta_access_settings set enforced=false;
   update atum_private.group_runtime_settings set creation_enabled=true,addressing_enabled=true,shared_agents_enabled=true;
   update atum_private.proton_commercial_settings set spending_enabled=true;
   insert into atum_private.proton_wallets(user_id,balance_protons,funded) values(${q(owner)},100000,true);
   insert into atum_private.proton_trial_grants(user_id,amount_protons,subsidy_microcredits) values(${q(owner)},10000,1);
   select atum.set_owner_managed_dispatch_enabled(true,'disposable shared proof');`,
);
// Customer-funded shared work must not depend on retired free-model issuance.
assert.equal(sql("select to_regprocedure('atum.provision_owner_managed_grant(text)') is null"), "t");
sql(
  "update atum.execution_request_signing_keys set state='retired',retired_at=now() where state='active'",
);
assert.equal(sql("select count(*) from atum.execution_request_signing_keys where state='active'"), "0");
function pair(actor) {
  const code = randomBytes(32).toString("hex"),
    nonce = randomBytes(32).toString("hex"),
    credential = randomBytes(32).toString("hex");
  const paired = value(
    `select atum.register_shared_group_device(${q(actor)},decode(${q(nonce)},'hex'),decode(${q(credential)},'hex'),decode(${q(code)},'hex'),'Atum desktop','test-1')`,
  );
  sql(
    `select atum.record_device_heartbeat(decode(${q(credential)},'hex'),'test-boot','online','test-1',now(),null,array[${q(actor)}]::uuid[])`,
  );
  return { id: paired.installation_id, credential };
}
const device = pair(owner),
  otherDevice = pair(owner),
  foreignDevice = pair(sam);
const digest = createHash("sha256").update(persona).digest("hex");
sql(
  `insert into atum.assistants(id,owner_user_id,identity_id,display_name,is_default) values(${q(assistant)},${q(owner)},${q(profile)},'Harbor',false)`,
);
sql(
  `select atum.bind_shared_group_agent(${q(owner)},decode(${q(device.credential)},'hex'),${q(assistant)},${q(profile)},'binh-minh',${q(digest)},1)`,
);
// Reuse the explicit claim fixture; do not depend on another suite leaving
// connection_required disabled or on manually inserted incomplete links.
const app = "00000000-0000-4000-8000-000000000002";
registerWorkspaceProvider({ databaseUrl: db, ownerId: owner, appId: app,
  manifestDigest: "a".repeat(64), baseUrl: "http://127.0.0.1:29999",
  token: randomBytes(32).toString("base64url") });
sql(`update atum.apps set room_context_profile='atum.turn-room/2' where id=${q(app)}`);
assert.equal(value(`select atum.app_connection_state(${q(owner)},${q(app)})`).readiness, "ready");
const dm = sql(
  `select atum.ensure_specialist_conversation(${q(owner)},'moon','Moon')`,
);
assert.ok(dm);
assert.equal(
  sql(`select atum.ensure_specialist_conversation(${q(owner)},'moon','Moon')`),
  dm,
);
pass("legacy-specialist-conversation-upsert-still-idempotent");
const operation = randomUUID();
const create = `select atum.create_shared_group(${q(owner)},'Shared integration',array[${q(sam)}]::uuid[],array['moon'],array[${q(assistant)}]::uuid[],${q(operation)})`;
const room = value(create).conversation_id;
assert.equal(value(create).conversation_id, room);
const moonEpoch = Number(
  sql(
    `select membership_epoch from atum.conversation_participants where conversation_id=${q(room)} and specialist='moon'`,
  ),
);
const source = randomUUID();
sql(
  `select atum.desktop_send_message(${q(sam)},${q(room)},${q(randomUUID())},'I suggest the riverside room because it is quiet.','en',null,'{}',repeat('a',64))`,
);
function enqueue(
  text = "@Harbor compare Sam’s riverside suggestion with meeting online. Two sentences.",
  actor = owner,
  moon = false,
) {
  // Independent execution scenarios share a room/actor, not send/mention budgets.
  // The canonical rate-limit behavior is covered by the legacy rollback suite.
  sql(
    `delete from atum.rate_limits where bucket like ${q("%" + room + "%")} or bucket=${q("mention:" + actor)}`,
  );
  const id = randomUUID();
  const targets = [
    {
      target: { type: "assistant", id: assistant },
      revision: 1,
      start_offset: 0,
      end_offset: 7,
    },
  ];
  if (moon) {
    text =
      "@Harbor @Moon compare Sam’s riverside suggestion with meeting online. Two sentences.";
    targets.push({
      target: { type: "specialist", id: "moon" },
      revision: moonEpoch,
      start_offset: 8,
      end_offset: 13,
    });
  }
  sql(
    `select atum.desktop_enqueue_shared_group_message(${q(actor)},${q(room)},${q(id)},${q(text)},'en',${j({ contract: "atum.addressed-mentions/1", targets })},null,null)`,
  );
  return value(
    `select row_to_json(j) from atum.addressed_turn_jobs j where source_message_id=${q(id)} and target_type='assistant'`,
  );
}
const credential = (d) => `decode(${q(d.credential)},'hex')`;
const claim = (d = device, actor = owner) =>
  value(`select atum.claim_shared_group_job(${q(actor)},${credential(d)})`).job;
const pf = (job, d = device, actor = owner) =>
  `select atum.preflight_shared_group_job(${q(actor)},${credential(d)},${q(job.job_id)},${q(job.lease_token)})`;
const reserve = (job) =>
  `select atum.reserve_shared_group_model(${q(owner)},${credential(device)},${q(job.job_id)},${q(job.lease_token)},'binh-minh')`;
assert.equal(
  sql(
    `select array_to_string(scopes,',') from atum.device_credentials where credential_digest=${credential(device)}`,
  ),
  "shared_group,heartbeat",
);
reject(
  `select atum.resolve_device_installation(${credential(device)},'action:claim',array[${q(owner)}]::uuid[])`,
  "device_unauthorized",
);
pass("explicit-shared-device-has-no-action-scope");
const targets = value(
  `select atum.desktop_shared_group_mention_targets(${q(owner)},${q(room)})`,
).targets;
assert.ok(targets.some((t) => t.target.id === assistant));
assert.ok(
  !value(
    `select atum.desktop_room_mention_targets(${q(owner)},${q(room)})`,
  ).targets.some((t) => t.target.type === "assistant"),
);
assert.ok(
  !value(
    `select atum.desktop_shared_group_mention_targets(${q(sam)},${q(room)})`,
  ).targets.some((t) => t.target.type === "assistant"),
);
const directMention = j({
  contract: "atum.addressed-mentions/1",
  targets: [
    {
      target: { type: "assistant", id: assistant },
      revision: 1,
      start_offset: 0,
      end_offset: 7,
    },
  ],
});
reject(
  `select atum.desktop_enqueue_room_addressed_message(${q(owner)},${q(room)},${q(randomUUID())},'@Harbor hello','en',${directMention},null,null)`,
  "shared_client_required",
);
reject(
  `select atum.desktop_enqueue_shared_group_message(${q(sam)},${q(room)},${q(randomUUID())},'@Harbor hello','en',${directMention},null,null)`,
  "assistant_not_addressable",
);
pass("member-only-owned-targets-and-explicit-client-negotiation");
// A valid claimed lease can still be denied by its canonical history budget.
// Its denial must carry the URL room binding, and failure must be authoritative.
enqueue('@Harbor ' + 'Việt Nam 🌙 '.repeat(1000));
const deniedJob = claim();
assert.equal(deniedJob.request.state, 'denied');
assert.equal(deniedJob.request.conversation_id, room);
assert.equal(deniedJob.request.error, 'source_too_large');
const closeDenied = `select atum.fail_shared_group_job(${q(owner)},${credential(device)},${q(deniedJob.job_id)},${q(deniedJob.lease_token)},'shared_execution_denied')`;
sql(closeDenied);
sql(closeDenied); // terminal replay is safe
assert.equal(value(pf(deniedJob)).state, 'denied');
assert.equal(value(pf(deniedJob)).conversation_id, room);
assert.equal(sql(`select status from atum.addressed_turn_jobs where id=${q(deniedJob.job_id)}`), 'dead_lettered');
pass('denied-canonical-history-closes-once-with-room-bound-terminal-replay');
// Keep this oversized failure fixture out of the following ordinary conversation.
sql(`delete from atum.messages where id=(select source_message_id from atum.addressed_turn_jobs where id=${q(deniedJob.job_id)})`);
const first = enqueue(undefined, owner, true);
assert.equal(first.execution_venue, "owner_device");
assert.equal(first.context_policy, "shared_group");
assert.equal(first.execution_binding.persona_digest, digest);
assert.ok(!("persona" in first.execution_binding));
assert.equal(claim(otherDevice), null);
assert.equal(claim(foreignDevice, sam), null);
assert.equal(
  sql(`select count(*) from atum.claim_addressed_turn_jobs(${q(owner)},2,60)`),
  "0",
);
const job = claim();
assert.equal(job.job_id, first.id);
const ready = value(pf(job));
assert.equal(ready.state, "ready");
assert.ok(JSON.stringify(ready.context).includes("riverside"));
assert.deepEqual(value(pf(job)).context, ready.context);
const appJob = value(
  "select coalesce((select row_to_json(j) from atum.claim_addressed_room_jobs(1,150) j), 'null'::json)",
);
assert.ok(appJob, `shared app job was not claimable: ${sql(`select status || ':' || coalesce(last_error_code,'none') from atum.addressed_turn_jobs where source_message_id=${q(first.source_message_id)} and target_type='specialist'`)}`);
const appReady = value(
  `select atum.preflight_addressed_turn_job(${q(appJob.id)},${q(appJob.lease_token)})`,
);
assert.equal(appReady.context_policy, "shared_group");
assert.ok(
  appReady.history.messages.every((m) => m.speaker.id.startsWith("sp_")),
);
assert.ok(!JSON.stringify(appReady.history).includes(owner));
const appWire = TurnSharedGroupRequestSchema.parse({
  profile: "atum.turn-room/2",
  turn_id: appJob.id,
  conversation_id: room,
  subject: appReady.subject,
  invocation: { kind: appReady.invocation_kind, text: appReady.content },
  quote:
    appReady.quoted_content === null ? null : { text: appReady.quoted_content },
  context: {
    channel: "atum",
    client: "desktop",
    room: { policy: "shared_group", history: appReady.history },
    capabilities: { version: 1, enabled: [] },
  },
});
assert.deepEqual(appWire.context.room.history, appReady.history);
pass("real-shared-jobs-claim-separate-venues-with-canonical-history");
assert.equal(
  sql(
    `select atum.persist_addressed_turn_reply(${q(job.job_id)},${q(job.lease_token)},${q(randomUUID())},'unbilled spoof')`,
  ),
  "",
);
const reserved = value(reserve(job));
assert.ok(reserved.reservation_id);
assert.ok(reserved.claim_id);
assert.equal(value(reserve(job)).state, "reconciliation_pending");
assert.equal(
  sql(
    `select shared_job_id from atum.owner_managed_reservations where id=${q(reserved.reservation_id)}`,
  ),
  job.job_id,
);
// Exercise the EXISTING hosted completion ledger with synthetic usage. The
// desktop completion endpoint has no fields for usage or provider authority.
sql(
  `begin; select set_config('request.jwt.claim.sub',${q(owner)},true); select atum.consume_owner_managed_dispatch_claim(${q(reserved.claim_id)}); commit;`,
);
const attempt = value(
  `select atum.authorize_owner_managed_provider_call(${q(reserved.reservation_id)},${q(owner)},2048)`,
);
const usage = {
  provider_request_id: "fixture-" + randomUUID(),
  provider_model: attempt.provider_model,
  prompt_tokens: 100,
  prompt_cache_hit_tokens: 0,
  prompt_cache_miss_tokens: 100,
  completion_tokens: 20,
  reasoning_tokens: 0,
  total_tokens: 120,
  ...(attempt.provider === "openrouter" ? { provider_cost_usd: "0.0005" } : {}),
};
sql(
  `select atum.record_owner_managed_provider_usage(${q(attempt.attempt_id)},${j(usage)}); select atum.settle_owner_managed_provider_run(${q(reserved.reservation_id)})`,
);
const reply = randomUUID();
const complete = `select atum.complete_shared_group_job(${q(owner)},${credential(device)},${q(job.job_id)},${q(job.lease_token)},${q(reply)},'The riverside room supports focused conversation. Steady steps.')`;
assert.equal(value(complete).state, "completed");
assert.equal(value(complete).reply_id, reply);
assert.equal(sql(`select count(*) from atum_private.proton_spend_events where reservation_id=${q(reserved.reservation_id)} and user_id=${q(owner)} and charge_protons > 0`), "1");
assert.equal(sql(`select balance_protons + (select charge_protons from atum_private.proton_spend_events where reservation_id=${q(reserved.reservation_id)}) = 100000 from atum_private.proton_wallets where user_id=${q(owner)}`), "t");
assert.equal(sql(`select atum_private.proton_held(${q(owner)},null)`), "0");
assert.equal(
  sql(
    `select count(*) from atum.owner_managed_allowance_events where reservation_id=${q(reserved.reservation_id)} and event_type='settle'`,
  ),
  "1",
);
assert.equal(
  sql(
    `select count(*) from atum.addressed_turn_jobs where source_message_id=${q(reply)}`,
  ),
  "0",
);
pass("one-existing-financial-ledger-one-canonical-reply-no-auto-round");
const followSource = randomUUID();
sql(
  `select atum.desktop_enqueue_shared_group_message(${q(owner)},${q(room)},${q(followSource)},'Explain the benefit','en',null,${q(reply)},null)`,
);
const follow = claim();
assert.ok(follow);
assert.equal(
  sql(
    `select invocation_kind from atum.addressed_turn_jobs where id=${q(follow.job_id)}`,
  ),
  "reply",
);
assert.ok(
  value(pf(follow)).context.messages.some((m) => m.speaker.id === assistant),
);
const reportOp = randomUUID();
const report = `select atum.report_group_assistant(${q(sam)},${q(room)},${q(reportOp)},${q(assistant)},'other','Fixture report')`;
assert.equal(value(report).report_id, value(report).report_id);
pass("reply-to-member-agent-and-report-use-existing-ledgers");
const prior = value(pf(follow)).context.messages.find(
  (m) => m.speaker.id === sam,
);
assert.equal(
  JSON.parse(
    sql(
      `begin; update atum.messages set content='Edited',version=version+1 where id=${q(prior.id)}; ${pf(follow)}; rollback;`,
    ),
  ).error,
  "context_changed",
);
sql(
  `select atum.mutate_shared_group_agent(${q(owner)},${q(room)},${q(assistant)},${q(randomUUID())},false)`,
);
assert.notEqual(value(pf(follow)).state, "ready");
reject(
  `select atum.desktop_enqueue_shared_group_message(${q(owner)},${q(room)},${q(randomUUID())},'Follow up','en',null,${q(reply)},null)`,
  "assistant_not_addressable",
);
assert.equal(
  sql(`select context_mode from atum.conversations where id=${q(room)}`),
  "shared_group",
);
reject(
  `update atum.conversations set context_mode='private_advisory' where id=${q(room)}`,
  "conversation_mode_immutable",
);
pass("history-edits-roster-revocation-and-immutable-audience-fenced");
for (const signature of [
  "atum.claim_shared_group_job(uuid,bytea)",
  "atum.desktop_enqueue_shared_group_message(uuid,uuid,uuid,text,text,jsonb,uuid,jsonb)",
  "atum.report_group_assistant(uuid,uuid,uuid,uuid,atum.report_reason,text)",
]) {
  assert.equal(
    sql(
      `select has_function_privilege('authenticated',${q(signature)},'execute')`,
    ),
    "f",
  );
  assert.equal(
    sql(
      `select has_function_privilege('service_role',${q(signature)},'execute')`,
    ),
    "t",
  );
}
pass("new-service-authority-is-not-public-rpc");

// Existing reservation recovery handles pre-dispatch crashes and orphaned work.
sql(
  `select atum.mutate_shared_group_agent(${q(owner)},${q(room)},${q(assistant)},${q(randomUUID())},true)`,
);
enqueue();
const recoverJob = claim();
const recoverReservation = value(reserve(recoverJob));
assert.equal(
  value(
    `select atum.recover_shared_group_reservation(${q(owner)},${q(recoverReservation.reservation_id)})`,
  ).state,
  "in_progress",
);
// Expire both the lease and the retry clock; first-attempt ordering can put
// next_attempt_at ahead of a fast local scenario. Do not rely on wall-clock speed.
sql(
  `update atum.addressed_turn_jobs set lease_expires_at=clock_timestamp()-interval '1 second', next_attempt_at=clock_timestamp()-interval '1 second' where id=${q(recoverJob.job_id)}`,
);
const recovered = value(
  `select atum.recover_shared_group_reservations(${q(owner)})`,
);
assert.ok(
  recovered.outcomes.some(
    (x) => x.reservation_id === recoverReservation.reservation_id,
  ),
);
assert.equal(
  sql(
    `select status from atum.owner_managed_reservations where id=${q(recoverReservation.reservation_id)}`,
  ),
  "revoked",
);
reject(
  `select atum.recover_shared_group_reservation(${q(sam)},${q(recoverReservation.reservation_id)})`,
  "shared_execution_denied",
);
assert.equal(sql(pf(recoverJob)), ''); // expired lease is not a deleted job
reject(`select atum.fail_shared_group_job(${q(owner)},${credential(device)},${q(recoverJob.job_id)},${q(recoverJob.lease_token)},'runtime_failed')`, 'shared_lease_unavailable');
const recoveredClaim = claim();
assert.equal(value(reserve(recoveredClaim)).state, "reconciliation_pending");
sql(
  `select atum.fail_addressed_turn_job(${q(recoveredClaim.job_id)},${q(recoveredClaim.lease_token)},'runtime_failed',false)`,
);
enqueue();
const orphan = claim();
const orphanReservation = value(reserve(orphan));
sql(
  `begin; select set_config('request.jwt.claim.sub',${q(owner)},true); select atum.consume_owner_managed_dispatch_claim(${q(orphanReservation.claim_id)}); commit;`,
);
value(
  `select atum.authorize_owner_managed_provider_call(${q(orphanReservation.reservation_id)},${q(owner)},2048)`,
);
sql(
  `delete from atum.messages where id=(select source_message_id from atum.addressed_turn_jobs where id=${q(orphan.job_id)}); update atum.owner_managed_reservations set expires_at=clock_timestamp()-interval '1 second' where id=${q(orphanReservation.reservation_id)}`,
);
assert.equal(value(pf(orphan)).state, 'gone'); // cascade deletion can release local reply bytes
const orphans = value(
  `select atum.recover_shared_group_reservations(${q(owner)})`,
);
assert.ok(
  orphans.outcomes.some(
    (x) => x.reservation_id === orphanReservation.reservation_id,
  ),
);
assert.equal(
  sql(
    `select status from atum.owner_managed_reservations where id=${q(orphanReservation.reservation_id)}`,
  ),
  "reconciliation_pending",
);
pass("pre-dispatch-release-and-cascade-orphan-reconciliation-without-resend");
console.log(
  `SHARED_PRODUCT_COMPLETE ${count} checks; synthetic provider evidence only`,
);
