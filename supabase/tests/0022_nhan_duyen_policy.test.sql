begin;

create extension if not exists pgtap with schema extensions;
select plan(39);

select set_config(
  'test.alice_id',
  (select id::text from auth.users where email = 'atum-alice@example.test'),
  true
);
select set_config(
  'test.bob_id',
  (select id::text from auth.users where email = 'atum-bob@example.test'),
  true
);
select set_config('test.moon_app_id', '00000000-0000-4000-8000-000000000002', true);

insert into atum.app_service_credentials (
  id, app_id, direction, secret_hash, scopes
) values (
  '20000000-0000-4000-8000-000000000001',
  current_setting('test.moon_app_id')::uuid,
  'app_to_platform',
  repeat('a', 64),
  array['conversations.write']
), (
  '20000000-0000-4000-8000-000000000002',
  current_setting('test.moon_app_id')::uuid,
  'app_to_platform',
  repeat('b', 64),
  array['conversations.write']
), (
  '20000000-0000-4000-8000-000000000003',
  current_setting('test.moon_app_id')::uuid,
  'app_to_platform',
  repeat('c', 64),
  array['messages.write']
);

select ok(to_regclass('atum.conversation_provider_policies') is not null, 'provider policies exist');
select ok(to_regclass('atum.anonymous_presentation_profiles') is not null, 'presentation profiles exist');
select ok(to_regclass('atum.conversation_provider_events') is not null, 'provider event ledger exists');
select ok(to_regclass('atum.conversation_anonymous_presentations') is not null, 'room presentation snapshots exist');
select ok(to_regclass('atum.conversation_provider_audits') is not null, 'provider audit ledger exists');
select ok(not has_table_privilege('authenticated', 'atum.conversation_provider_events', 'SELECT'), 'provider events are not browser-readable');
select ok(not has_table_privilege('authenticated', 'atum.conversation_anonymous_presentations', 'SELECT'), 'presentation snapshots require a masked RPC');
select ok(not has_function_privilege(
  'authenticated',
  'atum.create_provider_anonymous_conversation(uuid,uuid,text,text,text,uuid,uuid,text,timestamptz,text)',
  'EXECUTE'
), 'provider creation is service-only');
select ok(has_function_privilege(
  'authenticated',
  'atum.get_anonymous_conversation_presentations()',
  'EXECUTE'
), 'participants can read masked room presentation');
select throws_ok(
  $$select * from atum.create_provider_anonymous_conversation(
    '00000000-0000-4000-8000-000000000002',
    '20000000-0000-4000-8000-000000000003',
    'scope-check', 'match.mutual', 'scope-check',
    current_setting('test.alice_id')::uuid,
    current_setting('test.bob_id')::uuid,
    'anonymous.match.v1', now(), repeat('0', 64)
  )$$,
  '42501',
  'unauthorized_provider',
  'the database function independently enforces credential scope'
);
select is(
  (select status from atum.conversation_provider_policies
   where app_id = current_setting('test.moon_app_id')::uuid
     and policy_id = 'anonymous.match.v1'),
  'disabled',
  'Moon policy ships disabled'
);
select is(
  (select enabled from atum.conversation_provider_settings where singleton),
  false,
  'the global provider gate ships disabled'
);
select is(atum.anonymous_room_code(1), '222223', 'room codes are fixed-width sequence encodings');
select throws_ok(
  $$update atum.anonymous_presentation_profiles
    set source_labels = source_labels
    where id = 'moon.nhan-duyen.v1'$$,
  '22023',
  'presentation_profiles_are_immutable',
  'versioned presentation profiles are immutable'
);

update atum.conversation_provider_policies
set status = 'enabled'
where app_id = current_setting('test.moon_app_id')::uuid
  and policy_id = 'anonymous.match.v1';

select set_config(
  'test.disabled_status',
  (
    select result_status
    from atum.create_provider_anonymous_conversation(
      current_setting('test.moon_app_id')::uuid,
      '20000000-0000-4000-8000-000000000001',
      'match-disabled',
      'match.mutual',
      'moon-match-disabled',
      current_setting('test.alice_id')::uuid,
      current_setting('test.bob_id')::uuid,
      'anonymous.match.v1',
      now(),
      repeat('1', 64)
    )
  ),
  true
);
select is(current_setting('test.disabled_status'), 'conversation_unavailable', 'the global gate blocks new rooms');

-- Both users have independently expressed interest in Moon. This is populated,
-- user-authored per-app standing; it is not represented as matching consent.
insert into atum.specialist_interest (user_id, specialist) values
  (current_setting('test.alice_id')::uuid, 'moon'),
  (current_setting('test.bob_id')::uuid, 'moon');

update atum.conversation_provider_settings set enabled = true where singleton;

select set_config(
  'test.created_status',
  result.result_status,
  true
), set_config(
  'test.event_id',
  result.result_event_id::text,
  true
), set_config(
  'test.anon_id',
  result.result_conversation_id::text,
  true
) from atum.create_provider_anonymous_conversation(
  current_setting('test.moon_app_id')::uuid,
  '20000000-0000-4000-8000-000000000001',
  'match-001',
  'match.mutual',
  'moon-match-001',
  current_setting('test.alice_id')::uuid,
  current_setting('test.bob_id')::uuid,
  'anonymous.match.v1',
  '2026-08-03T00:00:00Z',
  repeat('2', 64)
) result;

select is(current_setting('test.created_status'), 'created', 'a valid provider event creates a room');
select is(
  (select mode from atum.conversations where id = current_setting('test.anon_id')::uuid),
  'anonymous',
  'the provider room is anonymous'
);
select is(
  (select policy_id from atum.conversations where id = current_setting('test.anon_id')::uuid),
  'anonymous.match.v1',
  'the provider room retains its versioned anonymous policy'
);
select is(
  (select user_id from atum.conversations where id = current_setting('test.anon_id')::uuid),
  null,
  'the anonymous room has no browser-readable owner'
);
select is(
  (select count(*)::integer from atum.conversation_participants
   where conversation_id = current_setting('test.anon_id')::uuid),
  2,
  'the room has exactly two participants'
);
select is(
  (select count(*)::integer from atum.conversation_anonymous_presentations
   where conversation_id = current_setting('test.anon_id')::uuid
     and room_code ~ '^[23456789A-HJ-NP-Z]{6}$'
     and alias_label <> ''
     and avatar_key <> ''
     and source_label = 'Moon Nhân Duyên · Ẩn danh'),
  1,
  'Atum snapshots the policy-owned alias, avatar, source label, and room code'
);
select is(
  (
    select count(*)::integer
    from atum.conversation_participant_settings settings
    where settings.conversation_id = current_setting('test.anon_id')::uuid
      and settings.anon_key in ('p1', 'p2')
  ),
  2,
  'both participants receive private room-local sender keys'
);
select is(
  (select first_user_id::text < second_user_id::text
   from atum.conversation_provider_events where id = current_setting('test.event_id')::uuid),
  true,
  'provider identities are stored in canonical order'
);
select is(
  (select outcome from atum.conversation_provider_audits
   where event_id = current_setting('test.event_id')::uuid order by id limit 1),
  'created',
  'creation writes an audit record atomically'
);

select set_config(
  'test.replay_status',
  result.result_status,
  true
), set_config(
  'test.replay_id',
  result.result_conversation_id::text,
  true
) from atum.create_provider_anonymous_conversation(
  current_setting('test.moon_app_id')::uuid,
  '20000000-0000-4000-8000-000000000002',
  'match-001',
  'match.mutual',
  'moon-match-001',
  current_setting('test.bob_id')::uuid,
  current_setting('test.alice_id')::uuid,
  'anonymous.match.v1',
  '2026-08-03T00:01:00Z',
  repeat('2', 64)
) result;

select is(current_setting('test.replay_status'), 'replayed', 'an exact replay succeeds across credential rotation');
select is(current_setting('test.replay_id'), current_setting('test.anon_id'), 'an exact replay returns the same conversation');
select is(
  (select count(*)::integer from atum.conversation_provider_audits
   where event_id = current_setting('test.event_id')::uuid),
  2,
  'each successful delivery is audited'
);
select is(
  (select credential_id from atum.conversation_provider_audits
   where event_id = current_setting('test.event_id')::uuid order by id desc limit 1),
  '20000000-0000-4000-8000-000000000002'::uuid,
  'replay audit records the active rotated credential'
);

select is(
  (
    select result_status
    from atum.create_provider_anonymous_conversation(
      current_setting('test.moon_app_id')::uuid,
      '20000000-0000-4000-8000-000000000001',
      'match-001',
      'match.mutual',
      'moon-match-001',
      current_setting('test.alice_id')::uuid,
      current_setting('test.bob_id')::uuid,
      'anonymous.match.v1',
      now(),
      repeat('3', 64)
    )
  ),
  'idempotency_conflict',
  'changed semantics under one idempotency key conflict'
);
select is(
  (
    select result_status
    from atum.create_provider_anonymous_conversation(
      current_setting('test.moon_app_id')::uuid,
      '20000000-0000-4000-8000-000000000001',
      'match-002',
      'match.mutual',
      'moon-match-001',
      current_setting('test.alice_id')::uuid,
      current_setting('test.bob_id')::uuid,
      'anonymous.match.v1',
      now(),
      repeat('2', 64)
    )
  ),
  'external_reference_conflict',
  'one external reference cannot be rebound to a second idempotency key'
);

insert into atum.blocks (blocker_user_id, blocked_user_id)
values (current_setting('test.alice_id')::uuid, current_setting('test.bob_id')::uuid);

select is(
  (
    select result_status
    from atum.create_provider_anonymous_conversation(
      current_setting('test.moon_app_id')::uuid,
      '20000000-0000-4000-8000-000000000001',
      'match-001',
      'match.mutual',
      'moon-match-001',
      current_setting('test.alice_id')::uuid,
      current_setting('test.bob_id')::uuid,
      'anonymous.match.v1',
      now(),
      repeat('2', 64)
    )
  ),
  'replayed',
  'a later block does not break exact delivery replay'
);
select is(
  (
    select result_status
    from atum.create_provider_anonymous_conversation(
      current_setting('test.moon_app_id')::uuid,
      '20000000-0000-4000-8000-000000000001',
      'match-blocked',
      'match.mutual',
      'moon-match-blocked',
      current_setting('test.alice_id')::uuid,
      current_setting('test.bob_id')::uuid,
      'anonymous.match.v1',
      now(),
      repeat('4', 64)
    )
  ),
  'participant_unavailable',
  'a block prevents a new provider room without revealing its direction'
);
delete from atum.blocks
where blocker_user_id = current_setting('test.alice_id')::uuid
  and blocked_user_id = current_setting('test.bob_id')::uuid;

select set_config('request.jwt.claim.sub', current_setting('test.alice_id'), true);
set local role authenticated;
select is(
  (select count(*)::integer from atum.get_anonymous_conversation_presentations()
   where conversation_id = current_setting('test.anon_id')::uuid),
  1,
  'a participant receives one identity-free presentation projection'
);
reset role;

update atum.conversation_provider_policies
set status = 'disabled'
where app_id = current_setting('test.moon_app_id')::uuid
  and policy_id = 'anonymous.match.v1';
select is(
  (
    select result_status
    from atum.create_provider_anonymous_conversation(
      current_setting('test.moon_app_id')::uuid,
      '20000000-0000-4000-8000-000000000001',
      'match-001',
      'match.mutual',
      'moon-match-001',
      current_setting('test.alice_id')::uuid,
      current_setting('test.bob_id')::uuid,
      'anonymous.match.v1',
      now(),
      repeat('2', 64)
    )
  ),
  'replayed',
  'disabling a policy stops new rooms without breaking exact replays'
);
select is(
  (
    select result_status
    from atum.create_provider_anonymous_conversation(
      current_setting('test.moon_app_id')::uuid,
      '20000000-0000-4000-8000-000000000001',
      'match-disabled-policy',
      'match.mutual',
      'moon-match-disabled-policy',
      current_setting('test.alice_id')::uuid,
      current_setting('test.bob_id')::uuid,
      'anonymous.match.v1',
      now(),
      repeat('5', 64)
    )
  ),
  'policy_not_allowed',
  'a disabled policy rejects new events'
);

update atum.conversation_provider_policies
set status = 'enabled', rate_limit_count = 1
where app_id = current_setting('test.moon_app_id')::uuid
  and policy_id = 'anonymous.match.v1';
delete from atum.rate_limits
where bucket = 'conversation-provider:' || current_setting('test.moon_app_id') || ':anonymous.match.v1';

select is(
  (
    select result_status
    from atum.create_provider_anonymous_conversation(
      current_setting('test.moon_app_id')::uuid,
      '20000000-0000-4000-8000-000000000001',
      'match-rate-1',
      'match.mutual',
      'moon-match-rate-1',
      current_setting('test.alice_id')::uuid,
      current_setting('test.bob_id')::uuid,
      'anonymous.match.v1',
      now(),
      repeat('6', 64)
    )
  ),
  'created',
  'the first request in a provider rate window is accepted'
);
select is(
  (
    select result_status
    from atum.create_provider_anonymous_conversation(
      current_setting('test.moon_app_id')::uuid,
      '20000000-0000-4000-8000-000000000001',
      'match-rate-2',
      'match.mutual',
      'moon-match-rate-2',
      current_setting('test.alice_id')::uuid,
      current_setting('test.bob_id')::uuid,
      'anonymous.match.v1',
      now(),
      repeat('7', 64)
    )
  ),
  'rate_limited',
  'the durable provider rate limit survives a 429 result'
);
select is(
  (select count from atum.rate_limits
   where bucket = 'conversation-provider:' || current_setting('test.moon_app_id') || ':anonymous.match.v1'),
  2,
  'rate-limit rejection commits its counter'
);
select is(
  (
    select count(distinct room_code)::integer
    from atum.conversation_anonymous_presentations
  ),
  (select count(*)::integer from atum.conversation_anonymous_presentations),
  'room discriminators are globally unique'
);

select * from finish();
rollback;
