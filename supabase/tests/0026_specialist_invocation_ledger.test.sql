begin;

create extension if not exists pgtap with schema extensions;
select plan(56);

select ok(
  exists (
    select 1 from information_schema.columns
    where table_schema = 'atum' and table_name = 'specialist_turn_jobs'
      and column_name = 'invocation_app_version_id' and data_type = 'uuid'
  ),
  'canonical jobs carry an optional app-version invocation pin'
);
select ok(
  exists (
    select 1 from information_schema.columns
    where table_schema = 'atum' and table_name = 'specialist_turn_jobs'
      and column_name = 'retry_generation' and is_nullable = 'NO'
  ),
  'canonical jobs carry a non-null retry generation'
);
select ok(
  exists (
    select 1 from information_schema.columns
    where table_schema = 'atum' and table_name = 'specialist_turn_jobs'
      and column_name = 'supersedes_job_id' and data_type = 'uuid'
  ),
  'the canonical ledger reserves an explicit successor link'
);
select ok(
  exists (
    select 1 from information_schema.columns
    where table_schema = 'atum' and table_name = 'specialist_turn_jobs'
      and column_name = 'terminal_reply_id' and data_type = 'uuid'
  ),
  'canonical jobs carry one optional terminal reply receipt'
);
select ok(
  not exists (
    select 1 from information_schema.columns
    where table_schema = 'atum' and table_name = 'specialist_turn_jobs'
      and column_name in ('credential_id', 'deadline_at', 'subject_id', 'memory_context_id')
  ),
  'R2 does not fabricate credential, deadline, identity, or context authority'
);
select ok(to_regclass('atum.agent_turn_jobs') is null, 'retired agent job ledger remains absent');
select ok(to_regclass('atum.invocation_events') is null, 'R2 creates no second invocation event ledger');
select ok(
  exists (select 1 from pg_trigger where tgname = 'specialist_turn_jobs_guard_invocation' and not tgisinternal),
  'one invocation guard protects the canonical job ledger'
);
select ok(
  exists (select 1 from pg_indexes where schemaname = 'atum' and indexname = 'specialist_turn_jobs_terminal_reply_key'),
  'terminal reply receipts are unique when present'
);
select ok(
  exists (select 1 from pg_indexes where schemaname = 'atum' and indexname = 'specialist_turn_jobs_supersedes_idx'),
  'reserved successor lookups cannot require a full ledger scan'
);
select ok(
  exists (
    select 1 from pg_constraint
    where conrelid = 'atum.specialist_turn_jobs'::regclass
      and contype = 'u'
      and pg_get_constraintdef(oid) = 'UNIQUE (source_message_id)'
  ),
  'one-job-per-source-message remains load-bearing'
);
select ok(not has_table_privilege('authenticated', 'atum.specialist_turn_jobs', 'SELECT'), 'browser cannot inspect invocation pins');
select ok(not has_table_privilege('authenticated', 'atum.specialist_turn_jobs', 'UPDATE'), 'browser cannot mutate invocation pins');
select ok(not has_function_privilege('service_role', 'atum.enqueue_specialist_turn_dispatch()', 'EXECUTE'), 'enqueue remains trigger-only');
select ok(has_function_privilege('service_role', 'atum.retry_specialist_turn_job(uuid,text)', 'EXECUTE'), 'runtime retains retry execution');
select ok(not has_function_privilege('service_role', 'atum.persist_specialist_turn_reply_v1(uuid,uuid,uuid,text,jsonb)', 'EXECUTE'), 'owner-only core finalizer remains private');
select ok(has_function_privilege('service_role', 'atum.persist_specialist_turn_reply(uuid,uuid,uuid,text,jsonb,jsonb)', 'EXECUTE'), 'runtime retains the public fenced finalizer');
select ok(not has_function_privilege('service_role', 'atum.guard_specialist_turn_job_invocation()', 'EXECUTE'), 'runtime cannot call the invocation guard directly');
select is((select count(*)::integer from atum.app_versions), 0, 'migration fabricates no app versions');
select is(
  (select count(*)::integer from atum.apps where status = 'active' and active_version_id is null),
  5,
  'five active apps remain on the explicit unversioned compatibility bridge'
);

select set_config('test.r2_user_id', '26000000-0000-4000-8000-000000000001', true);
insert into auth.users (id, email, created_at, updated_at) values (
  current_setting('test.r2_user_id')::uuid,
  'atum-r2-ledger@example.test',
  now(),
  now()
);
-- Enroll these synthetic Atum users before specialist admission (no app link is created).
update auth.users set email_confirmed_at = now() where id in (current_setting('test.r2_user_id')::uuid);
select atum.ensure_account_membership(id, extensions.digest(id::text, 'sha256'), null, 1)
from auth.users where id in (current_setting('test.r2_user_id')::uuid);

-- Compatibility path: no version is invented and the public finalizer remains
-- byte-compatible apart from the new server-only receipt column.
select set_config('test.r2_bridge_conversation', '26000000-0000-4000-8000-000000000101', true);
insert into atum.conversations (id, user_id, specialist) values (
  current_setting('test.r2_bridge_conversation')::uuid,
  current_setting('test.r2_user_id')::uuid,
  'moon'
);
insert into atum.conversation_participants (
  conversation_id, participant_type, user_id, display_name
) values (
  current_setting('test.r2_bridge_conversation')::uuid,
  'user', current_setting('test.r2_user_id')::uuid, 'R2 User'
);
insert into atum.conversation_participants (
  conversation_id, participant_type, specialist, display_name
) values (
  current_setting('test.r2_bridge_conversation')::uuid,
  'specialist', 'moon', 'Moon'
);
select set_config('test.r2_bridge_message', '26000000-0000-4000-8000-000000000201', true);
insert into atum.messages (id, conversation_id, sender_type, sender_id, content) values (
  current_setting('test.r2_bridge_message')::uuid,
  current_setting('test.r2_bridge_conversation')::uuid,
  'user', current_setting('test.r2_user_id'), 'compatibility invocation'
);
select ok(
  (select invocation_app_version_id is null
     and retry_generation = 0
     and supersedes_job_id is null
     and terminal_reply_id is null
   from atum.specialist_turn_jobs
   where source_message_id = current_setting('test.r2_bridge_message')::uuid),
  'unversioned compatibility enqueue stays honestly unpinned'
);
select is(
  (select count(*)::integer from atum.claim_specialist_turn_job(
    current_setting('test.r2_bridge_message')::uuid, 'moon', 150
  )),
  1,
  'compatibility invocation still claims normally'
);
select set_config(
  'test.r2_bridge_job',
  (select id::text from atum.specialist_turn_jobs
   where source_message_id = current_setting('test.r2_bridge_message')::uuid),
  true
);
select set_config(
  'test.r2_bridge_lease',
  (select lease_token::text from atum.specialist_turn_jobs
   where id = current_setting('test.r2_bridge_job')::uuid),
  true
);
select set_config(
  'test.r2_bridge_result',
  atum.persist_specialist_turn_reply(
    current_setting('test.r2_bridge_job')::uuid,
    current_setting('test.r2_bridge_lease')::uuid,
    '26000000-0000-4000-8000-000000000301'::uuid,
    'Compatibility reply',
    null,
    '[{"kind":"artifact","resource_id":"bridge:1","type":"chart","title":"Bridge chart","status":"ready"}]'::jsonb
  )::text,
  true
);
select is(
  current_setting('test.r2_bridge_result')::jsonb ->> 'state',
  'completed',
  'compatibility reply still completes through the public finalizer'
);
select is(
  (select terminal_reply_id from atum.specialist_turn_jobs
   where id = current_setting('test.r2_bridge_job')::uuid),
  '26000000-0000-4000-8000-000000000301'::uuid,
  'compatibility completion records the exact terminal receipt'
);
select ok(
  not (select metadata ? 'invocation' from atum.messages
       where id = '26000000-0000-4000-8000-000000000301'::uuid),
  'compatibility reply does not claim version provenance'
);
select is(
  (select metadata #>> '{resource_refs,0,resource_id}' from atum.messages
   where id = '26000000-0000-4000-8000-000000000301'::uuid),
  'bridge:1',
  'resource references still commit through the unchanged public wrapper'
);
select is(
  atum.persist_specialist_turn_reply(
    current_setting('test.r2_bridge_job')::uuid,
    current_setting('test.r2_bridge_lease')::uuid,
    gen_random_uuid(), 'replay', null, '[]'::jsonb
  ),
  null,
  'completed lease replay remains fenced'
);
select throws_ok(
  format(
    'update atum.specialist_turn_jobs set terminal_reply_id = null where id = %L::uuid',
    current_setting('test.r2_bridge_job')
  ),
  '22023', 'terminal_reply_is_immutable', 'terminal reply receipt is write-once'
);

-- Versioned path: enqueue pins an approved conformant version and the core
-- finalizer stamps only immutable version provenance.
insert into atum.apps (id, slug, display_name, verification_tier)
values ('26000000-0000-4000-8000-000000000010', 'r2-probe', 'R2 Probe', 'unverified');
insert into atum.app_versions (
  id, app_id, version, runtime_kind, protocol_version, config_digest,
  status, conformance_status, conformance_evidence_digest
) values (
  '26000000-0000-4000-8000-000000000011',
  '26000000-0000-4000-8000-000000000010',
  '2.0.0', 'internal', 2, repeat('2', 64),
  'approved', 'passed', repeat('3', 64)
);
update atum.apps
set active_version_id = '26000000-0000-4000-8000-000000000011', status = 'active'
where id = '26000000-0000-4000-8000-000000000010';

select set_config('test.r2_versioned_conversation', '26000000-0000-4000-8000-000000000102', true);
insert into atum.conversations (id, user_id, specialist) values (
  current_setting('test.r2_versioned_conversation')::uuid,
  current_setting('test.r2_user_id')::uuid,
  'r2-probe'
);
insert into atum.conversation_participants (
  conversation_id, participant_type, user_id, display_name
) values (
  current_setting('test.r2_versioned_conversation')::uuid,
  'user', current_setting('test.r2_user_id')::uuid, 'R2 User'
);
insert into atum.conversation_participants (
  conversation_id, participant_type, specialist, display_name
) values (
  current_setting('test.r2_versioned_conversation')::uuid,
  'specialist', 'r2-probe', 'R2 Probe'
);
select set_config('test.r2_versioned_message', '26000000-0000-4000-8000-000000000202', true);
insert into atum.messages (id, conversation_id, sender_type, sender_id, content) values (
  current_setting('test.r2_versioned_message')::uuid,
  current_setting('test.r2_versioned_conversation')::uuid,
  'user', current_setting('test.r2_user_id'), 'versioned invocation'
);
select is(
  (select invocation_app_version_id from atum.specialist_turn_jobs
   where source_message_id = current_setting('test.r2_versioned_message')::uuid),
  '26000000-0000-4000-8000-000000000011'::uuid,
  'enqueue pins the exact approved conformant app version'
);
select is(
  (select retry_generation from atum.specialist_turn_jobs
   where source_message_id = current_setting('test.r2_versioned_message')::uuid),
  0,
  'new invocation starts at retry generation zero'
);
select throws_ok(
  format(
    'update atum.specialist_turn_jobs set invocation_app_version_id = null where source_message_id = %L::uuid',
    current_setting('test.r2_versioned_message')
  ),
  '22023', 'invocation_app_version_is_immutable', 'version pin cannot be cleared after enqueue'
);
select set_config(
  'test.r2_versioned_job',
  (select id::text from atum.specialist_turn_jobs
   where source_message_id = current_setting('test.r2_versioned_message')::uuid),
  true
);
select is(
  (select count(*)::integer from atum.claim_specialist_turn_job(
    current_setting('test.r2_versioned_message')::uuid, 'r2-probe', 150
  )),
  1,
  'version-pinned invocation still uses the canonical lease claim'
);
select set_config(
  'test.r2_versioned_lease',
  (select lease_token::text from atum.specialist_turn_jobs
   where id = current_setting('test.r2_versioned_job')::uuid),
  true
);
select set_config(
  'test.r2_versioned_result',
  atum.persist_specialist_turn_reply(
    current_setting('test.r2_versioned_job')::uuid,
    current_setting('test.r2_versioned_lease')::uuid,
    '26000000-0000-4000-8000-000000000302'::uuid,
    'Versioned reply', null,
    '[{"kind":"artifact","resource_id":"versioned:1","type":"chart","title":"Versioned chart","status":"ready"}]'::jsonb
  )::text,
  true
);
select is(
  current_setting('test.r2_versioned_result')::jsonb ->> 'state',
  'completed',
  'versioned reply completes through the same public finalizer'
);
select is(
  (select terminal_reply_id from atum.specialist_turn_jobs
   where id = current_setting('test.r2_versioned_job')::uuid),
  '26000000-0000-4000-8000-000000000302'::uuid,
  'versioned completion records the exact terminal receipt'
);
select is(
  (select metadata #>> '{invocation,app_version_id}' from atum.messages
   where id = '26000000-0000-4000-8000-000000000302'::uuid),
  '26000000-0000-4000-8000-000000000011',
  'reply provenance records the pinned version id'
);
select is(
  (select metadata #>> '{invocation,version}' from atum.messages
   where id = '26000000-0000-4000-8000-000000000302'::uuid),
  '2.0.0',
  'reply provenance records the immutable version label'
);
select is(
  (select metadata #>> '{invocation,protocol_version}' from atum.messages
   where id = '26000000-0000-4000-8000-000000000302'::uuid),
  '2',
  'reply provenance records the pinned protocol version'
);
select is(
  (select metadata #>> '{invocation,config_digest}' from atum.messages
   where id = '26000000-0000-4000-8000-000000000302'::uuid),
  repeat('2', 64),
  'reply provenance records the immutable config digest'
);
select is(
  (select metadata #>> '{resource_refs,0,resource_id}' from atum.messages
   where id = '26000000-0000-4000-8000-000000000302'::uuid),
  'versioned:1',
  'version provenance does not collide with resource references'
);
select throws_ok(
  format(
    'update atum.specialist_turn_jobs set terminal_reply_id = %L::uuid where id = %L::uuid',
    gen_random_uuid(), current_setting('test.r2_versioned_job')
  ),
  '22023', 'terminal_reply_is_immutable', 'terminal receipt cannot be replaced'
);
select throws_ok(
  format(
    'update atum.specialist_turn_jobs set supersedes_job_id = %L::uuid where id = %L::uuid',
    current_setting('test.r2_bridge_job'), current_setting('test.r2_versioned_job')
  ),
  '22023', 'invocation_predecessor_is_immutable', 'dormant successor link cannot be rewritten in place'
);

-- Direct service writes cannot attribute another app's version to a job.
set local role service_role;
select throws_ok(
  $$insert into atum.specialist_turn_jobs (
      id, source_message_id, conversation_id, user_id, app_id, specialist,
      invocation_app_version_id
    ) values (
      '26000000-0000-4000-8000-000000000401',
      '26000000-0000-4000-8000-000000000201',
      '26000000-0000-4000-8000-000000000101',
      '26000000-0000-4000-8000-000000000001',
      '00000000-0000-4000-8000-000000000002',
      'moon',
      '26000000-0000-4000-8000-000000000011'
    )$$,
  '22023', 'invalid_invocation_app_version', 'a job cannot pin another app version'
);
select throws_ok(
  $$insert into atum.specialist_turn_jobs (
      id, source_message_id, conversation_id, user_id, app_id, specialist,
      terminal_reply_id
    ) values (
      '26000000-0000-4000-8000-000000000402',
      '26000000-0000-4000-8000-000000000201',
      '26000000-0000-4000-8000-000000000101',
      '26000000-0000-4000-8000-000000000001',
      '00000000-0000-4000-8000-000000000002',
      'moon',
      '26000000-0000-4000-8000-000000000301'
    )$$,
  '22023', 'invalid_initial_invocation_state', 'new jobs cannot forge a terminal receipt'
);
reset role;

-- Retry stays on the same job row, retains its version pin, and advances only
-- the auditable generation.
select set_config('test.r2_retry_message', '26000000-0000-4000-8000-000000000203', true);
insert into atum.messages (id, conversation_id, sender_type, sender_id, content) values (
  current_setting('test.r2_retry_message')::uuid,
  current_setting('test.r2_versioned_conversation')::uuid,
  'user', current_setting('test.r2_user_id'), 'retry invocation'
);
select is(
  (select count(*)::integer from atum.claim_specialist_turn_job(
    current_setting('test.r2_retry_message')::uuid, 'r2-probe', 150
  )),
  1,
  'retry fixture claims normally'
);
select set_config(
  'test.r2_retry_job',
  (select id::text from atum.specialist_turn_jobs
   where source_message_id = current_setting('test.r2_retry_message')::uuid),
  true
);
select set_config(
  'test.r2_retry_lease',
  (select lease_token::text from atum.specialist_turn_jobs
   where id = current_setting('test.r2_retry_job')::uuid),
  true
);
select is(
  atum.fail_specialist_turn_job(
    current_setting('test.r2_retry_job')::uuid,
    current_setting('test.r2_retry_lease')::uuid,
    'r2_retry_probe', false
  ),
  true,
  'canonical failure path still terminalizes an attempt'
);
select is(
  atum.retry_specialist_turn_job(current_setting('test.r2_retry_message')::uuid, 'r2-probe'),
  true,
  'manual retry still resets the canonical job'
);
select ok(
  (select id = current_setting('test.r2_retry_job')::uuid
     and status = 'pending'
     and attempts = 0
     and retry_generation = 1
     and supersedes_job_id is null
     and invocation_app_version_id = '26000000-0000-4000-8000-000000000011'::uuid
   from atum.specialist_turn_jobs
   where source_message_id = current_setting('test.r2_retry_message')::uuid),
  'retry advances generation in place without changing the version pin'
);
select is(
  (select metadata #>> '{specialist_dispatch,retry_generation}' from atum.messages
   where id = current_setting('test.r2_retry_message')::uuid),
  '1',
  'source message exposes the retry generation'
);
select throws_ok(
  format(
    'update atum.specialist_turn_jobs set retry_generation = 0 where id = %L::uuid',
    current_setting('test.r2_retry_job')
  ),
  '22023', 'retry_generation_cannot_move_backward', 'retry generation is monotonic'
);

-- R1 kill switch still owns active job terminalization without mutating pins.
select set_config('test.r2_kill_pending', '26000000-0000-4000-8000-000000000204', true);
insert into atum.messages (id, conversation_id, sender_type, sender_id, content) values (
  current_setting('test.r2_kill_pending')::uuid,
  current_setting('test.r2_versioned_conversation')::uuid,
  'user', current_setting('test.r2_user_id'), 'pending kill switch'
);
select set_config('test.r2_kill_processing', '26000000-0000-4000-8000-000000000205', true);
insert into atum.messages (id, conversation_id, sender_type, sender_id, content) values (
  current_setting('test.r2_kill_processing')::uuid,
  current_setting('test.r2_versioned_conversation')::uuid,
  'user', current_setting('test.r2_user_id'), 'processing kill switch'
);
select is(
  (select count(*)::integer from atum.claim_specialist_turn_job(
    current_setting('test.r2_kill_processing')::uuid, 'r2-probe', 150
  )),
  1,
  'kill-switch fixture obtains a canonical lease'
);
update atum.apps
set status = 'disabled', disabled_reason = 'r2_kill_switch'
where id = '26000000-0000-4000-8000-000000000010';
select is(
  (select status from atum.specialist_turn_jobs
   where source_message_id = current_setting('test.r2_kill_pending')::uuid),
  'failed',
  'kill switch still terminalizes pinned pending work'
);
select ok(
  (select status = 'failed'
     and lease_token is null
     and lease_expires_at is null
     and last_error_code = 'app_disabled'
   from atum.specialist_turn_jobs
   where source_message_id = current_setting('test.r2_kill_processing')::uuid),
  'kill switch still fences pinned processing work'
);
select is(
  (select invocation_app_version_id from atum.specialist_turn_jobs
   where source_message_id = current_setting('test.r2_kill_processing')::uuid),
  '26000000-0000-4000-8000-000000000011'::uuid,
  'kill switch preserves immutable version provenance'
);
select is(
  (select metadata #>> '{specialist_dispatch,error_code}' from atum.messages
   where id = current_setting('test.r2_kill_processing')::uuid),
  'app_disabled',
  'kill switch still mirrors its stable error to the source message'
);
select is(
  atum.retry_specialist_turn_job(
    current_setting('test.r2_kill_processing')::uuid, 'r2-probe'
  ),
  false,
  'disabled app work cannot be resurrected through manual retry'
);

-- A versioned app whose selected version loses conformance must not fall back
-- into the legacy unpinned bridge. The enqueue fails closed instead.
update atum.app_versions
set conformance_status = 'failed', conformance_evidence_digest = repeat('4', 64)
where id = '26000000-0000-4000-8000-000000000011';
update atum.apps
set status = 'active'
where id = '26000000-0000-4000-8000-000000000010';
select throws_ok(
  format(
    'insert into atum.messages (id, conversation_id, sender_type, sender_id, content) values (%L::uuid, %L::uuid, %L, %L, %L)',
    '26000000-0000-4000-8000-000000000206',
    current_setting('test.r2_versioned_conversation'),
    'user', current_setting('test.r2_user_id'), 'degraded version must not dispatch'
  ),
  '55000', 'app_version_unavailable', 'invalid versioned state cannot downgrade into compatibility mode'
);

select * from finish();
rollback;
