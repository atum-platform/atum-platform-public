begin;

create extension if not exists pgtap with schema extensions;
select plan(57);

select ok(to_regclass('atum.app_memory_grants') is not null, 'normalized memory grants exist');
select ok(to_regclass('atum.memory_accesses') is not null, 'append-only memory access ledger exists');
select ok(to_regclass('atum.specialist_handoff_packets') is not null, 'durable handoff packets exist');
select ok(exists(select 1 from information_schema.columns where table_schema = 'atum' and table_name = 'specialist_turn_jobs' and column_name = 'context_snapshot'), 'dispatch jobs retain the grant snapshot used for a Turn');
select ok((select relrowsecurity from pg_class where oid = 'atum.app_memory_grants'::regclass), 'memory grants have RLS');
select ok((select relrowsecurity from pg_class where oid = 'atum.memory_accesses'::regclass), 'memory accesses have RLS');
select ok(not has_table_privilege('authenticated', 'atum.app_memory_grants', 'INSERT'), 'browser cannot forge consent grants');
select ok(not has_table_privilege('authenticated', 'atum.memory_accesses', 'INSERT'), 'browser cannot forge access evidence');
select ok(not has_table_privilege('authenticated', 'atum.specialist_handoff_packets', 'SELECT'), 'browser cannot read private handoff packets directly');
select ok(not has_function_privilege('authenticated', 'atum.set_app_memory_grant(uuid,text,text,text)', 'EXECUTE'), 'browser cannot call the service grant RPC');
select ok(not has_function_privilege('authenticated', 'atum.load_specialist_turn_context(uuid,uuid)', 'EXECUTE'), 'browser cannot compose specialist context');
select ok(not has_function_privilege('authenticated', 'atum.decide_introduction(uuid,uuid,text,boolean)', 'EXECUTE'), 'browser cannot forge introduction decisions');
select ok(not has_function_privilege('authenticated', 'atum.persist_specialist_turn_reply(uuid,uuid,uuid,text,jsonb,jsonb)', 'EXECUTE'), 'browser cannot persist a specialist result');

select set_config('test.memory_user_id', gen_random_uuid()::text, true);
select set_config('test.other_user_id', gen_random_uuid()::text, true);
insert into auth.users (id, email, created_at, updated_at) values
  (current_setting('test.memory_user_id')::uuid, 'memory-owner@example.test', now(), now()),
  (current_setting('test.other_user_id')::uuid, 'memory-other@example.test', now(), now());
-- Enroll these synthetic Atum users before specialist admission (no app link is created).
update auth.users set email_confirmed_at = now() where id in (
  current_setting('test.memory_user_id')::uuid,
  current_setting('test.other_user_id')::uuid
);
select atum.ensure_account_membership(id, extensions.digest(id::text, 'sha256'), null, 1)
from auth.users where id in (
  current_setting('test.memory_user_id')::uuid,
  current_setting('test.other_user_id')::uuid
);
insert into atum.handles (user_id, handle, display_name) values
  (current_setting('test.memory_user_id')::uuid, 'memory-owner', 'Memory Owner'),
  (current_setting('test.other_user_id')::uuid, 'memory-other', 'Other User');

select set_config('test.moon_conversation_id', atum.ensure_specialist_conversation(
  current_setting('test.memory_user_id')::uuid, 'moon', 'Moon'
)::text, true);
select set_config('test.troly_conversation_id', atum.ensure_specialist_conversation(
  current_setting('test.memory_user_id')::uuid, 'troly', 'Trợ lý'
)::text, true);

select set_config('test.career_memory_id', gen_random_uuid()::text, true);
select set_config('test.sensitive_memory_id', gen_random_uuid()::text, true);
select set_config('test.moon_memory_id', gen_random_uuid()::text, true);
insert into atum.memory_entries (
  id, user_id, content, category, sensitivity, source_app_id, source_specialist, source_kind, source_date
) values
  (current_setting('test.career_memory_id')::uuid, current_setting('test.memory_user_id')::uuid,
   'The user is considering a role change.', 'career', 'normal',
   '00000000-0000-4000-8000-000000000001', 'troly', 'user_stated', current_date),
  (current_setting('test.sensitive_memory_id')::uuid, current_setting('test.memory_user_id')::uuid,
   'The user disclosed a sensitive health concern.', 'health', 'sensitive',
   '00000000-0000-4000-8000-000000000001', 'troly', 'user_stated', current_date),
  (current_setting('test.moon_memory_id')::uuid, current_setting('test.memory_user_id')::uuid,
   'Moon already knows this private timing note.', 'career', 'normal',
   '00000000-0000-4000-8000-000000000002', 'moon', 'inferred', current_date);

select is(
  atum.set_app_memory_grant(current_setting('test.memory_user_id')::uuid, 'moon', 'career', 'normal') ->> 'state',
  'granted',
  'a normal category grant is activated'
);
select is(
  (select grant_version from atum.app_memory_grants where user_id = current_setting('test.memory_user_id')::uuid and app_id = '00000000-0000-4000-8000-000000000002' and category = 'career'),
  1,
  'the first grant starts at version one'
);

select set_config('test.first_turn_id', gen_random_uuid()::text, true);
insert into atum.messages (id, conversation_id, sender_type, sender_id, content) values (
  current_setting('test.first_turn_id')::uuid, current_setting('test.moon_conversation_id')::uuid,
  'user', current_setting('test.memory_user_id'), 'First Moon turn'
);
select is((select count(*)::integer from atum.claim_specialist_turn_job(current_setting('test.first_turn_id')::uuid, 'moon', 150)), 1, 'first Moon Turn is claimed');
select set_config('test.first_job_id', (select id::text from atum.specialist_turn_jobs where source_message_id = current_setting('test.first_turn_id')::uuid), true);
select set_config('test.first_lease', (select lease_token::text from atum.specialist_turn_jobs where id = current_setting('test.first_job_id')::uuid), true);
select set_config('test.first_context', atum.load_specialist_turn_context(
  current_setting('test.first_job_id')::uuid, current_setting('test.first_lease')::uuid
)::text, true);
select is(jsonb_array_length(current_setting('test.first_context')::jsonb -> 'shared_memory'), 1, 'only one grant-filtered memory enters the first Turn');
select is(current_setting('test.first_context')::jsonb #>> '{shared_memory,0,entry_id}', current_setting('test.career_memory_id'), 'the granted cross-app career entry is composed');
select ok(current_setting('test.first_context')::jsonb::text not like '%' || current_setting('test.moon_memory_id') || '%', 'Moon does not receive its own promoted memory');
select is((select count(*)::integer from atum.memory_accesses where turn_id = current_setting('test.first_turn_id')::uuid), 1, 'composition records one access with the Turn id');
select is((select grant_version from atum.memory_accesses where turn_id = current_setting('test.first_turn_id')::uuid), 1, 'the access ledger records the exact grant version');

select is(
  atum.set_app_memory_grant(current_setting('test.memory_user_id')::uuid, 'moon', 'career', null) ->> 'state',
  'revoked',
  'the user can revoke a category grant'
);
select is(
  atum.persist_specialist_turn_reply(
    current_setting('test.first_job_id')::uuid, current_setting('test.first_lease')::uuid,
    gen_random_uuid(), 'This answer used revoked context.', null
  ) ->> 'reason',
  'memory_context_revoked',
  'a racing revoke cancels final persistence'
);
select is((select status::text from atum.specialist_turn_jobs where id = current_setting('test.first_job_id')::uuid), 'failed', 'revoked context leaves a final failed job');
select is((select count(*)::integer from atum.messages where metadata ->> 'turn_id' = current_setting('test.first_turn_id')), 0, 'no answer using revoked context becomes visible');
select cmp_ok(
  (atum.set_app_memory_grant(current_setting('test.memory_user_id')::uuid, 'moon', 'career', 'normal') ->> 'grant_version')::integer,
  '>', 1,
  're-granting advances the monotonic grant version'
);

select is(atum.set_app_memory_grant(current_setting('test.memory_user_id')::uuid, 'moon', 'health', 'normal') ->> 'state', 'granted', 'health can be granted at the normal ceiling');
select set_config('test.normal_ceiling_turn', gen_random_uuid()::text, true);
insert into atum.messages (id, conversation_id, sender_type, sender_id, content) values (
  current_setting('test.normal_ceiling_turn')::uuid, current_setting('test.moon_conversation_id')::uuid,
  'user', current_setting('test.memory_user_id'), 'Normal ceiling'
);
select is((select count(*)::integer from atum.claim_specialist_turn_job(current_setting('test.normal_ceiling_turn')::uuid, 'moon', 150)), 1, 'normal-ceiling Turn is claimed');
select set_config('test.normal_job', (select id::text from atum.specialist_turn_jobs where source_message_id = current_setting('test.normal_ceiling_turn')::uuid), true);
select set_config('test.normal_lease', (select lease_token::text from atum.specialist_turn_jobs where id = current_setting('test.normal_job')::uuid), true);
select set_config('test.normal_context', atum.load_specialist_turn_context(current_setting('test.normal_job')::uuid, current_setting('test.normal_lease')::uuid)::text, true);
select ok(current_setting('test.normal_context')::jsonb::text not like '%' || current_setting('test.sensitive_memory_id') || '%', 'normal consent never exposes sensitive memory');
select is(atum.persist_specialist_turn_reply(current_setting('test.normal_job')::uuid, current_setting('test.normal_lease')::uuid, gen_random_uuid(), 'Normal answer', null) ->> 'state', 'completed', 'normal-ceiling Turn completes');

select is(atum.set_app_memory_grant(current_setting('test.memory_user_id')::uuid, 'moon', 'health', 'sensitive') ->> 'sensitivity_ceiling', 'sensitive', 'sensitive elevation is a distinct grant update');
select set_config('test.sensitive_turn', gen_random_uuid()::text, true);
insert into atum.messages (id, conversation_id, sender_type, sender_id, content) values (
  current_setting('test.sensitive_turn')::uuid, current_setting('test.moon_conversation_id')::uuid,
  'user', current_setting('test.memory_user_id'), 'Sensitive ceiling'
);
select is((select count(*)::integer from atum.claim_specialist_turn_job(current_setting('test.sensitive_turn')::uuid, 'moon', 150)), 1, 'sensitive-ceiling Turn is claimed');
select set_config('test.sensitive_job', (select id::text from atum.specialist_turn_jobs where source_message_id = current_setting('test.sensitive_turn')::uuid), true);
select set_config('test.sensitive_lease', (select lease_token::text from atum.specialist_turn_jobs where id = current_setting('test.sensitive_job')::uuid), true);
select set_config('test.sensitive_context', atum.load_specialist_turn_context(current_setting('test.sensitive_job')::uuid, current_setting('test.sensitive_lease')::uuid)::text, true);
select ok(current_setting('test.sensitive_context')::jsonb::text like '%' || current_setting('test.sensitive_memory_id') || '%', 'explicit sensitive consent includes the sensitive entry');
select is(atum.persist_specialist_turn_reply(current_setting('test.sensitive_job')::uuid, current_setting('test.sensitive_lease')::uuid, gen_random_uuid(), 'Sensitive answer', null) ->> 'state', 'completed', 'sensitive-ceiling Turn completes');

select set_config('test.offer_turn', gen_random_uuid()::text, true);
insert into atum.messages (id, conversation_id, sender_type, sender_id, content) values (
  current_setting('test.offer_turn')::uuid, current_setting('test.troly_conversation_id')::uuid,
  'user', current_setting('test.memory_user_id'), 'Can you read my birth chart?'
);
select is((select count(*)::integer from atum.claim_specialist_turn_job(current_setting('test.offer_turn')::uuid, 'troly', 150)), 1, 'Trợ lý referral Turn is claimed');
select set_config('test.offer_job', (select id::text from atum.specialist_turn_jobs where source_message_id = current_setting('test.offer_turn')::uuid), true);
select set_config('test.offer_lease', (select lease_token::text from atum.specialist_turn_jobs where id = current_setting('test.offer_job')::uuid), true);
select set_config('test.offer_context', atum.load_specialist_turn_context(current_setting('test.offer_job')::uuid, current_setting('test.offer_lease')::uuid)::text, true);
select set_config('test.offer_result', atum.persist_specialist_turn_reply(
  current_setting('test.offer_job')::uuid, current_setting('test.offer_lease')::uuid, gen_random_uuid(),
  'Moon is better placed for this.',
  jsonb_build_object(
    'target', 'moon',
    'reason', 'Moon can go deeper on charts.',
    'context_summary', 'The user asked for specialist guidance involving an astrology question.',
    'requested_categories', jsonb_build_array('life_event', 'spiritual')
  )
)::text, true);
select is(current_setting('test.offer_result')::jsonb ->> 'state', 'completed', 'a terminal reply and introduction offer persist atomically');
select set_config('test.introduction_id', current_setting('test.offer_result')::jsonb ->> 'introduction_id', true);
select is((select status::text from atum.introductions where id = current_setting('test.introduction_id')::uuid), 'offered', 'the introduction begins offered');
select is((select metadata #>> '{introduction,introduction_id}' from atum.messages where id = (current_setting('test.offer_result')::jsonb ->> 'reply_id')::uuid), current_setting('test.introduction_id'), 'the canonical reply carries the Realtime introduction card');

select is(
  atum.set_app_memory_grant(current_setting('test.memory_user_id')::uuid, 'moon', 'life_event', 'sensitive') ->> 'sensitivity_ceiling',
  'sensitive',
  'the user can pre-authorize sensitive memory before accepting an introduction'
);
select set_config('test.accept_result', atum.decide_introduction(
  current_setting('test.introduction_id')::uuid, current_setting('test.memory_user_id')::uuid, 'accepted', true
)::text, true);
select is(current_setting('test.accept_result')::jsonb ->> 'status', 'accepted', 'the owner explicitly accepts the introduction');
select is(current_setting('test.accept_result')::jsonb ->> 'conversation_id', current_setting('test.moon_conversation_id'), 'acceptance idempotently opens the existing Moon conversation');
select is((select status from atum.specialist_handoff_packets where introduction_id = current_setting('test.introduction_id')::uuid), 'pending', 'acceptance creates one pending handoff packet');
select is((select memory_opt_in from atum.introductions where id = current_setting('test.introduction_id')::uuid), true, 'memory opt-in is recorded separately from introduction acceptance');
select is(
  (select sensitivity_ceiling::text from atum.app_memory_grants
   where user_id = current_setting('test.memory_user_id')::uuid
     and app_id = '00000000-0000-4000-8000-000000000002'
     and category = 'life_event'),
  'sensitive',
  'accepting default sharing never downgrades an existing sensitive ceiling'
);
select is(
  atum.decide_introduction(current_setting('test.introduction_id')::uuid, current_setting('test.memory_user_id')::uuid, 'accepted', true) ->> 'conversation_id',
  current_setting('test.moon_conversation_id'),
  'double acceptance returns the same target conversation'
);

select set_config('test.handoff_turn', gen_random_uuid()::text, true);
insert into atum.messages (id, conversation_id, sender_type, sender_id, content) values (
  current_setting('test.handoff_turn')::uuid, current_setting('test.moon_conversation_id')::uuid,
  'user', current_setting('test.memory_user_id'), 'Continue with Moon'
);
select is((select count(*)::integer from atum.claim_specialist_turn_job(current_setting('test.handoff_turn')::uuid, 'moon', 150)), 1, 'the first target Turn is claimed');
select set_config('test.handoff_job', (select id::text from atum.specialist_turn_jobs where source_message_id = current_setting('test.handoff_turn')::uuid), true);
select set_config('test.handoff_lease', (select lease_token::text from atum.specialist_turn_jobs where id = current_setting('test.handoff_job')::uuid), true);
select set_config('test.handoff_context', atum.load_specialist_turn_context(current_setting('test.handoff_job')::uuid, current_setting('test.handoff_lease')::uuid)::text, true);
select is(current_setting('test.handoff_context')::jsonb #>> '{handoff,introduction_id}', current_setting('test.introduction_id'), 'the accepted handoff appears in the first target Turn');
select ok(not (current_setting('test.handoff_context')::jsonb -> 'handoff' ? 'transcript'), 'the handoff packet contains no raw transcript field');
select is(atum.persist_specialist_turn_reply(current_setting('test.handoff_job')::uuid, current_setting('test.handoff_lease')::uuid, gen_random_uuid(), 'Moon received the handoff.', null) ->> 'state', 'completed', 'the target reply consumes the packet under the reply fence');
select is((select status from atum.specialist_handoff_packets where introduction_id = current_setting('test.introduction_id')::uuid), 'consumed', 'the handoff packet is consumed exactly once');
select isnt((select first_turn_at from atum.introductions where id = current_setting('test.introduction_id')::uuid), null::timestamptz, 'consumption advances the introduction first-turn funnel');

select set_config('test.second_target_turn', gen_random_uuid()::text, true);
insert into atum.messages (id, conversation_id, sender_type, sender_id, content) values (
  current_setting('test.second_target_turn')::uuid, current_setting('test.moon_conversation_id')::uuid,
  'user', current_setting('test.memory_user_id'), 'Second Moon turn'
);
select is((select count(*)::integer from atum.claim_specialist_turn_job(current_setting('test.second_target_turn')::uuid, 'moon', 150)), 1, 'a later target Turn is claimed');
select set_config('test.second_target_job', (select id::text from atum.specialist_turn_jobs where source_message_id = current_setting('test.second_target_turn')::uuid), true);
select set_config('test.second_target_lease', (select lease_token::text from atum.specialist_turn_jobs where id = current_setting('test.second_target_job')::uuid), true);
select is(atum.load_specialist_turn_context(current_setting('test.second_target_job')::uuid, current_setting('test.second_target_lease')::uuid) ->> 'handoff', null, 'a consumed handoff never enters a second Turn');

select set_config('test.decline_intro', gen_random_uuid()::text, true);
insert into atum.introductions (
  id, user_id, from_specialist, to_specialist, from_app_id, to_app_id, reason, context_summary
) values (
  current_setting('test.decline_intro')::uuid, current_setting('test.memory_user_id')::uuid,
  'troly', 'moon', '00000000-0000-4000-8000-000000000001', '00000000-0000-4000-8000-000000000002',
  'Another offer', 'A concise specialist-authored summary.'
);
select is(atum.decide_introduction(current_setting('test.decline_intro')::uuid, current_setting('test.memory_user_id')::uuid, 'declined', false) ->> 'status', 'declined', 'the owner can explicitly decline');
select isnt((select declined_at from atum.introductions where id = current_setting('test.decline_intro')::uuid), null::timestamptz, 'decline time is server-clocked');
select is((select count(*)::integer from atum.specialist_handoff_packets where introduction_id = current_setting('test.decline_intro')::uuid), 0, 'declining creates no handoff packet');
select is(atum.decide_introduction(current_setting('test.decline_intro')::uuid, current_setting('test.other_user_id')::uuid, 'accepted', true), null, 'a non-owner cannot decide another user introduction');

select * from finish();
rollback;
