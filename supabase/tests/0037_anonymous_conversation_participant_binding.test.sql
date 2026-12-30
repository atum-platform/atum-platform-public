begin;

create extension if not exists pgtap with schema extensions;
select plan(18);

select set_config('test.moon_app_id', '00000000-0000-4000-8000-000000000002', true);
select set_config('test.first_id', gen_random_uuid()::text, true);
select set_config('test.second_id', gen_random_uuid()::text, true);
select set_config('test.absent_id', gen_random_uuid()::text, true);

insert into auth.users (id, email, created_at, updated_at) values
  (current_setting('test.first_id')::uuid, 'match-first@example.test', now(), now()),
  (current_setting('test.second_id')::uuid, 'match-second@example.test', now(), now());
insert into atum.handles (user_id, handle, display_name) values
  (current_setting('test.first_id')::uuid, 'match-first', 'Match First'),
  (current_setting('test.second_id')::uuid, 'match-second', 'Match Second');
insert into atum.app_service_credentials (
  id, app_id, direction, secret_hash, scopes
) values (
  '37000000-0000-4000-8000-000000000001',
  current_setting('test.moon_app_id')::uuid,
  'app_to_platform',
  repeat('d', 64),
  array['conversations.write']
);

select is(
  (select prosecdef from pg_proc
    where oid = 'atum.create_provider_anonymous_conversation(uuid,uuid,text,text,text,uuid,uuid,text,timestamp with time zone,text)'::regprocedure),
  true,
  'participant standing is enforced inside the security-definer database boundary'
);
select is(
  (select enabled from atum.conversation_provider_settings where singleton),
  false,
  'the global provider gate still defaults off'
);
select is(
  (select status from atum.conversation_provider_policies
    where app_id = current_setting('test.moon_app_id')::uuid
      and policy_id = 'anonymous.match.v1'),
  'disabled',
  'the Nhân Duyên policy still defaults disabled'
);

select is(
  (select result_status from atum.create_provider_anonymous_conversation(
    current_setting('test.moon_app_id')::uuid,
    '37000000-0000-4000-8000-000000000001',
    'gate-global', 'match.mutual', 'gate-global',
    current_setting('test.first_id')::uuid, current_setting('test.second_id')::uuid,
    'anonymous.match.v1', now(), repeat('1', 64)
  )),
  'conversation_unavailable',
  'the global disabled gate wins before participant standing'
);

update atum.conversation_provider_settings set enabled = true where singleton;
select is(
  (select result_status from atum.create_provider_anonymous_conversation(
    current_setting('test.moon_app_id')::uuid,
    '37000000-0000-4000-8000-000000000001',
    'gate-policy', 'match.mutual', 'gate-policy',
    current_setting('test.first_id')::uuid, current_setting('test.second_id')::uuid,
    'anonymous.match.v1', now(), repeat('2', 64)
  )),
  'policy_not_allowed',
  'the disabled policy gate wins before participant standing'
);

update atum.conversation_provider_policies
set status = 'enabled'
where app_id = current_setting('test.moon_app_id')::uuid
  and policy_id = 'anonymous.match.v1';

select is(
  (select result_status from atum.create_provider_anonymous_conversation(
    current_setting('test.moon_app_id')::uuid,
    '37000000-0000-4000-8000-000000000001',
    'standing-neither', 'match.mutual', 'standing-neither',
    current_setting('test.first_id')::uuid, current_setting('test.second_id')::uuid,
    'anonymous.match.v1', now(), repeat('3', 64)
  )),
  'participant_not_authorized',
  'an app with standing with neither participant is refused'
);
select is(
  (select count(*)::integer from atum.conversation_provider_events
    where credential_id = '37000000-0000-4000-8000-000000000001'),
  0,
  'a standing refusal writes no provider event or room link'
);

-- specialist_interest is a populated, user-authored relationship with Moon.
-- It establishes per-app standing; it is not claimed to be matching consent.
insert into atum.specialist_interest (user_id, specialist)
values (current_setting('test.first_id')::uuid, 'moon');

select set_config(
  'test.real_refusal',
  (select to_jsonb(result)::text
   from atum.create_provider_anonymous_conversation(
    current_setting('test.moon_app_id')::uuid,
    '37000000-0000-4000-8000-000000000001',
    'standing-one', 'match.mutual', 'standing-one',
    current_setting('test.first_id')::uuid, current_setting('test.second_id')::uuid,
    'anonymous.match.v1', now(), repeat('4', 64)
  ) result),
  true
);
select is(
  (current_setting('test.real_refusal')::jsonb ->> 'result_status'),
  'participant_not_authorized',
  'an app with standing with only one participant is refused'
);

select set_config(
  'test.absent_refusal',
  (select to_jsonb(result)::text
   from atum.create_provider_anonymous_conversation(
    current_setting('test.moon_app_id')::uuid,
    '37000000-0000-4000-8000-000000000001',
    'standing-absent', 'match.mutual', 'standing-absent',
    current_setting('test.first_id')::uuid, current_setting('test.absent_id')::uuid,
    'anonymous.match.v1', now(), repeat('5', 64)
  ) result),
  true
);
select is(
  current_setting('test.absent_refusal')::jsonb,
  current_setting('test.real_refusal')::jsonb,
  'a nonexistent participant and a real-but-unrelated participant receive byte-equivalent RPC results'
);

insert into atum.specialist_interest (user_id, specialist)
values (current_setting('test.second_id')::uuid, 'moon');

select set_config('test.created_status', result.result_status, true),
       set_config('test.conversation_id', result.result_conversation_id::text, true)
from atum.create_provider_anonymous_conversation(
  current_setting('test.moon_app_id')::uuid,
  '37000000-0000-4000-8000-000000000001',
  'standing-both', 'match.mutual', 'standing-both',
  current_setting('test.first_id')::uuid, current_setting('test.second_id')::uuid,
  'anonymous.match.v1', '2026-08-08T00:00:00Z', repeat('6', 64)
) result;
select is(current_setting('test.created_status'), 'created', 'standing with both users permits a legitimate Nhân Duyên match');
select is(
  (select count(*)::integer from atum.conversation_participants
    where conversation_id = current_setting('test.conversation_id')::uuid
      and participant_type = 'user'
      and user_id in (
        current_setting('test.first_id')::uuid,
        current_setting('test.second_id')::uuid
      )),
  2,
  'the legitimate match creates exactly the two requested user participants'
);
select is(
  (select policy_id from atum.conversation_anonymous_presentations
    where conversation_id = current_setting('test.conversation_id')::uuid
      and app_id = current_setting('test.moon_app_id')::uuid),
  'anonymous.match.v1',
  'the legitimate match completes through the Moon anonymous presentation seam'
);

select set_config('test.replay_status', result.result_status, true),
       set_config('test.replay_id', result.result_conversation_id::text, true)
from atum.create_provider_anonymous_conversation(
  current_setting('test.moon_app_id')::uuid,
  '37000000-0000-4000-8000-000000000001',
  'standing-both', 'match.mutual', 'standing-both',
  current_setting('test.second_id')::uuid, current_setting('test.first_id')::uuid,
  'anonymous.match.v1', '2026-08-08T00:01:00Z', repeat('6', 64)
) result;
select is(current_setting('test.replay_status'), 'replayed', 'an exact idempotent replay still succeeds');
select is(current_setting('test.replay_id'), current_setting('test.conversation_id'), 'the replay returns the same anonymous conversation');

delete from atum.specialist_interest
where specialist = 'moon'
  and user_id in (
    current_setting('test.first_id')::uuid,
    current_setting('test.second_id')::uuid
  );
select set_config('test.replay_without_standing_status', result.result_status, true),
       set_config('test.replay_without_standing_id', result.result_conversation_id::text, true)
from atum.create_provider_anonymous_conversation(
  current_setting('test.moon_app_id')::uuid,
  '37000000-0000-4000-8000-000000000001',
  'standing-both', 'match.mutual', 'standing-both',
  current_setting('test.first_id')::uuid, current_setting('test.second_id')::uuid,
  'anonymous.match.v1', '2026-08-08T00:02:00Z', repeat('6', 64)
) result;
select is(current_setting('test.replay_without_standing_status'), 'replayed', 'standing changes do not break an accepted event replay');
select is(current_setting('test.replay_without_standing_id'), current_setting('test.conversation_id'), 'replay remains bound to the original conversation after standing changes');

update atum.conversation_provider_policies
set status = 'disabled'
where app_id = current_setting('test.moon_app_id')::uuid
  and policy_id = 'anonymous.match.v1';
select is(
  (select result_status from atum.create_provider_anonymous_conversation(
    current_setting('test.moon_app_id')::uuid,
    '37000000-0000-4000-8000-000000000001',
    'gate-policy-after', 'match.mutual', 'gate-policy-after',
    current_setting('test.first_id')::uuid, current_setting('test.second_id')::uuid,
    'anonymous.match.v1', now(), repeat('7', 64)
  )),
  'policy_not_allowed',
  'the policy kill switch still blocks new rooms after the binding lands'
);
update atum.conversation_provider_policies
set status = 'enabled'
where app_id = current_setting('test.moon_app_id')::uuid
  and policy_id = 'anonymous.match.v1';
update atum.conversation_provider_settings set enabled = false where singleton;
select is(
  (select result_status from atum.create_provider_anonymous_conversation(
    current_setting('test.moon_app_id')::uuid,
    '37000000-0000-4000-8000-000000000001',
    'gate-global-after', 'match.mutual', 'gate-global-after',
    current_setting('test.first_id')::uuid, current_setting('test.second_id')::uuid,
    'anonymous.match.v1', now(), repeat('8', 64)
  )),
  'conversation_unavailable',
  'the global kill switch still blocks new rooms after the binding lands'
);

select * from finish();
rollback;
