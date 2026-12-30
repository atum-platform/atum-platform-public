begin;

create extension if not exists pgtap with schema extensions;
select plan(8);

select ok(
  not has_function_privilege(
    'authenticated',
    'atum.persist_specialist_turn_reply(uuid,uuid,uuid,text,jsonb,jsonb)',
    'EXECUTE'
  ),
  'browser clients cannot persist presentation intent'
);

select set_config('test.presentation_user', gen_random_uuid()::text, true);
insert into auth.users (id, email, created_at, updated_at) values (
  current_setting('test.presentation_user')::uuid,
  'presentation-intent-owner@example.test',
  now(),
  now()
);
-- Enroll these synthetic Atum users before specialist admission (no app link is created).
update auth.users set email_confirmed_at = now() where id = current_setting('test.presentation_user')::uuid;
select atum.ensure_account_membership(id, extensions.digest(id::text, 'sha256'), null, 1)
from auth.users where id = current_setting('test.presentation_user')::uuid;
select set_config(
  'test.presentation_conversation',
  atum.ensure_specialist_conversation(
    current_setting('test.presentation_user')::uuid,
    'moon',
    'Moon'
  )::text,
  true
);
select set_config('test.presentation_turn', gen_random_uuid()::text, true);
insert into atum.messages (id, conversation_id, sender_type, sender_id, content) values (
  current_setting('test.presentation_turn')::uuid,
  current_setting('test.presentation_conversation')::uuid,
  'user',
  current_setting('test.presentation_user'),
  'Prepare the resource for this Turn.'
);
select is(
  (select count(*)::integer from atum.claim_specialist_turn_job(
    current_setting('test.presentation_turn')::uuid,
    'moon',
    150
  )),
  1,
  'the presentation Turn is claimed'
);
select set_config(
  'test.presentation_job',
  (select id::text from atum.specialist_turn_jobs where source_message_id = current_setting('test.presentation_turn')::uuid),
  true
);
select set_config(
  'test.presentation_lease',
  (select lease_token::text from atum.specialist_turn_jobs where id = current_setting('test.presentation_job')::uuid),
  true
);

select throws_ok(
  $$select atum.persist_specialist_turn_reply(
    current_setting('test.presentation_job')::uuid,
    current_setting('test.presentation_lease')::uuid,
    gen_random_uuid(), 'Answer', null,
    jsonb_build_array(jsonb_build_object(
      'kind', 'artifact', 'resource_id', 'report-1', 'type', 'report',
      'title', 'Report', 'status', 'ready', 'presentation', null
    ))
  )$$,
  '22023',
  'invalid_resource_ref',
  'presentation intent cannot be null'
);
select throws_ok(
  $$select atum.persist_specialist_turn_reply(
    current_setting('test.presentation_job')::uuid,
    current_setting('test.presentation_lease')::uuid,
    gen_random_uuid(), 'Answer', null,
    jsonb_build_array(jsonb_build_object(
      'kind', 'artifact', 'resource_id', 'report-1', 'type', 'report',
      'title', 'Report', 'status', 'ready',
      'presentation', jsonb_build_object('intent', 'replace')
    ))
  )$$,
  '22023',
  'invalid_resource_ref',
  'unknown presentation intent fails closed'
);
select throws_ok(
  $$select atum.persist_specialist_turn_reply(
    current_setting('test.presentation_job')::uuid,
    current_setting('test.presentation_lease')::uuid,
    gen_random_uuid(), 'Answer', null,
    jsonb_build_array(jsonb_build_object(
      'kind', 'artifact', 'resource_id', 'report-1', 'type', 'report',
      'title', 'Report', 'status', 'ready',
      'presentation', jsonb_build_object('intent', 'open', 'url', 'https://app.example/private')
    ))
  )$$,
  '22023',
  'invalid_resource_ref',
  'presentation intent rejects undeclared fields'
);

select set_config(
  'test.presentation_result',
  atum.persist_specialist_turn_reply(
    current_setting('test.presentation_job')::uuid,
    current_setting('test.presentation_lease')::uuid,
    gen_random_uuid(),
    'Your report is ready.',
    null,
    jsonb_build_array(jsonb_build_object(
      'kind', 'artifact',
      'resource_id', 'report-1',
      'type', 'report',
      'title', 'Report',
      'status', 'ready',
      'presentation', jsonb_build_object('intent', 'open')
    ))
  )::text,
  true
);
select is(
  current_setting('test.presentation_result')::jsonb ->> 'state',
  'completed',
  'a valid typed presentation intent persists'
);
select is(
  (
    select metadata #>> '{resource_refs,0,presentation,intent}'
    from atum.messages
    where id = (current_setting('test.presentation_result')::jsonb ->> 'reply_id')::uuid
  ),
  'open',
  'the canonical reply carries the exact typed intent'
);
select ok(
  (
    select metadata::text
    from atum.messages
    where id = (current_setting('test.presentation_result')::jsonb ->> 'reply_id')::uuid
  ) not like '%http%',
  'presentation metadata remains URL-free'
);

select * from finish();
rollback;
