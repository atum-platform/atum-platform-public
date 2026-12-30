begin;

create extension if not exists pgtap with schema extensions;
select plan(18);

select ok(
  not has_function_privilege(
    'authenticated',
    'atum.persist_specialist_turn_reply(uuid,uuid,uuid,text,jsonb,jsonb)',
    'EXECUTE'
  ),
  'browser clients cannot persist specialist resource references'
);
select ok(
  not has_function_privilege(
    'service_role',
    'atum.persist_specialist_turn_reply_v1(uuid,uuid,uuid,text,jsonb)',
    'EXECUTE'
  ),
  'the previous finalizer is an owner-only implementation detail'
);

select set_config('test.resource_user', gen_random_uuid()::text, true);
insert into auth.users (id, email, created_at, updated_at) values (
  current_setting('test.resource_user')::uuid,
  'resource-reference-owner@example.test',
  now(),
  now()
);
-- Enroll these synthetic Atum users before specialist admission (no app link is created).
update auth.users set email_confirmed_at = now() where id = current_setting('test.resource_user')::uuid;
select atum.ensure_account_membership(id, extensions.digest(id::text, 'sha256'), null, 1)
from auth.users where id = current_setting('test.resource_user')::uuid;
select set_config(
  'test.resource_conversation',
  atum.ensure_specialist_conversation(
    current_setting('test.resource_user')::uuid,
    'moon',
    'Moon'
  )::text,
  true
);
select set_config('test.resource_turn', gen_random_uuid()::text, true);
insert into atum.messages (id, conversation_id, sender_type, sender_id, content) values (
  current_setting('test.resource_turn')::uuid,
  current_setting('test.resource_conversation')::uuid,
  'user',
  current_setting('test.resource_user'),
  'Open the reading you just created.'
);
select is(
  (select count(*)::integer from atum.claim_specialist_turn_job(
    current_setting('test.resource_turn')::uuid,
    'moon',
    150
  )),
  1,
  'the resource-producing Turn is claimed'
);
select set_config(
  'test.resource_job',
  (select id::text from atum.specialist_turn_jobs where source_message_id = current_setting('test.resource_turn')::uuid),
  true
);
select set_config(
  'test.resource_lease',
  (select lease_token::text from atum.specialist_turn_jobs where id = current_setting('test.resource_job')::uuid),
  true
);

select throws_ok(
  $$select atum.persist_specialist_turn_reply(
    current_setting('test.resource_job')::uuid,
    current_setting('test.resource_lease')::uuid,
    gen_random_uuid(), 'Moon answer', null, '{}'::jsonb
  )$$,
  '22023',
  'invalid_resource_refs',
  'resource references must be an array'
);
select throws_ok(
  $$select atum.persist_specialist_turn_reply(
    current_setting('test.resource_job')::uuid,
    current_setting('test.resource_lease')::uuid,
    gen_random_uuid(), 'Moon answer', null,
    (select jsonb_agg(jsonb_build_object(
      'kind', 'artifact', 'resource_id', 'reading-' || value,
      'type', 'reading', 'title', 'Reading', 'status', 'ready'
    )) from generate_series(1, 17) value)
  )$$,
  '22023',
  'too_many_resource_refs',
  'a reply cannot retain more than sixteen resources'
);
select throws_ok(
  $$select atum.persist_specialist_turn_reply(
    current_setting('test.resource_job')::uuid,
    current_setting('test.resource_lease')::uuid,
    gen_random_uuid(), 'Moon answer', null,
    jsonb_build_array(jsonb_build_object(
      'kind', 'artifact', 'resource_id', 'reading-1', 'type', 'reading',
      'title', 'Natal chart', 'status', 'ready',
      'url', 'https://moon.example/atum/embed/reading/signed-token'
    ))
  )$$,
  '22023',
  'invalid_resource_ref',
  'signed and public URLs cannot enter durable message metadata'
);
select throws_ok(
  $$select atum.persist_specialist_turn_reply(
    current_setting('test.resource_job')::uuid,
    current_setting('test.resource_lease')::uuid,
    gen_random_uuid(), 'Moon answer', null,
    jsonb_build_array(jsonb_build_object(
      'kind', 'artifact', 'resource_id', 'reading-1', 'type', null,
      'title', 'Natal chart', 'status', 'ready'
    ))
  )$$,
  '22023',
  'invalid_resource_ref',
  'resource reference fields cannot be JSON null'
);
select throws_ok(
  $$select atum.persist_specialist_turn_reply(
    current_setting('test.resource_job')::uuid,
    current_setting('test.resource_lease')::uuid,
    gen_random_uuid(), 'Moon answer', null,
    jsonb_build_array(jsonb_build_object(
      'kind', 'artifact', 'resource_id', 'reading-1', 'type', 'reading',
      'title', 42, 'status', 'ready'
    ))
  )$$,
  '22023',
  'invalid_resource_ref',
  'resource reference fields must keep their string JSON types'
);
select throws_ok(
  $$select atum.persist_specialist_turn_reply(
    current_setting('test.resource_job')::uuid,
    current_setting('test.resource_lease')::uuid,
    gen_random_uuid(), 'Moon answer', null,
    jsonb_build_array(
      jsonb_build_object('kind', 'artifact', 'resource_id', 'reading-1', 'type', 'reading', 'title', 'Natal chart', 'status', 'ready'),
      jsonb_build_object('kind', 'artifact', 'resource_id', 'reading-1', 'type', 'reading', 'title', 'Natal chart', 'status', 'ready')
    )
  )$$,
  '22023',
  'duplicate_resource_ref',
  'one reply cannot contain duplicate resource ids'
);
select is(
  (select status from atum.specialist_turn_jobs where id = current_setting('test.resource_job')::uuid),
  'processing',
  'rejected metadata leaves the fenced job available to its current worker'
);

select set_config(
  'test.resource_result',
  atum.persist_specialist_turn_reply(
    current_setting('test.resource_job')::uuid,
    current_setting('test.resource_lease')::uuid,
    gen_random_uuid(),
    'Your chart is ready.',
    null,
    jsonb_build_array(jsonb_build_object(
      'kind', 'artifact',
      'resource_id', 'reading-1',
      'type', 'reading',
      'title', 'Natal chart',
      'status', 'ready'
    ))
  )::text,
  true
);
select is(
  current_setting('test.resource_result')::jsonb ->> 'state',
  'completed',
  'valid resource references persist with the terminal reply'
);
select is(
  (
    select metadata -> 'resource_refs'
    from atum.messages
    where id = (current_setting('test.resource_result')::jsonb ->> 'reply_id')::uuid
  ),
  jsonb_build_array(jsonb_build_object(
    'kind', 'artifact',
    'resource_id', 'reading-1',
    'type', 'reading',
    'title', 'Natal chart',
    'status', 'ready'
  )),
  'the canonical Realtime message carries the exact resource reference'
);
select ok(
  (
    select metadata::text
    from atum.messages
    where id = (current_setting('test.resource_result')::jsonb ->> 'reply_id')::uuid
  ) not like '%http%',
  'durable reply metadata contains no resource URL'
);
select is(
  (
    select count(*)::integer from atum.messages
    where metadata ->> 'turn_id' = current_setting('test.resource_turn')
  ),
  1,
  'the Turn has one canonical specialist reply'
);
select is(
  atum.persist_specialist_turn_reply(
    current_setting('test.resource_job')::uuid,
    current_setting('test.resource_lease')::uuid,
    gen_random_uuid(),
    'Duplicate answer',
    null,
    '[]'::jsonb
  ),
  null,
  'a completed lease cannot be replayed with different references'
);
select is(
  (
    select count(*)::integer from atum.messages
    where metadata ->> 'turn_id' = current_setting('test.resource_turn')
  ),
  1,
  'a replay still leaves one canonical specialist reply'
);
select is(
  (
    select metadata #>> '{resource_refs,0,resource_id}'
    from atum.messages
    where id = (current_setting('test.resource_result')::jsonb ->> 'reply_id')::uuid
  ),
  'reading-1',
  'the canonical exact reference remains stable after replay'
);
select is(
  (
    select metadata #>> '{resource_refs,0,status}'
    from atum.messages
    where id = (current_setting('test.resource_result')::jsonb ->> 'reply_id')::uuid
  ),
  'ready',
  'the persisted reference retains its terminal status'
);

select * from finish();
rollback;
