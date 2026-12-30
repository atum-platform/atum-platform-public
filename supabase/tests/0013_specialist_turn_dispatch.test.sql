begin;

create extension if not exists pgtap with schema extensions;
select plan(36);

select ok(to_regclass('atum.specialist_turn_jobs') is not null, 'durable specialist turn job table exists');
select ok((select relrowsecurity from pg_class where oid = 'atum.specialist_turn_jobs'::regclass), 'job table has RLS enabled');
select ok(not has_table_privilege('authenticated', 'atum.specialist_turn_jobs', 'SELECT'), 'browser cannot read dispatch internals');
select ok(not has_table_privilege('authenticated', 'atum.specialist_turn_jobs', 'INSERT'), 'browser cannot forge jobs');
select ok(not has_table_privilege('authenticated', 'atum.specialist_turn_jobs', 'UPDATE'), 'browser cannot claim or complete jobs');
select ok(not has_function_privilege('authenticated', 'atum.claim_specialist_turn_jobs(integer,integer)', 'EXECUTE'), 'browser cannot run the reconciler claim');
select ok(not has_function_privilege('authenticated', 'atum.claim_specialist_turn_job(uuid,text,integer)', 'EXECUTE'), 'browser cannot claim a specific job');
select ok(not has_function_privilege('authenticated', 'atum.retry_specialist_turn_job(uuid,text)', 'EXECUTE'), 'browser cannot reset failed jobs directly');
select ok(exists(select 1 from pg_trigger where tgname = 'messages_prepare_specialist_turn_dispatch' and not tgisinternal), 'message insert prepares dispatch metadata');
select ok(exists(select 1 from pg_trigger where tgname = 'messages_enqueue_specialist_turn_dispatch' and not tgisinternal), 'message insert atomically enqueues a job');
select ok(not has_function_privilege('authenticated', 'atum.invoke_specialist_turn_reconciler()', 'EXECUTE'), 'browser cannot invoke the scheduler bridge');
select ok(exists(select 1 from cron.job where jobname = 'atum-specialist-turns'), 'one-minute durable reconciler is scheduled beside the queue');

select set_config('test.dispatch_user_id', gen_random_uuid()::text, true);
insert into auth.users (id, email, created_at, updated_at) values (
  current_setting('test.dispatch_user_id')::uuid,
  'atum-dispatch-test@example.test',
  now(),
  now()
);
-- Enroll these synthetic Atum users before specialist admission (no app link is created).
update auth.users set email_confirmed_at = now() where id in (current_setting('test.dispatch_user_id')::uuid);
select atum.ensure_account_membership(id, extensions.digest(id::text, 'sha256'), null, 1)
from auth.users where id in (current_setting('test.dispatch_user_id')::uuid);
select set_config('test.dispatch_conversation_id', gen_random_uuid()::text, true);
select set_config('test.dispatch_message_id', gen_random_uuid()::text, true);

insert into atum.conversations (id, user_id, specialist) values (
  current_setting('test.dispatch_conversation_id')::uuid,
  current_setting('test.dispatch_user_id')::uuid,
  'moon'
);
insert into atum.conversation_participants (conversation_id, participant_type, user_id, display_name) values (
  current_setting('test.dispatch_conversation_id')::uuid, 'user', current_setting('test.dispatch_user_id')::uuid, 'Alice'
);
insert into atum.conversation_participants (conversation_id, participant_type, specialist, display_name) values (
  current_setting('test.dispatch_conversation_id')::uuid, 'specialist', 'moon', 'Moon'
);
insert into atum.messages (id, conversation_id, sender_type, sender_id, content) values (
  current_setting('test.dispatch_message_id')::uuid,
  current_setting('test.dispatch_conversation_id')::uuid,
  'user', current_setting('test.dispatch_user_id'), 'Please read my chart.'
);

select is(
  (select metadata #>> '{specialist_dispatch,state}' from atum.messages where id = current_setting('test.dispatch_message_id')::uuid),
  'pending',
  'source message exposes durable pending state'
);
select is(
  (select specialist from atum.specialist_turn_jobs where source_message_id = current_setting('test.dispatch_message_id')::uuid),
  'moon',
  'direct specialist message creates exactly one Moon job'
);
select is(
  (select count(*)::integer from atum.claim_specialist_turn_job(current_setting('test.dispatch_message_id')::uuid, 'moon', 150)),
  1,
  'first worker claims the pending job'
);
select is(
  (select count(*)::integer from atum.claim_specialist_turn_job(current_setting('test.dispatch_message_id')::uuid, 'moon', 150)),
  0,
  'a concurrent worker cannot claim the same active lease'
);
select is(
  (select metadata #>> '{specialist_dispatch,state}' from atum.messages where id = current_setting('test.dispatch_message_id')::uuid),
  'processing',
  'claim state is visible on the source message'
);
select set_config('test.dispatch_job_id', (select id::text from atum.specialist_turn_jobs where source_message_id = current_setting('test.dispatch_message_id')::uuid), true);
select set_config('test.dispatch_lease_token', (select lease_token::text from atum.specialist_turn_jobs where id = current_setting('test.dispatch_job_id')::uuid), true);
select is(
  atum.complete_specialist_turn_job(current_setting('test.dispatch_job_id')::uuid, gen_random_uuid()),
  false,
  'wrong fencing token cannot complete the job'
);
select is(
  atum.persist_specialist_turn_reply(
    current_setting('test.dispatch_job_id')::uuid,
    gen_random_uuid(),
    gen_random_uuid(),
    'Moon answer'
  ),
  null,
  'wrong fencing token cannot persist a reply'
);
select is(
  (select count(*)::integer from atum.messages where metadata ->> 'turn_id' = current_setting('test.dispatch_message_id')),
  0,
  'stale worker creates no visible side effect'
);
select set_config(
  'test.dispatch_reply_id',
  atum.persist_specialist_turn_reply(
    current_setting('test.dispatch_job_id')::uuid,
    current_setting('test.dispatch_lease_token')::uuid,
    gen_random_uuid(),
    'Moon answer'
  ) ->> 'reply_id',
  true
);
select ok(
  current_setting('test.dispatch_reply_id')::uuid is not null,
  'current fencing token persists the canonical reply and completes the job'
);
select is(
  (select count(*)::integer from atum.messages where metadata ->> 'turn_id' = current_setting('test.dispatch_message_id')),
  1,
  'exactly one canonical specialist reply exists'
);
select is(
  (select reply_to_message_id from atum.messages where id = current_setting('test.dispatch_reply_id')::uuid),
  current_setting('test.dispatch_message_id')::uuid,
  'canonical specialist reply points to its source message'
);
select is(
  (select metadata #>> '{specialist_dispatch,state}' from atum.messages where id = current_setting('test.dispatch_message_id')::uuid),
  'completed',
  'completion state is atomically reflected on the source message'
);
select is(
  (select count(*)::integer from atum.specialist_turn_jobs where source_message_id = current_setting('test.dispatch_message_id')::uuid),
  1,
  'source message idempotency prevents duplicate job rows'
);
select is(
  atum.persist_specialist_turn_reply(
    current_setting('test.dispatch_job_id')::uuid,
    current_setting('test.dispatch_lease_token')::uuid,
    gen_random_uuid(),
    'Moon answer'
  ),
  null,
  'completed lease cannot be replayed as a second side effect'
);
select is(
  (select count(*)::integer from atum.messages where metadata ->> 'turn_id' = current_setting('test.dispatch_message_id')),
  1,
  'replayed persistence attempt still leaves one specialist reply'
);

select set_config('test.cancelled_message_id', gen_random_uuid()::text, true);
insert into atum.messages (id, conversation_id, sender_type, sender_id, content) values (
  current_setting('test.cancelled_message_id')::uuid,
  current_setting('test.dispatch_conversation_id')::uuid,
  'user', current_setting('test.dispatch_user_id'), 'Recall this while Moon is working.'
);
select is(
  (select count(*)::integer from atum.claim_specialist_turn_job(current_setting('test.cancelled_message_id')::uuid, 'moon', 150)),
  1,
  'worker claims the turn before its source is recalled'
);
select set_config('test.cancelled_job_id', (select id::text from atum.specialist_turn_jobs where source_message_id = current_setting('test.cancelled_message_id')::uuid), true);
select set_config('test.cancelled_lease_token', (select lease_token::text from atum.specialist_turn_jobs where id = current_setting('test.cancelled_job_id')::uuid), true);
update atum.messages set recalled_at = now() where id = current_setting('test.cancelled_message_id')::uuid;
select set_config(
  'test.cancelled_outcome',
  atum.persist_specialist_turn_reply(
    current_setting('test.cancelled_job_id')::uuid,
    current_setting('test.cancelled_lease_token')::uuid,
    gen_random_uuid(),
    'This reply must not become visible.'
  )::text,
  true
);
select is(
  current_setting('test.cancelled_outcome')::jsonb ->> 'state',
  'cancelled',
  'final persistence rechecks mutable source and membership state'
);
select is(
  (select count(*)::integer from atum.messages where metadata ->> 'turn_id' = current_setting('test.cancelled_message_id')),
  0,
  'a recalled turn creates no specialist reply'
);
select is(
  (select status::text from atum.specialist_turn_jobs where id = current_setting('test.cancelled_job_id')::uuid),
  'failed',
  'a recalled in-flight turn becomes a final failure'
);
select is(
  (select last_error_code from atum.specialist_turn_jobs where id = current_setting('test.cancelled_job_id')::uuid),
  'turn_cancelled',
  'the cancelled job records a stable terminal error code'
);
select is(
  (select metadata #>> '{specialist_dispatch,error_code}' from atum.messages where id = current_setting('test.cancelled_message_id')::uuid),
  'turn_cancelled',
  'the source message exposes the cancellation state to the shell'
);

select set_config('test.exhausted_message_id', gen_random_uuid()::text, true);
insert into atum.messages (id, conversation_id, sender_type, sender_id, content) values (
  current_setting('test.exhausted_message_id')::uuid,
  current_setting('test.dispatch_conversation_id')::uuid,
  'user', current_setting('test.dispatch_user_id'), 'This worker will disappear.'
);
update atum.specialist_turn_jobs
set status = 'processing', attempts = max_attempts, lease_token = gen_random_uuid(),
    lease_expires_at = now() - interval '1 second'
where source_message_id = current_setting('test.exhausted_message_id')::uuid;
select is(
  (select count(*)::integer from atum.claim_specialist_turn_jobs(3, 150)),
  0,
  'an expired final lease is reaped instead of receiving a fourth attempt'
);
select is(
  (select status from atum.specialist_turn_jobs where source_message_id = current_setting('test.exhausted_message_id')::uuid),
  'failed',
  'exhausted lease becomes a final failed job'
);
select is(
  (select metadata #>> '{specialist_dispatch,state}' from atum.messages where id = current_setting('test.exhausted_message_id')::uuid),
  'failed',
  'exhausted lease failure becomes visible on the source message'
);

select * from finish();
rollback;
