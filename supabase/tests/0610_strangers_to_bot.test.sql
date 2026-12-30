-- REQ-MSG-BOT-INFRA-01 Track B1: Strangers-to-Bot v1, 0604 pool isolation,
-- Axis 1/2 hardening (G2-1 erasure, G2-2 retirement cleanup, G2-3 fundingReady,
-- G2-5 peer_bot_room_update + peerOwnerDisplayName), and client-trust ACL invariants.
\set ON_ERROR_STOP on
begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select no_plan();

-- 1. 0611 constraint validation, RLS, SECURITY DEFINER, and strict ACL invariants.
select ok(
  (select convalidated from pg_constraint
    where conrelid = 'atum_private.hermes_usage_keys'::regclass
      and conname = 'hermes_usage_keys_audience_type_check'),
  'hermes_usage_keys_audience_type_check is validated (0611)'
);
select ok(
  (select convalidated from pg_constraint
    where conrelid = 'atum_private.hermes_usage_keys'::regclass
      and conname = 'hermes_usage_scope'),
  'hermes_usage_scope is validated (0611)'
);

select ok(
  not has_table_privilege('anon', t, 'select')
  and not has_table_privilege('authenticated', t, 'select')
  and not has_table_privilege('authenticated', t, 'insert')
  and not has_table_privilege('authenticated', t, 'update')
  and not has_table_privilege('authenticated', t, 'delete'),
  'client roles have zero privileges on ' || t
)
from unnest(array[
  'atum_private.agent_public_access',
  'atum_private.stranger_sessions',
  'atum_private.agent_stranger_blocks',
  'atum_private.stranger_events',
  'atum_private.stranger_key_months'
]) t;

select ok(
  (select bool_and(prosecdef and proconfig @> array['search_path=pg_catalog, pg_temp'])
     from pg_proc
    where oid in (
      'atum.stranger_usage_ceiling(uuid,uuid,text)'::regprocedure,
      'atum.stranger_turn_admit(uuid,uuid,text,text,text)'::regprocedure,
      'atum.stranger_turn_check(uuid,uuid,text,text,bigint)'::regprocedure,
      'atum.stranger_turn_complete(uuid,uuid,text,text,bigint,text,text,jsonb)'::regprocedure,
      'atum.agent_public_access_read(uuid,uuid)'::regprocedure,
      'atum.agent_public_access_write(uuid,uuid,bigint,jsonb)'::regprocedure,
      'atum.agent_strangers_list(uuid,uuid)'::regprocedure,
      'atum.agent_stranger_approve(uuid,uuid,uuid,boolean,bigint)'::regprocedure,
      'atum.agent_stranger_block(uuid,uuid,uuid,boolean)'::regprocedure,
      'atum.agent_stranger_unblock(uuid,uuid,uuid)'::regprocedure,
      'atum.public_agent_start_context(uuid,text,text,text)'::regprocedure,
      'atum.public_agent_start_bind(uuid,uuid,text,text)'::regprocedure,
      'atum.peer_bot_funding_status(uuid)'::regprocedure,
      'atum.peer_bot_room_update(uuid,uuid,text,integer,text,boolean)'::regprocedure,
      'atum.invite_guard_agent_policies()'::regprocedure,
      'atum.directory_public_agents()'::regprocedure
    )),
  'all 0610 RPCs are SECURITY DEFINER with pinned pg_catalog, pg_temp search_path'
);

select ok(
  not has_function_privilege('anon', f, 'execute')
  and not has_function_privilege('authenticated', f, 'execute')
  and has_function_privilege('service_role', f, 'execute'),
  f || ' is service_role-only (zero client access)'
)
from unnest(array[
  'atum.stranger_usage_ceiling(uuid,uuid,text)',
  'atum.stranger_turn_admit(uuid,uuid,text,text,text)',
  'atum.stranger_turn_check(uuid,uuid,text,text,bigint)',
  'atum.stranger_turn_complete(uuid,uuid,text,text,bigint,text,text,jsonb)',
  'atum.agent_public_access_read(uuid,uuid)',
  'atum.agent_public_access_write(uuid,uuid,bigint,jsonb)',
  'atum.agent_strangers_list(uuid,uuid)',
  'atum.agent_stranger_approve(uuid,uuid,uuid,boolean,bigint)',
  'atum.agent_stranger_block(uuid,uuid,uuid,boolean)',
  'atum.agent_stranger_unblock(uuid,uuid,uuid)',
  'atum.public_agent_start_context(uuid,text,text,text)',
  'atum.public_agent_start_bind(uuid,uuid,text,text)',
  'atum.peer_bot_funding_status(uuid)',
  'atum.peer_bot_room_update(uuid,uuid,text,integer,text,boolean)'
]) f;

select ok(
  not has_function_privilege('service_role', 'atum.invite_guard_agent_policies()', 'execute')
  and not has_function_privilege('authenticated', 'atum.invite_guard_agent_policies()', 'execute')
  and has_function_privilege('atum_ratelimit_preparer', 'atum.invite_guard_agent_policies()', 'execute')
  and not has_function_privilege('service_role', 'atum.directory_public_agents()', 'execute')
  and has_function_privilege('atum_ratelimit_preparer', 'atum.directory_public_agents()', 'execute')
  and not has_function_privilege('service_role', 'atum.invite_guard_stranger_rooms()', 'execute')
  and not has_function_privilege('authenticated', 'atum.invite_guard_stranger_rooms()', 'execute')
  and has_function_privilege('atum_ratelimit_preparer', 'atum.invite_guard_stranger_rooms()', 'execute'),
  'Synapse policy, stranger rooms, and directory exports are strictly atum_ratelimit_preparer-only'
);

-- 2. Seed Alice (+ Agent A + secondary Agent A2), Bob (+ Agent B), Stranger Sam, Friend Fiona.
select set_config('t.issuer', 'https://auth.atumplatform.com/', true);
select set_config('t.alice', atum.matrix_resolve_principal(current_setting('t.issuer'), 'Alice0610')->>'principal', true);
select set_config('t.bob', atum.matrix_resolve_principal(current_setting('t.issuer'), 'Bob0610')->>'principal', true);
select set_config('t.sam', atum.matrix_resolve_principal(current_setting('t.issuer'), 'Sam0610')->>'principal', true);
select set_config('t.fiona', atum.matrix_resolve_principal(current_setting('t.issuer'), 'Fiona0610')->>'principal', true);

select set_config('t.agent_a', atum.matrix_assign_agent(current_setting('t.alice')::uuid, current_setting('t.issuer'),
  'AgentA0610', '@agent-0610aaaa000000000001:atumplatform.com')::text, true);
select set_config(
  't.agent_a2_mxid',
  '@' || (atum.matrix_agent_create_begin(
    current_setting('t.alice')::uuid,
    '06100000-0000-4000-8000-0000000000a2',
    'Alice Second'
  )->>'username') || ':atumplatform.com',
  true
);
select set_config(
  't.agent_a2',
  (atum.matrix_agent_create_finish(
    current_setting('t.alice')::uuid,
    '06100000-0000-4000-8000-0000000000a2',
    current_setting('t.issuer'),
    'AgentA20610',
    current_setting('t.agent_a2_mxid')
  )->'agent'->>'principal'),
  true
);
select set_config('t.agent_b', atum.matrix_assign_agent(current_setting('t.bob')::uuid, current_setting('t.issuer'),
  'AgentB0610', '@agent-0610bbbb000000000003:atumplatform.com')::text, true);

select atum.matrix_human_user_record(current_setting('t.alice')::uuid, current_setting('t.issuer'), 'Alice0610', '@alice0610:atumplatform.com');
select atum.matrix_human_user_record(current_setting('t.bob')::uuid, current_setting('t.issuer'), 'Bob0610', '@bob0610:atumplatform.com');
select atum.matrix_human_user_record(current_setting('t.sam')::uuid, current_setting('t.issuer'), 'Sam0610', '@sam0610:atumplatform.com');
select atum.matrix_human_user_record(current_setting('t.fiona')::uuid, current_setting('t.issuer'), 'Fiona0610', '@fiona0610:atumplatform.com');

insert into atum_private.agent_runtime(agent, owner, runtime, computer, state, desired) values
  (current_setting('t.agent_a')::uuid, current_setting('t.alice')::uuid, 'hermes', gen_random_uuid(), 'active', 'running'),
  (current_setting('t.agent_a2')::uuid, current_setting('t.alice')::uuid, 'hermes', gen_random_uuid(), 'active', 'running'),
  (current_setting('t.agent_b')::uuid, current_setting('t.bob')::uuid, 'hermes', gen_random_uuid(), 'active', 'running');

-- 3. Default access-policy (updated by 0654: Contacts-only ON -> friends; zero write) and stranger fails closed.
select is(
  atum.agent_public_access_read(current_setting('t.alice')::uuid, current_setting('t.agent_a')::uuid)->>'audienceMode',
  'friends',
  'missing agent_public_access row defaults to friends (0654 Contacts-only ON)'
);
select is(
  (atum.agent_public_access_read(current_setting('t.alice')::uuid, current_setting('t.agent_a')::uuid)->>'revision')::bigint,
  0::bigint,
  'missing agent_public_access row has revision 0'
);
select is(
  (select count(*)::int from atum_private.agent_public_access where agent = current_setting('t.agent_a')::uuid),
  0,
  'agent_public_access_read does not create a row'
);
select throws_ok(
  format('select atum.public_agent_start_context(%L::uuid, null, %L, null)',
    current_setting('t.sam'), '@agent-0610aaaa000000000001:atumplatform.com'),
  '42501', 'friends_only',
  'default friends mode refuses non-contact stranger start with friends_only'
);

-- 4. Access policy validation & CAS revision checks.
select throws_ok(
  format('select atum.agent_public_access_write(%L::uuid, %L::uuid, 0, %L::jsonb)',
    current_setting('t.alice'), current_setting('t.agent_a'),
    '{"audienceMode":"only_me","publicDiscoverable":true}'),
  '22023', 'matrix_invalid',
  'only_me cannot set publicDiscoverable=true'
);
select throws_ok(
  format('select atum.agent_public_access_write(%L::uuid, %L::uuid, 0, %L::jsonb)',
    current_setting('t.alice'), current_setting('t.agent_a'),
    '{"audienceMode":"anyone_front_desk","strangerMonthlyMicroUsd":0}'),
  '22023', 'matrix_invalid',
  'anyone_front_desk requires strangerMonthlyMicroUsd >= 1'
);
select throws_ok(
  format('select atum.agent_public_access_write(%L::uuid, %L::uuid, 1, %L::jsonb)',
    current_setting('t.alice'), current_setting('t.agent_a'),
    '{"audienceMode":"friends"}'),
  'PT409', 'matrix_conflict',
  'stale CAS expectedRevision raises PT409 matrix_conflict'
);

-- Set friends mode: stranger gets friends_only, approved guest_contact gets accessKind='friend'.
select is(
  (atum.agent_public_access_write(current_setting('t.alice')::uuid, current_setting('t.agent_a')::uuid, 0,
    '{"audienceMode":"friends","publicDiscoverable":false}'::jsonb)->>'revision')::bigint,
  1::bigint,
  'setting friends mode advances revision to 1'
);
select throws_ok(
  format('select atum.public_agent_start_context(%L::uuid, null, %L, null)',
    current_setting('t.sam'), '@agent-0610aaaa000000000001:atumplatform.com'),
  '42501', 'friends_only',
  'friends mode refuses non-friend stranger with friends_only'
);
select atum.guest_contact_set(
  current_setting('t.alice')::uuid, current_setting('t.agent_a')::uuid,
  '@fiona0610:atumplatform.com', '!friend0610:atumplatform.com', true, 1000000
);
select is(
  atum.public_agent_start_context(current_setting('t.fiona')::uuid, null,
    '@agent-0610aaaa000000000001:atumplatform.com', null)->>'accessKind',
  'friend',
  'approved guest contact resolves as friend under friends mode'
);

-- 0654 requires funding before opening stranger admission.
select ledger.topup(current_setting('t.alice')::uuid, 10000000, 'topup-0610-alice', '0610-fund-alice');
-- 5. Switch to anyone_requests: stranger starts in pending_approval, zero LLM turns, attribution resolves.
select is(
  (atum.agent_public_access_write(current_setting('t.alice')::uuid, current_setting('t.agent_a')::uuid, 1,
    '{"audienceMode":"anyone_requests","publicDiscoverable":true,"publicBio":"Public bio only","publicGreeting":"Leave a note!","strangerDailyTurns":3}'::jsonb)->>'revision')::bigint,
  2::bigint,
  'anyone_requests write advances revision to 2'
);
select is(
  (atum.invite_guard_agent_policies())->>'@agent-0610aaaa000000000001:atumplatform.com',
  'anyone',
  'invite_guard_agent_policies maps anyone_requests to anyone'
);
-- 0639 installs the default canary 'directory' admission stop; clear it inside this
-- rolled-back transaction so 0610 verifies the underlying public_discoverable export.
do $$ begin
  if to_regprocedure('atum.audience_admission_stop_set(text,boolean,text)') is not null then
    perform atum.audience_admission_stop_set('directory', false, '0610 test clear');
  end if;
end $$;
select ok(
  atum.directory_public_agents() @> to_jsonb('@agent-0610aaaa000000000001:atumplatform.com'::text),
  'directory_public_agents includes public_discoverable agent'
);

select set_config('t.bound_sam', (
  atum.public_agent_start_bind(current_setting('t.sam')::uuid, current_setting('t.agent_a')::uuid,
    '!stranger0610:atumplatform.com', 'Hello Alice!')
)::text, true);
select is((current_setting('t.bound_sam')::jsonb)->>'state', 'pending_approval',
  'anyone_requests binds stranger session in pending_approval');
select set_config('t.sam_session', (current_setting('t.bound_sam')::jsonb)->>'sessionId', true);

select is(
  atum.stranger_turn_admit(current_setting('t.alice')::uuid, current_setting('t.agent_a')::uuid,
    '!stranger0610:atumplatform.com', '@sam0610:atumplatform.com', '$ev_pending')->>'status',
  'pending_approval',
  'pending_approval stranger gets zero-LLM pending_approval status'
);
select is(
  (atum.matrix_agent_owner_attribution(current_setting('t.sam')::uuid,
    array['@agent-0610aaaa000000000001:atumplatform.com'])->'@agent-0610aaaa000000000001:atumplatform.com'->>'kind'),
  'assistant',
  'matrix_agent_owner_attribution resolves pending_approval stranger session with kind=assistant'
);
select is(
  atum.invite_guard_stranger_rooms()->'!stranger0610:atumplatform.com',
  '{"agent":"@agent-0610aaaa000000000001:atumplatform.com","visitor":"@sam0610:atumplatform.com"}'::jsonb,
  'P1-5: invite_guard_stranger_rooms exports Shell-brokered pending stranger room tuple'
);

-- 6. P1-6: anyone_requests approval fails closed without stranger pool budget, and succeeds cleanly once funded (strict Public-only fence).
select throws_ok(
  format('select atum.agent_stranger_approve(%L::uuid, %L::uuid, %L::uuid, false, null)',
    current_setting('t.alice'), current_setting('t.agent_a'), current_setting('t.sam_session')),
  'PT409', 'stranger_funding_required',
  'P1-6: approving under anyone_requests with monthly cap 0 fails closed with stranger_funding_required'
);
select is(
  (select state from atum_private.stranger_sessions where id = current_setting('t.sam_session')::uuid),
  'pending_approval',
  'P1-6: failed unfunded approval leaves session in pending_approval (no dead active session)'
);

-- Fund stranger pool under anyone_requests ($0.50 cap), enroll stranger_pool key, approve (Public-only), and admit turn!
select is(
  (atum.agent_public_access_write(current_setting('t.alice')::uuid, current_setting('t.agent_a')::uuid, 2,
    '{"audienceMode":"anyone_requests","strangerMonthlyMicroUsd":500000,"strangerDailyTurns":3}'::jsonb)->>'revision')::bigint,
  3::bigint,
  'P1-6: anyone_requests with $0.50 stranger cap advances revision to 3'
);
select is(
  (atum.agent_stranger_approve(current_setting('t.alice')::uuid, current_setting('t.agent_a')::uuid,
    current_setting('t.sam_session')::uuid, false, null)->>'promotedToGuest')::boolean,
  false,
  'default approval sets promotedToGuest=false when stranger pool is funded'
);
select is(
  (select count(*)::int from atum_private.guest_contacts
    where agent = current_setting('t.agent_a')::uuid and mxid = '@sam0610:atumplatform.com'),
  0,
  'strict Public-only fence: approval never creates a guest_contacts row'
);
select set_config('t.pool_key', repeat('a', 64), true);
insert into atum_private.hermes_usage_keys(key_hash, payer, agent, audience_type, audience_scope_id, state, purpose, guest_model)
values (
  current_setting('t.pool_key'),
  current_setting('t.alice')::uuid,
  current_setting('t.agent_a')::uuid,
  'stranger_pool',
  current_setting('t.agent_a')::uuid,
  '{"final":false,"provider_disabled":false,"disable_reason":null,"applied_limit":5000000,"settled":100000}'::jsonb,
  'chat',
  'openai/gpt-6-luna'
);
insert into atum_private.hermes_cap_outbox(key_hash, payer, audience_type, audience_scope_id, revision, delivered)
values (
  current_setting('t.pool_key'),
  current_setting('t.alice')::uuid,
  'stranger_pool',
  current_setting('t.agent_a')::uuid,
  1, 1
);
insert into atum_private.stranger_key_months(key_hash, month, baseline)
values (current_setting('t.pool_key'), date_trunc('month', clock_timestamp() at time zone 'UTC')::date, 100000);

select is(
  atum.stranger_usage_ceiling(current_setting('t.alice')::uuid, current_setting('t.agent_a')::uuid, current_setting('t.pool_key')),
  600000::bigint,
  'P1-6: stranger_usage_ceiling returns baseline + cap under anyone_requests when funded'
);
select is(
  atum.stranger_turn_admit(current_setting('t.alice')::uuid, current_setting('t.agent_a')::uuid,
    '!stranger0610:atumplatform.com', '@sam0610:atumplatform.com', '$ev_req_approved')->>'status',
  'admitted',
  'P1-6: approved stranger under funded anyone_requests is admitted for paid stranger_pool turn'
);

-- 7. Switch to anyone_front_desk with $5 cap, test ceiling/turns/daily cap/outbox bump.
select is(
  (atum.agent_public_access_write(current_setting('t.alice')::uuid, current_setting('t.agent_a')::uuid, 3,
    '{"audienceMode":"anyone_front_desk","strangerMonthlyMicroUsd":5000000,"strangerDailyTurns":3}'::jsonb)->>'revision')::bigint,
  4::bigint,
  'anyone_front_desk with $5 cap succeeds'
);
select is(
  atum.stranger_usage_ceiling(current_setting('t.alice')::uuid, current_setting('t.agent_a')::uuid, current_setting('t.pool_key')),
  5100000::bigint,
  'stranger_usage_ceiling returns baseline + stranger_monthly_micro_usd'
);

-- Turn 2 admitted with public_bio strictly from agent_public_access, then running -> completed -> delivered.
select set_config('t.turn1', (
  atum.stranger_turn_admit(current_setting('t.alice')::uuid, current_setting('t.agent_a')::uuid,
    '!stranger0610:atumplatform.com', '@sam0610:atumplatform.com', '$ev_stranger_1')
)::text, true);
select is((current_setting('t.turn1')::jsonb)->>'status', 'admitted', 'turn 1 admitted');
select is((current_setting('t.turn1')::jsonb)->>'public_bio', 'Public bio only', 'turn 1 carries public_bio from agent_public_access');
select is(
  atum.stranger_turn_check(current_setting('t.alice')::uuid, current_setting('t.agent_a')::uuid,
    '!stranger0610:atumplatform.com', '$ev_stranger_1', ((current_setting('t.turn1')::jsonb)->>'revision')::bigint),
  true,
  'stranger_turn_check true for active turn'
);
select is(
  atum.stranger_turn_complete(current_setting('t.alice')::uuid, current_setting('t.agent_a')::uuid,
    '!stranger0610:atumplatform.com', '$ev_stranger_1', ((current_setting('t.turn1')::jsonb)->>'revision')::bigint,
    'running', null, null)->>'state',
  'running', 'turn 1 transitions to running'
);
select is(
  atum.stranger_turn_complete(current_setting('t.alice')::uuid, current_setting('t.agent_a')::uuid,
    '!stranger0610:atumplatform.com', '$ev_stranger_1', ((current_setting('t.turn1')::jsonb)->>'revision')::bigint,
    'completed', 'Public answer', '{"ok":true}'::jsonb)->>'state',
  'completed', 'turn 1 transitions to completed'
);
select is(
  atum.stranger_turn_complete(current_setting('t.alice')::uuid, current_setting('t.agent_a')::uuid,
    '!stranger0610:atumplatform.com', '$ev_stranger_1', ((current_setting('t.turn1')::jsonb)->>'revision')::bigint,
    'delivered', null, null)->>'state',
  'delivered', 'turn 1 transitions to delivered'
);

-- Turn 3 succeeds (cap=3, including $ev_req_approved + $ev_stranger_1 + $ev_stranger_2); Turn 4 hits daily_cap_exceeded!
select is(
  atum.stranger_turn_admit(current_setting('t.alice')::uuid, current_setting('t.agent_a')::uuid,
    '!stranger0610:atumplatform.com', '@sam0610:atumplatform.com', '$ev_stranger_2')->>'status',
  'admitted', 'turn 3 admitted at daily limit 3'
);
select is(
  atum.stranger_turn_admit(current_setting('t.alice')::uuid, current_setting('t.agent_a')::uuid,
    '!stranger0610:atumplatform.com', '@sam0610:atumplatform.com', '$ev_stranger_3')->>'status',
  'daily_cap_exceeded', 'turn 4 fails closed with daily_cap_exceeded'
);

-- Leaving funded stranger mode (friends or cap=0) bumps hermes_cap_outbox.revision & nulls ceiling.
select atum.agent_public_access_write(current_setting('t.alice')::uuid, current_setting('t.agent_a')::uuid, 4,
  '{"audienceMode":"friends","strangerMonthlyMicroUsd":0}'::jsonb);
select is(
  (select revision from atum_private.hermes_cap_outbox where key_hash = current_setting('t.pool_key')),
  3::bigint,
  'leaving anyone_front_desk bumps hermes_cap_outbox.revision immediately'
);
select is(
  atum.stranger_usage_ceiling(current_setting('t.alice')::uuid, current_setting('t.agent_a')::uuid, current_setting('t.pool_key')),
  null::bigint,
  'stranger_usage_ceiling returns null immediately after leaving anyone_front_desk'
);

-- With a live pool key, readiness requires a sealed credential shape.
update atum_private.hermes_usage_keys set sealed_key = 'v1.' || repeat('x', 16) || '.' || repeat('x', 22) || '.fixture'
 where key_hash = current_setting('t.pool_key');
-- Switch back to anyone_front_desk, then test 1-click block -> no block oracle -> unblock.
select atum.agent_public_access_write(current_setting('t.alice')::uuid, current_setting('t.agent_a')::uuid, 5,
  '{"audienceMode":"anyone_front_desk","strangerMonthlyMicroUsd":5000000}'::jsonb);
select is(
  atum.agent_stranger_block(current_setting('t.alice')::uuid, current_setting('t.agent_a')::uuid,
    current_setting('t.sam_session')::uuid, false)->'session'->>'state',
  'blocked',
  '1-click block sets session state=blocked'
);
select is(
  atum.stranger_turn_check(current_setting('t.alice')::uuid, current_setting('t.agent_a')::uuid,
    '!stranger0610:atumplatform.com', '$ev_stranger_1', ((current_setting('t.turn1')::jsonb)->>'revision')::bigint),
  false,
  'blocked session immediately fails stranger_turn_check'
);
select throws_ok(
  format('select atum.public_agent_start_context(%L::uuid, null, %L, null)',
    current_setting('t.sam'), '@agent-0610aaaa000000000001:atumplatform.com'),
  '42501', 'public_agent_unavailable',
  'blocked stranger gets generic public_agent_unavailable (no block oracle)'
);
select is(
  atum.matrix_agent_owner_attribution(current_setting('t.sam')::uuid,
    array['@agent-0610aaaa000000000001:atumplatform.com']),
  '{}'::jsonb,
  'blocked stranger session is removed from matrix_agent_owner_attribution'
);
select ok(
  not (atum.invite_guard_stranger_rooms() ? '!stranger0610:atumplatform.com'),
  'P1-5: blocked stranger room is removed from invite_guard_stranger_rooms'
);
select is(
  (atum.agent_stranger_unblock(current_setting('t.alice')::uuid, current_setting('t.agent_a')::uuid,
    current_setting('t.sam_session')::uuid)->>'removedCount')::int,
  1,
  'unblock removes block row'
);
select is(
  (select state from atum_private.stranger_sessions where id = current_setting('t.sam_session')::uuid),
  'blocked',
  'unblock does NOT auto-reopen old room'
);

-- 8. Axis 2 hardening: fundingReady (G2-3), peerOwnerDisplayName & peer_bot_room_update (G2-5).
select is(
  (atum.peer_bot_funding_status(current_setting('t.alice')::uuid)->>'fundingReady')::boolean,
  false,
  'G2-3: owner without an owner chat key reports fundingReady=false'
);
select set_config('t.pb_prop', (
  atum.peer_bot_room_propose(
    current_setting('t.alice')::uuid, current_setting('t.agent_a2')::uuid,
    '!pb0610:atumplatform.com', '@bob0610:atumplatform.com',
    '@agent-0610bbbb000000000003:atumplatform.com', 20, 3::smallint, 'Alice initial', 'req-0610-pb'
  )
)::text, true);
select is((current_setting('t.pb_prop')::jsonb)->>'peerOwnerDisplayName', 'bob0610', 'G2-5: propose projects peerOwnerDisplayName');
select is(((current_setting('t.pb_prop')::jsonb)->>'fundingReady')::boolean, false, 'G2-3: propose projects fundingReady');

select atum.peer_bot_room_accept(
  current_setting('t.bob')::uuid, current_setting('t.agent_b')::uuid,
  '!pb0610:atumplatform.com', 15, 'Bob private scope'
);
select set_config('t.pb_upd', (
  atum.peer_bot_room_update(
    current_setting('t.alice')::uuid, current_setting('t.agent_a2')::uuid,
    '!pb0610:atumplatform.com', 42, 'Alice updated scope', false
  )
)::text, true);
select is(((current_setting('t.pb_upd')::jsonb)->>'dailyTurns')::int, 42, 'G2-5: PATCH updates initiator dailyTurns');
select is((current_setting('t.pb_upd')::jsonb)->>'myScope', 'Alice updated scope', 'G2-5: PATCH updates initiator scope');
select is(
  (select daily_turns from atum_private.matrix_group_room_policies
    where owner = current_setting('t.alice')::uuid and room = '!pb0610:atumplatform.com'),
  42,
  'G2-5: PATCH mirrors updated dailyTurns into matrix_group_room_policies'
);
select ok(
  (current_setting('t.pb_upd')::text not like '%Bob private scope%'),
  'G2-5: PATCH response never leaks peer scope'
);

-- 9. G2-2: Assistant retirement auto-revokes peer_bot_rooms, disables guest_contacts, resets agent_public_access, pauses stranger_sessions.
select atum.agent_public_access_write(current_setting('t.alice')::uuid, current_setting('t.agent_a2')::uuid, 0,
  '{"audienceMode":"anyone_requests","publicDiscoverable":true}'::jsonb);
select atum.guest_contact_set(current_setting('t.alice')::uuid, current_setting('t.agent_a2')::uuid,
  '@fiona0610:atumplatform.com', '!friend_a2_0610:atumplatform.com', true, 1000000);
select atum.public_agent_start_bind(current_setting('t.sam')::uuid, current_setting('t.agent_a2')::uuid,
  '!stranger_a2_0610:atumplatform.com', 'Hi A2');

update atum.assistants set status = 'retired'
 where owner_principal = current_setting('t.alice')::uuid
   and principal = current_setting('t.agent_a2')::uuid;

select is(
  (select initiator_state from atum_private.peer_bot_rooms where room = '!pb0610:atumplatform.com'),
  'revoked',
  'G2-2: retiring assistant auto-revokes active peer_bot_rooms'
);
select is(
  (select enabled from atum_private.guest_contacts
    where agent = current_setting('t.agent_a2')::uuid and mxid = '@fiona0610:atumplatform.com'),
  false,
  'G2-2: retiring assistant disables guest_contacts'
);
select is(
  (select audience_mode from atum_private.agent_public_access where agent = current_setting('t.agent_a2')::uuid),
  'only_me',
  'G2-2: retiring assistant resets agent_public_access to only_me'
);
select is(
  (select state from atum_private.stranger_sessions where room = '!stranger_a2_0610:atumplatform.com'),
  'paused',
  'G2-2: retiring assistant revokes/pauses pending stranger_sessions'
);

-- 10. G2-1: Full account deletion erasure cleans stranger tables & rate limits without breaking immutable peer_bot_consent_events.
update atum_private.hermes_usage_keys
   set state = state || '{"final":true,"provider_disabled":true,"write_state":"idle"}'::jsonb,
       retired_at = clock_timestamp(),
       account_deletion_verified_at = clock_timestamp() + interval '1 second'
 where payer = current_setting('t.alice')::uuid;

select set_config('t.del_req', gen_random_uuid()::text, true);
insert into atum_private.account_deletion_requests(id, principal, idempotency_key, body_digest, recovery_bearer_hash,
  status_token_hash, mas_subject, completes_by, apple_code_presented)
values (current_setting('t.del_req')::uuid, current_setting('t.alice')::uuid, 'erasure-0610',
  repeat('1', 64), repeat('2', 64), repeat('3', 64), 'Alice0610', clock_timestamp() + interval '29 days', false);
update atum.principals set state = 'deleting' where id = current_setting('t.alice')::uuid;
select atum.account_deletion_confirm_lock(current_setting('t.del_req')::uuid, repeat('3', 64));
insert into atum_private.account_deletion_steps(request, system, ordinal, state)
select current_setting('t.del_req')::uuid, s, o, case when s = 'principal' then 'running' else 'done' end
from unnest(array['turns_and_cloud', 'apps_and_agents', 'drive', 'knowledge', 'storage', 'commerce',
  'apple_and_google', 'matrix', 'telemetry', 'principal']) with ordinality t(s, o);
delete from atum_private.matrix_group_room_policies where owner = current_setting('t.alice')::uuid;
select set_config('t.del_prep', atum_private.account_deletion_operator_prepare(
  current_setting('t.del_req')::uuid, 'ops.erasure.test')::text, true);
select atum_private.account_deletion_operator_shutdown(
  current_setting('t.del_req')::uuid, 'ops.erasure.test', current_setting('t.del_prep')::jsonb,
  '{"drained":true,"stopped":true,"credentialsRevoked":true,"storageFenced":true,"workspaceReconciled":true}');

set local session authorization account_deletion_verifier;
select atum_private.account_deletion_attest_legacy(
  current_setting('t.del_req')::uuid, current_setting('t.alice')::uuid, null, null, repeat('f', 64));
reset session authorization;
set local session authorization account_deletion_operator;
select atum_private.account_deletion_operator_legacy(
  current_setting('t.del_req')::uuid, 'ops.erasure.test', null, null);
reset session authorization;

select lives_ok($$select atum_private.account_deletion_erase_principal(
  current_setting('t.del_req')::uuid, current_setting('t.alice')::uuid, 'ops.erasure.test')$$,
  'G2-1: account_deletion_erase_principal succeeds cleanly with stranger & peer-bot state'
);
select is((select count(*)::int from atum_private.agent_public_access where owner = current_setting('t.alice')::uuid), 0,
  'G2-1: agent_public_access erased');
select is((select count(*)::int from atum_private.stranger_sessions where owner = current_setting('t.alice')::uuid), 0,
  'G2-1: stranger_sessions erased');
select is((select count(*)::int from atum_private.stranger_events where agent = current_setting('t.agent_a')::uuid), 0,
  'G2-1: stranger_events erased');
select is((select count(*)::int from atum_private.agent_stranger_blocks where owner = current_setting('t.alice')::uuid), 0,
  'G2-1: agent_stranger_blocks erased');

select ledger.topup(current_setting('t.bob')::uuid, 10000000, 'topup-0610-bob', '0610-fund-bob');
-- 11. P1-3: Departing promoted visitor erasure cleans promoted guest_contacts, guest_events, guest_declines, and bumps owner guest outbox.
select atum.agent_public_access_write(current_setting('t.bob')::uuid, current_setting('t.agent_b')::uuid, 0,
  '{"audienceMode":"anyone_requests","publicDiscoverable":true}'::jsonb);
select set_config('t.bob_sam_session', (
  atum.public_agent_start_bind(current_setting('t.sam')::uuid, current_setting('t.agent_b')::uuid,
    '!stranger_b_0610:atumplatform.com', 'Promote me Bob')->>'sessionId'
), true);
select set_config('t.bob_sam_guest_id', (
  atum.agent_stranger_approve(current_setting('t.bob')::uuid, current_setting('t.agent_b')::uuid,
    current_setting('t.bob_sam_session')::uuid, true, 1000000)->'guestContact'->>'id'
), true);
insert into atum_private.guest_events(agent, room, event, contact, revision, state, result)
values (
  current_setting('t.agent_b')::uuid, '!stranger_b_0610:atumplatform.com', '$ev_promoted_guest_1',
  current_setting('t.bob_sam_guest_id')::uuid, 1, 'delivered', 'Promoted reply'
);
insert into atum_private.guest_declines(agent, room, sender)
values (current_setting('t.agent_b')::uuid, '!stranger_b_0610:atumplatform.com', '@sam0610:atumplatform.com');
insert into atum_private.hermes_usage_keys(key_hash, payer, agent, audience_type, audience_scope_id, state, purpose, guest_model)
values (
  repeat('b', 64), current_setting('t.bob')::uuid, current_setting('t.agent_b')::uuid,
  'guest', current_setting('t.bob_sam_guest_id')::uuid,
  '{"final":false,"provider_disabled":false,"disable_reason":null,"applied_limit":1000000,"settled":0}'::jsonb,
  'chat', 'openai/gpt-6-luna'
);
insert into atum_private.hermes_cap_outbox(key_hash, payer, audience_type, audience_scope_id, revision, delivered)
values (repeat('b', 64), current_setting('t.bob')::uuid, 'guest', current_setting('t.bob_sam_guest_id')::uuid, 1, 1);

select set_config('t.sam_del_req', gen_random_uuid()::text, true);
insert into atum_private.account_deletion_requests(id, principal, idempotency_key, body_digest, recovery_bearer_hash,
  status_token_hash, mas_subject, completes_by, apple_code_presented)
values (current_setting('t.sam_del_req')::uuid, current_setting('t.sam')::uuid, 'erasure-sam-0610',
  repeat('4', 64), repeat('5', 64), repeat('6', 64), 'Sam0610', clock_timestamp() + interval '29 days', false);
update atum.principals set state = 'deleting' where id = current_setting('t.sam')::uuid;
select atum.account_deletion_confirm_lock(current_setting('t.sam_del_req')::uuid, repeat('6', 64));
insert into atum_private.account_deletion_steps(request, system, ordinal, state)
select current_setting('t.sam_del_req')::uuid, s, o, case when s = 'principal' then 'running' else 'done' end
from unnest(array['turns_and_cloud', 'apps_and_agents', 'drive', 'knowledge', 'storage', 'commerce',
  'apple_and_google', 'matrix', 'telemetry', 'principal']) with ordinality t(s, o);
select set_config('t.sam_del_prep', atum_private.account_deletion_operator_prepare(
  current_setting('t.sam_del_req')::uuid, 'ops.erasure.test')::text, true);
select atum_private.account_deletion_operator_shutdown(
  current_setting('t.sam_del_req')::uuid, 'ops.erasure.test', current_setting('t.sam_del_prep')::jsonb,
  '{"drained":true,"stopped":true,"credentialsRevoked":true,"storageFenced":true,"workspaceReconciled":true}');

set local session authorization account_deletion_verifier;
select atum_private.account_deletion_attest_legacy(
  current_setting('t.sam_del_req')::uuid, current_setting('t.sam')::uuid, null, null, repeat('e', 64));
reset session authorization;
set local session authorization account_deletion_operator;
select atum_private.account_deletion_operator_legacy(
  current_setting('t.sam_del_req')::uuid, 'ops.erasure.test', null, null);
reset session authorization;

select lives_ok($$select atum_private.account_deletion_erase_principal(
  current_setting('t.sam_del_req')::uuid, current_setting('t.sam')::uuid, 'ops.erasure.test')$$,
  'P1-3: departing promoted visitor erasure succeeds cleanly'
);
select is((select count(*)::int from atum_private.guest_contacts where mxid = '@sam0610:atumplatform.com'), 0,
  'P1-3: promoted visitor guest_contacts row erased');
select is((select count(*)::int from atum_private.guest_events where contact = current_setting('t.bob_sam_guest_id')::uuid), 0,
  'P1-3: promoted visitor guest_events rows erased');
select is((select count(*)::int from atum_private.guest_declines where sender = '@sam0610:atumplatform.com'), 0,
  'P1-3: departing visitor guest_declines rows erased');
select is((select count(*)::int from atum_private.stranger_sessions where visitor_principal = current_setting('t.sam')::uuid), 0,
  'P1-3: departing visitor stranger_sessions rows erased');
select is((select revision from atum_private.hermes_cap_outbox where key_hash = repeat('b', 64)), 2::bigint,
  'P1-3: affected owner guest hermes_cap_outbox bumped so provider key stops immediately');

select * from finish();
rollback;
