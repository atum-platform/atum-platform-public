\set ON_ERROR_STOP on
begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select plan(79);

-- 1. Privilege, RLS, and SECURITY DEFINER invariants (client-trust boundary).
select ok(
  not has_table_privilege('anon', 'atum_private.peer_bot_rooms', 'select')
  and not has_table_privilege('authenticated', 'atum_private.peer_bot_rooms', 'select')
  and not has_table_privilege('authenticated', 'atum_private.peer_bot_rooms', 'insert')
  and not has_table_privilege('authenticated', 'atum_private.peer_bot_rooms', 'update'),
  'client roles have zero table privileges on peer_bot_rooms'
);
select ok(
  not has_table_privilege('anon', 'atum_private.peer_bot_consent_events', 'select')
  and not has_table_privilege('authenticated', 'atum_private.peer_bot_consent_events', 'insert')
  and not has_table_privilege('authenticated', 'atum_private.peer_bot_consent_events', 'delete'),
  'client roles have zero table privileges on peer_bot_consent_events'
);
select ok(
  not has_function_privilege('anon', 'atum.peer_bot_room_propose(uuid,uuid,text,text,text,integer,smallint,text,text)', 'execute')
  and not has_function_privilege('authenticated', 'atum.peer_bot_room_propose(uuid,uuid,text,text,text,integer,smallint,text,text)', 'execute')
  and has_function_privilege('service_role', 'atum.peer_bot_room_propose(uuid,uuid,text,text,text,integer,smallint,text,text)', 'execute'),
  'peer_bot_room_propose is service_role only'
);
select ok(
  not has_function_privilege('anon', 'atum.peer_bot_room_accept(uuid,uuid,text,integer,text)', 'execute')
  and not has_function_privilege('authenticated', 'atum.peer_bot_room_accept(uuid,uuid,text,integer,text)', 'execute')
  and has_function_privilege('service_role', 'atum.peer_bot_room_accept(uuid,uuid,text,integer,text)', 'execute'),
  'peer_bot_room_accept is service_role only'
);
select ok(
  not has_function_privilege('anon', 'atum.peer_bot_room_revoke(uuid,uuid,text)', 'execute')
  and not has_function_privilege('authenticated', 'atum.peer_bot_room_revoke(uuid,uuid,text)', 'execute')
  and has_function_privilege('service_role', 'atum.peer_bot_room_revoke(uuid,uuid,text)', 'execute'),
  'peer_bot_room_revoke is service_role only'
);
select ok(
  not has_function_privilege('anon', 'atum.peer_bot_room_list(uuid,uuid)', 'execute')
  and not has_function_privilege('authenticated', 'atum.peer_bot_room_list(uuid,uuid)', 'execute')
  and has_function_privilege('service_role', 'atum.peer_bot_room_list(uuid,uuid)', 'execute'),
  'peer_bot_room_list is service_role only'
);
select ok(
  not has_function_privilege('anon', 'atum.peer_bot_room_classify(uuid,uuid,text)', 'execute')
  and not has_function_privilege('authenticated', 'atum.peer_bot_room_classify(uuid,uuid,text)', 'execute')
  and has_function_privilege('service_role', 'atum.peer_bot_room_classify(uuid,uuid,text)', 'execute'),
  'peer_bot_room_classify is revoked from client roles'
);
select ok(
  not has_function_privilege('anon', 'atum.peer_bot_turn_admit(uuid,uuid,text,text,text)', 'execute')
  and not has_function_privilege('authenticated', 'atum.peer_bot_turn_admit(uuid,uuid,text,text,text)', 'execute')
  and has_function_privilege('service_role', 'atum.peer_bot_turn_admit(uuid,uuid,text,text,text)', 'execute'),
  'peer_bot_turn_admit is revoked from client roles'
);
select ok(
  not has_function_privilege('anon', 'atum.peer_bot_turn_check(uuid,uuid,text,text,bigint)', 'execute')
  and not has_function_privilege('authenticated', 'atum.peer_bot_turn_check(uuid,uuid,text,text,bigint)', 'execute')
  and has_function_privilege('service_role', 'atum.peer_bot_turn_check(uuid,uuid,text,text,bigint)', 'execute'),
  'peer_bot_turn_check is revoked from client roles'
);
select ok(
  not has_function_privilege('anon', 'atum.peer_bot_turn_complete(uuid,uuid,text,text,bigint,text,text,jsonb,text,boolean)', 'execute')
  and not has_function_privilege('authenticated', 'atum.peer_bot_turn_complete(uuid,uuid,text,text,bigint,text,text,jsonb,text,boolean)', 'execute')
  and has_function_privilege('service_role', 'atum.peer_bot_turn_complete(uuid,uuid,text,text,bigint,text,text,jsonb,text,boolean)', 'execute'),
  'peer_bot_turn_complete is revoked from client roles'
);
select ok(
  (select bool_and(prosecdef and proconfig @> array['search_path=pg_catalog, pg_temp'])
     from pg_proc
    where oid in (
      'atum.peer_bot_propose_context(uuid,uuid,text,text,text,integer,smallint,text)'::regprocedure,
      'atum.peer_bot_accept_context(uuid,uuid,text)'::regprocedure,
      'atum.peer_bot_room_propose(uuid,uuid,text,text,text,integer,smallint,text,text)'::regprocedure,
      'atum.peer_bot_room_accept(uuid,uuid,text,integer,text)'::regprocedure,
      'atum.peer_bot_room_revoke(uuid,uuid,text)'::regprocedure,
      'atum.peer_bot_room_list(uuid,uuid)'::regprocedure,
      'atum.peer_bot_room_classify(uuid,uuid,text)'::regprocedure,
      'atum.peer_bot_turn_admit(uuid,uuid,text,text,text)'::regprocedure,
      'atum.peer_bot_turn_check(uuid,uuid,text,text,bigint)'::regprocedure,
      'atum.peer_bot_turn_complete(uuid,uuid,text,text,bigint,text,text,jsonb,text,boolean)'::regprocedure
    )),
  'all peer_bot RPCs are SECURITY DEFINER with tight pg_catalog, pg_temp search_path'
);

-- Seed Alice + Agent A, Bob + Agent B + Agent B2, Charlie (stranger).
select set_config('t.issuer', 'https://auth.atumplatform.com/', true);
select set_config('t.alice_mxid', '@alice0602:atumplatform.com', true);
select set_config('t.bob_mxid', '@bob0602:atumplatform.com', true);
select set_config('t.charlie_mxid', '@charlie0602:atumplatform.com', true);
select set_config('t.agent_a_mxid', '@agent-0602aaaa000000000001:atumplatform.com', true);
select set_config('t.agent_b_mxid', '@agent-0602bbbb000000000002:atumplatform.com', true);
select set_config('t.agent_b2_mxid', '@agent-0602bbbb000000000003:atumplatform.com', true);
select set_config('t.room', '!peer0602:atumplatform.com', true);
select set_config('t.room_cap', '!peercap0602:atumplatform.com', true);

select set_config('t.alice', atum.matrix_resolve_principal(current_setting('t.issuer'), 'Alice0602')->>'principal', true);
select set_config('t.bob', atum.matrix_resolve_principal(current_setting('t.issuer'), 'Bob0602')->>'principal', true);
select set_config('t.charlie', atum.matrix_resolve_principal(current_setting('t.issuer'), 'Charlie0602')->>'principal', true);
select set_config('t.agent_a', atum.matrix_assign_agent(current_setting('t.alice')::uuid, current_setting('t.issuer'),
  'AliceAgent0602', current_setting('t.agent_a_mxid'))::text, true);
select set_config('t.agent_b', atum.matrix_assign_agent(current_setting('t.bob')::uuid, current_setting('t.issuer'),
  'BobAgent0602', current_setting('t.agent_b_mxid'))::text, true);
select set_config(
  't.agent_b2_mxid',
  '@' || (atum.matrix_agent_create_begin(
    current_setting('t.bob')::uuid,
    '06020000-0000-4000-8000-0000000000b2',
    'Bob Second'
  )->>'username') || ':atumplatform.com',
  true
);
select set_config(
  't.agent_b2',
  (atum.matrix_agent_create_finish(
    current_setting('t.bob')::uuid,
    '06020000-0000-4000-8000-0000000000b2',
    current_setting('t.issuer'),
    'BobAgent0602Two',
    current_setting('t.agent_b2_mxid')
  )->'agent'->>'principal'),
  true
);

select atum.matrix_human_user_record(current_setting('t.alice')::uuid, current_setting('t.issuer'), 'Alice0602', current_setting('t.alice_mxid'));
select atum.matrix_human_user_record(current_setting('t.bob')::uuid, current_setting('t.issuer'), 'Bob0602', current_setting('t.bob_mxid'));
select atum.matrix_human_user_record(current_setting('t.charlie')::uuid, current_setting('t.issuer'), 'Charlie0602', current_setting('t.charlie_mxid'));

insert into atum_private.principal_handle_names(principal, display_name, source)
values
  (current_setting('t.alice')::uuid, 'Alice Nguyen', 'matrix_profile'),
  (current_setting('t.bob')::uuid, 'Bob Tran', 'matrix_profile')
on conflict (principal) do update set display_name = excluded.display_name;

insert into atum_private.assistant_definitions(assistant_id, definition)
select id, '{"schema_version":1,"model_alias":"nguyet-thuc","soul":"Helpful","reasoning":null,"skills":[]}'::jsonb
  from atum.assistants where principal in (
    current_setting('t.agent_a')::uuid,
    current_setting('t.agent_b')::uuid,
    current_setting('t.agent_b2')::uuid
  )
on conflict (assistant_id) do nothing;

insert into atum_private.cloud_disclosures(kind, version, active) values ('cloud', 999, true) on conflict do nothing;
insert into atum_private.agent_runtime_hosts values (
  '06020000-0000-4000-8000-000000000001',
  '06020000-0000-4000-8000-000000000002',
  repeat('b', 64)
);
insert into atum_private.agent_runtime_placement_hosts(computer, capacity, enabled, image, home_root, credential_binding)
values ('06020000-0000-4000-8000-000000000001', 6, true, 'image:test', '/owners', 'binding');
select atum.agent_runtime_provision(current_setting('t.alice')::uuid, current_setting('t.agent_a')::uuid);
select atum.agent_runtime_provision(current_setting('t.bob')::uuid, current_setting('t.agent_b')::uuid);
select atum.agent_runtime_provision(current_setting('t.bob')::uuid, current_setting('t.agent_b2')::uuid);
update atum_private.agent_runtime set desired = 'running'
 where owner in (current_setting('t.alice')::uuid, current_setting('t.bob')::uuid);
update atum_private.agent_runtime_placements set state = 'active'
 where owner in (current_setting('t.alice')::uuid, current_setting('t.bob')::uuid);

-- 2. Propose creates pending_peer, mirrors Alice's cap into 0200, supports request_id idempotency, and logs audit.
select set_config('t.proposed', (
  atum.peer_bot_room_propose(
    current_setting('t.alice')::uuid,
    current_setting('t.agent_a')::uuid,
    current_setting('t.room'),
    current_setting('t.bob_mxid'),
    null,
    25,
    3::smallint,
    'ALICE_PRIVATE_SCOPE_SECRET',
    'req-prop-0602'
  )
)::text, true);

select is((current_setting('t.proposed')::jsonb)->>'state', 'pending_peer', 'propose starts in pending_peer');
select is(((current_setting('t.proposed')::jsonb)->>'revision')::bigint, 1::bigint, 'propose starts at revision 1');
select is(
  (select daily_turns from atum_private.matrix_group_room_policies
    where owner = current_setting('t.alice')::uuid and room = current_setting('t.room')),
  25,
  'propose mirrors initiator daily_turns into 0200 matrix_group_room_policies'
);
select is(
  (select count(*)::int from atum_private.peer_bot_consent_events
    where room = current_setting('t.room') and action = 'propose' and revision = 1),
  1,
  'propose writes audit event'
);

-- P1-4: idempotent request_id returns existing room without creating a second row; param mismatch raises 23505.
select is(
  (atum.peer_bot_room_propose(
    current_setting('t.alice')::uuid, current_setting('t.agent_a')::uuid,
    '!duplicate-room:atumplatform.com', current_setting('t.bob_mxid'),
    null, 25, 3::smallint, 'ALICE_PRIVATE_SCOPE_SECRET', 'req-prop-0602'
  ))->>'room',
  current_setting('t.room'),
  'duplicate request_id with matching params returns original room'
);
select throws_ok(
  format('select atum.peer_bot_propose_context(%L::uuid, %L::uuid, %L, null, %L, 99, 3::smallint, %L)',
    current_setting('t.alice'), current_setting('t.agent_a'), current_setting('t.bob_mxid'),
    'req-prop-0602', 'ALICE_PRIVATE_SCOPE_SECRET'),
  '23505', 'matrix_conflict',
  'duplicate request_id with mismatched daily_turns raises 23505 matrix_conflict'
);

-- P0-1: peer_bot_room_classify classifies pending rooms as true and unrelated rooms as false.
select is(
  atum.peer_bot_room_classify(current_setting('t.alice')::uuid, current_setting('t.agent_a')::uuid, current_setting('t.room')),
  true,
  'peer_bot_room_classify returns true for initiator on pending room'
);
select is(
  atum.peer_bot_room_classify(current_setting('t.alice')::uuid, current_setting('t.agent_a')::uuid, '!ordinary:atumplatform.com'),
  false,
  'peer_bot_room_classify returns false for ordinary non-peer-bot room'
);

-- Append-only consent audit log rejects UPDATE and DELETE.
select throws_ok(
  format('update atum_private.peer_bot_consent_events set action = %L where room = %L', 'revoke', current_setting('t.room')),
  '55000', 'peer_bot_audit_immutable',
  'peer_bot_consent_events rejects UPDATE'
);
select throws_ok(
  format('delete from atum_private.peer_bot_consent_events where room = %L', current_setting('t.room')),
  '55000', 'peer_bot_audit_immutable',
  'peer_bot_consent_events rejects DELETE'
);

-- Attribution resolves Alice's assistant for Bob (pending peer) and hides it from Charlie (stranger).
select is(
  atum.matrix_agent_owner_attribution(current_setting('t.bob')::uuid, array[current_setting('t.agent_a_mxid')])
    ->current_setting('t.agent_a_mxid')->>'ownerDisplayName',
  'Alice Nguyen',
  'pending peer Bob resolves initiator assistant attribution'
);
select is(
  atum.matrix_agent_owner_attribution(current_setting('t.charlie')::uuid, array[current_setting('t.agent_a_mxid')]),
  '{}'::jsonb,
  'stranger Charlie cannot enumerate peer-bot assistant attribution'
);

-- 3. Bilateral consent gate: pending room refuses BOTH bots.
select is(
  atum.peer_bot_turn_admit(
    current_setting('t.alice')::uuid, current_setting('t.agent_a')::uuid,
    current_setting('t.room'), current_setting('t.alice_mxid'), '$pending_a'
  ),
  null::jsonb,
  'pending room refuses initiator bot'
);
select is(
  atum.peer_bot_turn_admit(
    current_setting('t.bob')::uuid, current_setting('t.agent_b')::uuid,
    current_setting('t.room'), current_setting('t.bob_mxid'), '$pending_b'
  ),
  null::jsonb,
  'pending room refuses peer bot'
);

-- Foreign owner cannot accept.
select throws_ok(
  format('select atum.peer_bot_room_accept(%L::uuid, %L::uuid, %L, 20, %L)',
    current_setting('t.charlie'), current_setting('t.agent_b'), current_setting('t.room'), 'nope'),
  'P0001', 'matrix_denied',
  'stranger cannot accept peer-bot room'
);

-- P1-2: peer_bot_accept_context atomically reserves peer_agent while staying pending, blocking a second bot.
select is(
  (atum.peer_bot_accept_context(current_setting('t.bob')::uuid, current_setting('t.agent_b')::uuid, current_setting('t.room')))->>'peerAgentMxid',
  current_setting('t.agent_b_mxid'),
  'peer_bot_accept_context reserves peer_agent atomically'
);
select is(
  (select peer_state from atum_private.peer_bot_rooms where room = current_setting('t.room')),
  'pending',
  'peer_bot_accept_context keeps peer_state pending until finalize'
);
select throws_ok(
  format('select atum.peer_bot_accept_context(%L::uuid, %L::uuid, %L)',
    current_setting('t.bob'), current_setting('t.agent_b2'), current_setting('t.room')),
  '23505', 'matrix_conflict',
  'concurrent accept with second assistant is refused with 23505 matrix_conflict'
);

-- P1-4 (a): Unpinned proposal replayed with NULL after peer_bot_accept_context reserved peer_agent succeeds cleanly.
select is(
  (atum.peer_bot_propose_context(
    current_setting('t.alice')::uuid, current_setting('t.agent_a')::uuid,
    current_setting('t.bob_mxid'), null, 'req-prop-0602', 25, 3::smallint, 'ALICE_PRIVATE_SCOPE_SECRET'
  ))->'existingProposal'->>'room',
  current_setting('t.room'),
  'P1-4(a): peer_bot_propose_context replays unpinned request_id cleanly even after peer_agent reservation'
);
select is(
  (atum.peer_bot_room_propose(
    current_setting('t.alice')::uuid, current_setting('t.agent_a')::uuid,
    '!discard-after-reserve:atumplatform.com', current_setting('t.bob_mxid'), null, 25, 3::smallint, 'ALICE_PRIVATE_SCOPE_SECRET', 'req-prop-0602'
  ))->>'room',
  current_setting('t.room'),
  'P1-4(a): peer_bot_room_propose replays unpinned request_id cleanly after peer_agent reservation'
);

-- 4. Bob accepts -> active, revision 2, mirrors Bob's cap, idempotent retry, scope stays owner-private.
select set_config('t.accepted', (
  atum.peer_bot_room_accept(
    current_setting('t.bob')::uuid,
    current_setting('t.agent_b')::uuid,
    current_setting('t.room'),
    30,
    'BOB_PRIVATE_SCOPE_SECRET'
  )
)::text, true);

-- P1-4 (b): Originally-omitted proposal replayed after activation with explicit peer_agent raises 23505 matrix_conflict.
select throws_ok(
  format('select atum.peer_bot_propose_context(%L::uuid, %L::uuid, %L, %L, %L, 25, 3::smallint, %L)',
    current_setting('t.alice'), current_setting('t.agent_a'),
    current_setting('t.bob_mxid'), current_setting('t.agent_b_mxid'), 'req-prop-0602', 'ALICE_PRIVATE_SCOPE_SECRET'),
  '23505', 'matrix_conflict',
  'P1-4(b): unpinned proposal replayed with explicit peer_agent after activation raises 23505 matrix_conflict'
);

-- P1-4 (c): Proposal explicitly pinning peer_agent rejects NULL replay and accepts matching pinned replay.
select atum.peer_bot_room_propose(
  current_setting('t.alice')::uuid, current_setting('t.agent_a')::uuid,
  '!peerpin0602:atumplatform.com', current_setting('t.bob_mxid'), current_setting('t.agent_b_mxid'),
  20, 3::smallint, null, 'req-pin-0602'
);
select throws_ok(
  format('select atum.peer_bot_propose_context(%L::uuid, %L::uuid, %L, null, %L, 20, 3::smallint, null)',
    current_setting('t.alice'), current_setting('t.agent_a'), current_setting('t.bob_mxid'), 'req-pin-0602'),
  '23505', 'matrix_conflict',
  'P1-4(c): pinned proposal replayed with NULL peer_agent raises 23505 matrix_conflict'
);
select is(
  (atum.peer_bot_propose_context(
    current_setting('t.alice')::uuid, current_setting('t.agent_a')::uuid,
    current_setting('t.bob_mxid'), current_setting('t.agent_b_mxid'), 'req-pin-0602', 20, 3::smallint, null
  ))->'existingProposal'->>'room',
  '!peerpin0602:atumplatform.com',
  'P1-4(c): pinned proposal replayed with matching peer_agent returns existing proposal'
);
select atum.peer_bot_room_revoke(
  current_setting('t.alice')::uuid, current_setting('t.agent_a')::uuid, '!peerpin0602:atumplatform.com'
);

select is((current_setting('t.accepted')::jsonb)->>'state', 'active', 'accept activates peer-bot room');
select is(((current_setting('t.accepted')::jsonb)->>'revision')::bigint, 2::bigint, 'accept bumps revision to 2');
select is(
  ((atum.peer_bot_room_accept(
    current_setting('t.bob')::uuid, current_setting('t.agent_b')::uuid,
    current_setting('t.room'), 30, 'BOB_PRIVATE_SCOPE_SECRET'
  ))->>'revision')::bigint,
  2::bigint,
  'idempotent accept retry preserves revision 2'
);
select is(
  (select daily_turns from atum_private.matrix_group_room_policies
    where owner = current_setting('t.bob')::uuid and room = current_setting('t.room')),
  30,
  'accept mirrors peer daily_turns into 0200 matrix_group_room_policies'
);
select ok(
  (atum.peer_bot_room_list(current_setting('t.alice')::uuid, current_setting('t.agent_a')::uuid)::text like '%ALICE_PRIVATE_SCOPE_SECRET%')
  and (atum.peer_bot_room_list(current_setting('t.alice')::uuid, current_setting('t.agent_a')::uuid)::text not like '%BOB_PRIVATE_SCOPE_SECRET%'),
  'Alice list returns only myScope and never leaks peer_scope'
);
select ok(
  (atum.peer_bot_room_list(current_setting('t.bob')::uuid, current_setting('t.agent_b')::uuid)::text like '%BOB_PRIVATE_SCOPE_SECRET%')
  and (atum.peer_bot_room_list(current_setting('t.bob')::uuid, current_setting('t.agent_b')::uuid)::text not like '%ALICE_PRIVATE_SCOPE_SECRET%'),
  'Bob list returns only myScope and never leaks initiator_scope'
);

-- 5. Executor nullable ONLY for peer_bot; meeting, shared, AND group_mode IS NULL still forbid null executor & peer_bot fields (P2-1).
select throws_ok(
  format(
    'insert into atum.matrix_invocations(room,event,agent,owner,executor,request_hash,sender_device,agent_device,fence,state,expires_at,group_mode,group_origin,group_depth,group_parent) values (%L,%L,%L::uuid,%L::uuid,null,%L,%L,%L,gen_random_uuid(),%L,clock_timestamp()+interval ''1 minute'',%L,%L,0,null)',
    '!meet0602:atumplatform.com', '$m1', current_setting('t.agent_a'), current_setting('t.alice'),
    repeat('0', 64), 'd1', 'd2', 'completed', 'meeting', '$m1'
  ),
  '23514', null,
  'meeting invocations still forbid null executor'
);
select throws_ok(
  format(
    'insert into atum.matrix_invocations(room,event,agent,owner,executor,request_hash,sender_device,agent_device,fence,state,expires_at,group_mode,group_origin,group_depth,group_parent) values (%L,%L,%L::uuid,%L::uuid,null,%L,%L,%L,gen_random_uuid(),%L,clock_timestamp()+interval ''1 minute'',%L,%L,0,null)',
    '!shared0602:atumplatform.com', '$s1', current_setting('t.agent_a'), current_setting('t.alice'),
    repeat('0', 64), 'd1', 'd2', 'completed', 'shared', '$s1'
  ),
  '23514', null,
  'shared invocations still forbid null executor'
);
select throws_ok(
  format(
    'insert into atum.matrix_invocations(room,event,agent,owner,executor,request_hash,sender_device,agent_device,fence,state,expires_at,group_mode,group_origin,group_depth,group_parent) values (%L,%L,%L::uuid,%L::uuid,null,%L,%L,%L,gen_random_uuid(),%L,clock_timestamp()+interval ''1 minute'',null,null,null,null)',
    '!plain0602:atumplatform.com', '$p1', current_setting('t.agent_a'), current_setting('t.alice'),
    repeat('0', 64), 'd1', 'd2', 'completed'
  ),
  '23514', null,
  'group_mode IS NULL still forbids null executor (null-safe P2-1)'
);
select throws_ok(
  format(
    'insert into atum.matrix_invocations(room,event,agent,owner,executor,request_hash,sender_device,agent_device,fence,state,expires_at,group_mode,group_origin,group_depth,group_parent,peer_bot_done) values (%L,%L,%L::uuid,%L::uuid,null,%L,%L,%L,gen_random_uuid(),%L,clock_timestamp()+interval ''1 minute'',null,null,null,null,true)',
    '!plain0602:atumplatform.com', '$p2', current_setting('t.agent_a'), current_setting('t.alice'),
    repeat('0', 64), 'd1', 'd2', 'completed'
  ),
  '23514', null,
  'group_mode IS NULL forbids peer_bot_* columns (null-safe P2-1)'
);

-- 0455 polymorphic trigger regression: non-matrix_invocations tables have no group_mode column
-- and must still raise 55000 runtime_fenced for Hermes runtimes (never 42703 undefined_column).
select throws_ok(
  format(
    'insert into atum.matrix_executors(id,owner,agent,device,operation_id,state) values (%L::uuid,%L::uuid,%L::uuid,%L,%L::uuid,%L)',
    gen_random_uuid(), current_setting('t.alice'), current_setting('t.agent_a'),
    'DEV0602FENCE', gen_random_uuid(), 'creating'
  ),
  '55000', 'runtime_fenced',
  'agent_runtime_old_path_gate fences matrix_executors without reading new.group_mode'
);

-- 6. Cross-owner chain depth 0 -> 1 -> 2 -> 3 succeeds; depth 4 refuses; self-reply refuses; missing parent returns retryable parent_pending.
select set_config('t.d0', (
  atum.peer_bot_turn_admit(
    current_setting('t.alice')::uuid, current_setting('t.agent_a')::uuid,
    current_setting('t.room'), current_setting('t.alice_mxid'), '$human1'
  )
)::text, true);
select is(((current_setting('t.d0')::jsonb)->>'depth')::int, 0, 'human kickoff admits at depth 0');
select is((current_setting('t.d0')::jsonb)->>'origin', '$human1', 'human kickoff sets origin = trigger event');
select is(
  (select executor is null from atum.matrix_invocations
    where room = current_setting('t.room') and event = '$human1' and agent = current_setting('t.agent_a')::uuid),
  true,
  'peer_bot invocation writes canonical matrix_invocations row with executor IS NULL'
);
select is(
  atum.peer_bot_turn_check(current_setting('t.alice')::uuid, current_setting('t.agent_a')::uuid, current_setting('t.room'), '$human1', 2),
  true,
  'peer_bot_turn_check returns true while active at matching revision'
);

-- Complete + deliver depth 0 as $pub0; self-referencing published_event = event is rejected (P0-3).
select is(
  (atum.peer_bot_turn_complete(current_setting('t.alice')::uuid, current_setting('t.agent_a')::uuid,
    current_setting('t.room'), '$human1', 2, 'running', null, null, null, null))->>'state',
  'running',
  'depth 0 transitions to running'
);
select is(
  (atum.peer_bot_turn_complete(current_setting('t.alice')::uuid, current_setting('t.agent_a')::uuid,
    current_setting('t.room'), '$human1', 2, 'completed', 'Slot A: Fri 2pm', '{"kind":"reply"}'::jsonb, null, false))->>'state',
  'completed',
  'depth 0 transitions to completed'
);
select throws_ok(
  format('select atum.peer_bot_turn_complete(%L::uuid, %L::uuid, %L, %L, 2, %L, null, null, %L, false)',
    current_setting('t.alice'), current_setting('t.agent_a'), current_setting('t.room'), '$human1', 'delivered', '$human1'),
  '22023', 'matrix_invalid',
  'peer_bot_turn_complete rejects published_event equal to trigger event (P0-3)'
);
select is(
  (atum.peer_bot_turn_complete(current_setting('t.alice')::uuid, current_setting('t.agent_a')::uuid,
    current_setting('t.room'), '$human1', 2, 'delivered', null, null, '$pub0', false))->>'published_event',
  '$pub0',
  'depth 0 records published_event on delivered'
);

-- Self-reply refused (agent_a cannot reply to its own $pub0).
select is(
  atum.peer_bot_turn_admit(
    current_setting('t.alice')::uuid, current_setting('t.agent_a')::uuid,
    current_setting('t.room'), current_setting('t.agent_a_mxid'), '$pub0'
  ),
  null::jsonb,
  'self-reply is refused'
);

-- P1-1: Unregistered parent event from peer bot returns retryable parent_pending (does not admit or insert a row).
select is(
  (atum.peer_bot_turn_admit(
    current_setting('t.bob')::uuid, current_setting('t.agent_b')::uuid,
    current_setting('t.room'), current_setting('t.agent_a_mxid'), '$uncommitted_parent'
  ))->>'status',
  'parent_pending',
  'missing parent returns retryable parent_pending instead of admitting'
);
select is(
  (select count(*)::int from atum.matrix_invocations
    where room = current_setting('t.room') and event = '$uncommitted_parent'),
  0,
  'parent_pending commits zero invocation rows'
);

-- Depth 1 (agent_b replies to $pub0) -> complete + deliver as $pub1.
select set_config('t.d1', (
  atum.peer_bot_turn_admit(
    current_setting('t.bob')::uuid, current_setting('t.agent_b')::uuid,
    current_setting('t.room'), current_setting('t.agent_a_mxid'), '$pub0'
  )
)::text, true);
select is(((current_setting('t.d1')::jsonb)->>'depth')::int, 1, 'cross-owner hop 1 derives depth=1 from parent_row');
select is((current_setting('t.d1')::jsonb)->>'origin', '$human1', 'cross-owner hop 1 preserves server-derived origin');
select atum.peer_bot_turn_complete(current_setting('t.bob')::uuid, current_setting('t.agent_b')::uuid,
  current_setting('t.room'), '$pub0', 2, 'completed', 'Slot B: Fri 3pm', '{"kind":"reply"}'::jsonb, null, false);
select atum.peer_bot_turn_complete(current_setting('t.bob')::uuid, current_setting('t.agent_b')::uuid,
  current_setting('t.room'), '$pub0', 2, 'delivered', null, null, '$pub1', false);

-- Depth 2 (agent_a replies to $pub1) -> complete + deliver as $pub2.
select set_config('t.d2', (
  atum.peer_bot_turn_admit(
    current_setting('t.alice')::uuid, current_setting('t.agent_a')::uuid,
    current_setting('t.room'), current_setting('t.agent_b_mxid'), '$pub1'
  )
)::text, true);
select is(((current_setting('t.d2')::jsonb)->>'depth')::int, 2, 'cross-owner hop 2 derives depth=2');
select atum.peer_bot_turn_complete(current_setting('t.alice')::uuid, current_setting('t.agent_a')::uuid,
  current_setting('t.room'), '$pub1', 2, 'completed', 'Fri 3pm works', '{"kind":"reply"}'::jsonb, null, false);
-- P0-3: UNIQUE partial index rejects duplicate (room, published_event) from an earlier turn ($pub0 != $pub1).
select throws_ok(
  format('select atum.peer_bot_turn_complete(%L::uuid, %L::uuid, %L, %L, 2, %L, null, null, %L, false)',
    current_setting('t.alice'), current_setting('t.agent_a'), current_setting('t.room'), '$pub1', 'delivered', '$pub0'),
  '23505', null,
  'unique partial index rejects duplicate (room, published_event)'
);
select atum.peer_bot_turn_complete(current_setting('t.alice')::uuid, current_setting('t.agent_a')::uuid,
  current_setting('t.room'), '$pub1', 2, 'delivered', null, null, '$pub2', false);

-- Depth 3 (agent_b replies to $pub2) -> complete + deliver as $pub3 forces peer_bot_done=true even if p_done=false (P0-3).
select set_config('t.d3', (
  atum.peer_bot_turn_admit(
    current_setting('t.bob')::uuid, current_setting('t.agent_b')::uuid,
    current_setting('t.room'), current_setting('t.agent_a_mxid'), '$pub2'
  )
)::text, true);
select is(((current_setting('t.d3')::jsonb)->>'depth')::int, 3, 'cross-owner hop 3 derives depth=3');
select is(
  ((atum.peer_bot_turn_complete(current_setting('t.bob')::uuid, current_setting('t.agent_b')::uuid,
    current_setting('t.room'), '$pub2', 2, 'completed', 'Confirmed Fri 3pm', '{"kind":"reply"}'::jsonb, null, false))->>'done')::boolean,
  true,
  'depth == max_depth forces peer_bot_done=true in SQL even when p_done=false (P0-3)'
);
select atum.peer_bot_turn_complete(current_setting('t.bob')::uuid, current_setting('t.agent_b')::uuid,
  current_setting('t.room'), '$pub2', 2, 'delivered', null, null, '$pub3', false);

-- Depth 4 refused!
select is(
  atum.peer_bot_turn_admit(
    current_setting('t.alice')::uuid, current_setting('t.agent_a')::uuid,
    current_setting('t.room'), current_setting('t.agent_b_mxid'), '$pub3'
  ),
  null::jsonb,
  'depth 4 exceeds max_depth=3 and is refused'
);

-- 7. Terminal done=true blocks next hop even at depth 0 -> 1.
select atum.peer_bot_turn_admit(
  current_setting('t.alice')::uuid, current_setting('t.agent_a')::uuid,
  current_setting('t.room'), current_setting('t.alice_mxid'), '$human_done'
);
select atum.peer_bot_turn_complete(current_setting('t.alice')::uuid, current_setting('t.agent_a')::uuid,
  current_setting('t.room'), '$human_done', 2, 'completed', 'All settled.', '{"kind":"reply"}'::jsonb, null, true);
select atum.peer_bot_turn_complete(current_setting('t.alice')::uuid, current_setting('t.agent_a')::uuid,
  current_setting('t.room'), '$human_done', 2, 'delivered', null, null, '$pub_done', true);
select is(
  atum.peer_bot_turn_admit(
    current_setting('t.bob')::uuid, current_setting('t.agent_b')::uuid,
    current_setting('t.room'), current_setting('t.agent_a_mxid'), '$pub_done'
  ),
  null::jsonb,
  'terminal done=true on parent blocks follow-up hop'
);

-- 8. Stale >10m origin refuses follow-up hop.
select atum.peer_bot_turn_admit(
  current_setting('t.alice')::uuid, current_setting('t.agent_a')::uuid,
  current_setting('t.room'), current_setting('t.alice_mxid'), '$human_stale'
);
select atum.peer_bot_turn_complete(current_setting('t.alice')::uuid, current_setting('t.agent_a')::uuid,
  current_setting('t.room'), '$human_stale', 2, 'completed', 'Early ping', '{"kind":"reply"}'::jsonb, null, false);
select atum.peer_bot_turn_complete(current_setting('t.alice')::uuid, current_setting('t.agent_a')::uuid,
  current_setting('t.room'), '$human_stale', 2, 'delivered', null, null, '$pub_stale', false);
update atum.matrix_invocations
   set created_at = clock_timestamp() - interval '11 minutes'
 where room = current_setting('t.room') and event = '$human_stale' and agent = current_setting('t.agent_a')::uuid;
select is(
  atum.peer_bot_turn_admit(
    current_setting('t.bob')::uuid, current_setting('t.agent_b')::uuid,
    current_setting('t.room'), current_setting('t.agent_a_mxid'), '$pub_stale'
  ),
  null::jsonb,
  'stale >10m origin refuses follow-up hop'
);

-- 9. Origin total cap (< 6 rows across BOTH owners for one group_origin).
select atum.peer_bot_turn_admit(
  current_setting('t.alice')::uuid, current_setting('t.agent_a')::uuid,
  current_setting('t.room'), current_setting('t.alice_mxid'), '$human_origin_cap'
);
select atum.peer_bot_turn_complete(current_setting('t.alice')::uuid, current_setting('t.agent_a')::uuid,
  current_setting('t.room'), '$human_origin_cap', 2, 'completed', 'First', '{"kind":"reply"}'::jsonb, null, false);
select atum.peer_bot_turn_complete(current_setting('t.alice')::uuid, current_setting('t.agent_a')::uuid,
  current_setting('t.room'), '$human_origin_cap', 2, 'delivered', null, null, '$pub_oc0', false);
insert into atum.matrix_invocations(room, event, agent, owner, executor, request_hash, sender_device, agent_device, fence, state, expires_at, group_mode, group_origin, group_depth, group_parent, peer_bot_revision, peer_bot_done)
select current_setting('t.room'), '$oc_extra_' || g,
       case when g % 2 = 0 then current_setting('t.agent_a')::uuid else current_setting('t.agent_b')::uuid end,
       case when g % 2 = 0 then current_setting('t.alice')::uuid else current_setting('t.bob')::uuid end,
       null, repeat('c', 64), 'peer_bot', 'peer_bot', gen_random_uuid(), 'completed', clock_timestamp(),
       'peer_bot', '$human_origin_cap', 1, '$human_origin_cap', 2, false
  from generate_series(1, 5) g;
select is(
  atum.peer_bot_turn_admit(
    current_setting('t.bob')::uuid, current_setting('t.agent_b')::uuid,
    current_setting('t.room'), current_setting('t.agent_a_mxid'), '$pub_oc0'
  ),
  null::jsonb,
  'origin cap (>=6 rows across both owners) refuses additional turns'
);

-- 10. Per-owner daily_turns cap enforced automatically via 0200 matrix_group_claim_cap (PT429 room_cap).
select atum.peer_bot_room_propose(
  current_setting('t.alice')::uuid, current_setting('t.agent_a')::uuid,
  current_setting('t.room_cap'), current_setting('t.bob_mxid'), null, 1, 3::smallint, null, 'req-cap-0602'
);
select atum.peer_bot_room_accept(
  current_setting('t.bob')::uuid, current_setting('t.agent_b')::uuid,
  current_setting('t.room_cap'), 2, null
);
select ok(
  atum.peer_bot_turn_admit(
    current_setting('t.alice')::uuid, current_setting('t.agent_a')::uuid,
    current_setting('t.room_cap'), current_setting('t.alice_mxid'), '$cap1'
  ) is not null,
  'first turn under Alice daily_turns=1 cap succeeds'
);
select throws_ok(
  format('select atum.peer_bot_turn_admit(%L::uuid, %L::uuid, %L, %L, %L)',
    current_setting('t.alice'), current_setting('t.agent_a'), current_setting('t.room_cap'),
    current_setting('t.alice_mxid'), '$cap2'),
  'PT429', 'room_cap',
  'second turn hits 0200 matrix_group_claim_cap PT429 room_cap for Alice'
);
select ok(
  atum.peer_bot_turn_admit(
    current_setting('t.bob')::uuid, current_setting('t.agent_b')::uuid,
    current_setting('t.room_cap'), current_setting('t.bob_mxid'), '$cap_bob1'
  ) is not null,
  'Bob retains his own independent daily_turns cap in the same room'
);

-- 11. Instant unilateral revocation bumps revision once (idempotent on repeat), revokes attribution (P2-2),
-- keeps peer_bot_room_classify=true (P0-1), and blocks BOTH bots immediately.
select set_config('t.revoked', (
  atum.peer_bot_room_revoke(
    current_setting('t.bob')::uuid, current_setting('t.agent_b')::uuid, current_setting('t.room')
  )
)::text, true);
select is((current_setting('t.revoked')::jsonb)->>'state', 'revoked', 'revoke marks room revoked');
select is(((current_setting('t.revoked')::jsonb)->>'revision')::bigint, 3::bigint, 'revoke bumps revision to 3');
select is(
  ((atum.peer_bot_room_revoke(
    current_setting('t.bob')::uuid, current_setting('t.agent_b')::uuid, current_setting('t.room')
  ))->>'revision')::bigint,
  3::bigint,
  'repeated revoke by same owner is idempotent and does not bump revision (P1-3)'
);
select is(
  (select count(*)::int from atum_private.peer_bot_consent_events
    where room = current_setting('t.room') and action = 'revoke'),
  1,
  'repeated revoke appends zero duplicate audit events (P1-3)'
);
select is(
  atum.peer_bot_room_classify(current_setting('t.alice')::uuid, current_setting('t.agent_a')::uuid, current_setting('t.room')),
  true,
  'peer_bot_room_classify still returns true after revoke so owner messages never leak to full-tool Hermes (P0-1)'
);
select atum.peer_bot_room_revoke(
  current_setting('t.bob')::uuid, current_setting('t.agent_b')::uuid, current_setting('t.room_cap')
);
select is(
  atum.matrix_agent_owner_attribution(current_setting('t.bob')::uuid, array[current_setting('t.agent_a_mxid')]),
  '{}'::jsonb,
  'revoked peer-bot room no longer authorizes assistant attribution (P2-2)'
);
select is(
  atum.peer_bot_turn_check(current_setting('t.alice')::uuid, current_setting('t.agent_a')::uuid, current_setting('t.room'), '$human1', 2),
  false,
  'revoke immediately invalidates in-flight peer_bot_turn_check for Alice'
);
select throws_ok(
  format('select atum.peer_bot_turn_complete(%L::uuid, %L::uuid, %L, %L, 2, %L, null, null, %L, false)',
    current_setting('t.alice'), current_setting('t.agent_a'), current_setting('t.room'), '$human1', 'delivered', '$pub_late'),
  'P0001', 'peer_bot_revoked',
  'revoke immediately blocks peer_bot_turn_complete'
);
select is(
  atum.peer_bot_turn_admit(
    current_setting('t.alice')::uuid, current_setting('t.agent_a')::uuid,
    current_setting('t.room'), current_setting('t.alice_mxid'), '$after_revoke_a'
  ),
  null::jsonb,
  'revoke blocks new turns for initiator bot'
);
select is(
  atum.peer_bot_turn_admit(
    current_setting('t.bob')::uuid, current_setting('t.agent_b')::uuid,
    current_setting('t.room'), current_setting('t.bob_mxid'), '$after_revoke_b'
  ),
  null::jsonb,
  'revoke blocks new turns for peer bot'
);

select * from finish();
rollback;
