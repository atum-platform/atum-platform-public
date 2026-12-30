-- Wave W2 follow-up (Migration 0645): Contacts Reach Unblock + Block-Status Read.
-- Verifies privilege matrix (anon/authenticated/public denied, service_role only),
-- input validation, owner isolation & retired/erased lifecycle fences,
-- per-agent vs all-assistants block/unblock semantics (including honest blockedAllAssistants
-- reporting when a global block remains), agent_contact_blocks_list read-back,
-- post-unblock contact reach admissibility, and 0610/0643 non-reopen/non-fabrication parity.
\set ON_ERROR_STOP on
begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select no_plan();

-- ── 1. Privilege matrix, SECURITY DEFINER, search_path & zero table grants ───

select ok(
  not has_table_privilege('anon', 'atum_private.agent_stranger_blocks', 'select,insert,update,delete')
  and not has_table_privilege('authenticated', 'atum_private.agent_stranger_blocks', 'select,insert,update,delete')
  and not has_table_privilege('service_role', 'atum_private.agent_stranger_blocks', 'select,insert,update,delete'),
  'zero direct table grants preserved on atum_private.agent_stranger_blocks'
);

select ok(
  p.prosecdef
  and p.proconfig @> array['search_path=pg_catalog, pg_temp']
  and has_function_privilege('service_role', p.oid, 'EXECUTE')
  and not has_function_privilege('public', p.oid, 'EXECUTE')
  and not has_function_privilege('anon', p.oid, 'EXECUTE')
  and not has_function_privilege('authenticated', p.oid, 'EXECUTE')
  and not has_function_privilege('atum_ratelimit_preparer', p.oid, 'EXECUTE')
  and not has_function_privilege('ledger_service', p.oid, 'EXECUTE')
  and not has_function_privilege('atum_drive_ingress', p.oid, 'EXECUTE'),
  f || ' is pinned SECURITY DEFINER service_role-only'
)
from unnest(array[
  'atum.agent_contact_unblock(uuid,uuid,text,boolean)',
  'atum.agent_contact_blocks_list(uuid,uuid)'
]) f
join pg_proc p on p.oid = to_regprocedure(f);

-- Live role denial check: never invoke pgTAP assertions while switched away from postgres.
do $$
declare
  v_role text;
  v_err text;
begin
  foreach v_role in array array['anon', 'authenticated'] loop
    execute format('set local role %I', v_role);
    begin
      perform atum.agent_contact_unblock(gen_random_uuid(), gen_random_uuid(), '@x:atumplatform.com', false);
      v_err := 'unexpected_success';
    exception when insufficient_privilege then
      v_err := '42501';
    end;
    reset role;
    perform set_config('t.priv_unblock_' || v_role, v_err, true);

    execute format('set local role %I', v_role);
    begin
      perform atum.agent_contact_blocks_list(gen_random_uuid(), gen_random_uuid());
      v_err := 'unexpected_success';
    exception when insufficient_privilege then
      v_err := '42501';
    end;
    reset role;
    perform set_config('t.priv_list_' || v_role, v_err, true);
  end loop;
end $$;

select is(current_setting('t.priv_unblock_anon'), '42501', 'anon cannot execute agent_contact_unblock');
select is(current_setting('t.priv_unblock_authenticated'), '42501', 'authenticated cannot execute agent_contact_unblock');
select is(current_setting('t.priv_list_anon'), '42501', 'anon cannot execute agent_contact_blocks_list');
select is(current_setting('t.priv_list_authenticated'), '42501', 'authenticated cannot execute agent_contact_blocks_list');

-- ── 2. Fixtures: Alice (+ A1, A2), Bob (owner with B1), Carol, Dave, Erin ────

select set_config('t.issuer', 'https://auth.atumplatform.com/', true);
select
  (atum.matrix_resolve_principal(current_setting('t.issuer'), 'Alice0645')->>'principal') as alice,
  (atum.matrix_resolve_principal(current_setting('t.issuer'), 'Bob0645')->>'principal') as bob,
  (atum.matrix_resolve_principal(current_setting('t.issuer'), 'Carol0645')->>'principal') as carol,
  (atum.matrix_resolve_principal(current_setting('t.issuer'), 'Dave0645')->>'principal') as dave,
  (atum.matrix_resolve_principal(current_setting('t.issuer'), 'Erin0645')->>'principal') as erin
\gset

select atum.matrix_human_user_record(:'alice', current_setting('t.issuer'), 'Alice0645', '@alice0645:atumplatform.com');
select atum.matrix_human_user_record(:'bob', current_setting('t.issuer'), 'Bob0645', '@bob0645:atumplatform.com');
select atum.matrix_human_user_record(:'carol', current_setting('t.issuer'), 'Carol0645', '@carol0645:atumplatform.com');
select atum.matrix_human_user_record(:'dave', current_setting('t.issuer'), 'Dave0645', '@dave0645:atumplatform.com');
select atum.matrix_human_user_record(:'erin', current_setting('t.issuer'), 'Erin0645', '@erin0645:atumplatform.com');

select atum.matrix_assign_agent(:'alice', current_setting('t.issuer'), 'AgentA10645', '@agent-0645aaaa000000000001:atumplatform.com') as agent_a1 \gset
select '@' || (atum.matrix_agent_create_begin(
  :'alice', '06450000-0000-4000-8000-0000000000a2', 'Alice Second 0645'
)->>'username') || ':atumplatform.com' as agent_a2_mxid \gset
select (atum.matrix_agent_create_finish(
  :'alice', '06450000-0000-4000-8000-0000000000a2', current_setting('t.issuer'), 'AgentA20645', :'agent_a2_mxid'
)->'agent'->>'principal') as agent_a2 \gset
select atum.matrix_assign_agent(:'bob', current_setting('t.issuer'), 'AgentB10645', '@agent-0645bbbb000000000001:atumplatform.com') as agent_b1 \gset

insert into atum_private.agent_runtime(agent, owner, runtime, computer, state, desired) values
  (:'agent_a1', :'alice', 'hermes', gen_random_uuid(), 'active', 'running'),
  (:'agent_a2', :'alice', 'hermes', gen_random_uuid(), 'active', 'running'),
  (:'agent_b1', :'bob', 'hermes', gen_random_uuid(), 'active', 'running');

-- Observe unblock's own transaction locks before policy writes or block calls take them.
insert into atum_private.guest_contacts(owner, agent, mxid, room, monthly_micro_usd)
values (:'alice', :'agent_a2', '@carol0645:atumplatform.com', '!carol0645:atumplatform.com', 400000);
create temporary view held_contact_locks as
  select (classid::bigint << 32) | objid::bigint as key
    from pg_locks
   where pid = pg_backend_pid() and locktype = 'advisory' and objsubid = 1
     and mode = 'ExclusiveLock' and granted;

select atum.agent_contact_unblock(:'alice', :'agent_a1', '@carol0645:atumplatform.com', false);
select ok(
  hashtextextended('atum.owner-visitor:' || :'alice' || ':' || :'carol', 0) in (select key from held_contact_locks)
  and hashtextextended('atum.agent-public-access:' || :'agent_a1', 0) in (select key from held_contact_locks)
  and hashtextextended('atum.agent-public-access:' || :'agent_a2', 0) not in (select key from held_contact_locks),
  'per-assistant unblock holds the owner-visitor and only the target policy lock'
);
select atum.agent_contact_unblock(:'alice', :'agent_a1', '@carol0645:atumplatform.com', true);
select ok(
  hashtextextended('atum.agent-public-access:' || :'agent_a2', 0) in (select key from held_contact_locks),
  'all-assistants unblock also locks the other matching guest policy as in 0643'
);

-- Fund Alice and enable contacts reach on A1 and A2.
select ledger.topup(:'alice', 100000000, 'topup-0645-1', '0645-fund-alice-1');
select atum.agent_public_access_write(:'alice', :'agent_a1', 0,
  '{"audienceMode":"friends","contactsReach":true,"contactMonthlyMicroUsd":500000,"contactsMonthlyBudgetMicroUsd":5000000}'::jsonb);
select atum.agent_public_access_write(:'alice', :'agent_a2', 0,
  '{"audienceMode":"friends","contactsReach":true,"contactMonthlyMicroUsd":500000,"contactsMonthlyBudgetMicroUsd":5000000}'::jsonb);

-- Add Dave and Erin as manual contacts of Alice.
insert into atum_private.personal_contact_books(owner, revision) values (:'alice', 1) on conflict do nothing;
insert into atum_private.personal_contacts(owner, subject, updated_via, origin) values
  (:'alice', :'dave', 'server', 'manual'),
  (:'alice', :'erin', 'server', 'manual');

-- ── 3. Input validation & owner isolation ────────────────────────────────────

select throws_ok(
  format('select atum.agent_contact_unblock(null, %L::uuid, %L, false)', :'agent_a1', '@carol0645:atumplatform.com'),
  '22023', 'matrix_invalid',
  'null owner rejected in agent_contact_unblock'
);
select throws_ok(
  format('select atum.agent_contact_unblock(%L::uuid, null, %L, false)', :'alice', '@carol0645:atumplatform.com'),
  '22023', 'matrix_invalid',
  'null agent rejected in agent_contact_unblock'
);
select throws_ok(
  format('select atum.agent_contact_unblock(%L::uuid, %L::uuid, %L, false)', :'alice', :'agent_a1', 'not-an-mxid'),
  '22023', 'matrix_invalid',
  'malformed visitorMxid rejected in agent_contact_unblock'
);
select throws_ok(
  format('select atum.agent_contact_unblock(%L::uuid, %L::uuid, %L, false)', :'alice', :'agent_a1', '@agent-0645aaaa000000000001:atumplatform.com'),
  '22023', 'matrix_invalid',
  'agent MXID rejected in agent_contact_unblock'
);
select throws_ok(
  format('select atum.agent_contact_unblock(%L::uuid, %L::uuid, %L, false)', :'alice', :'agent_a1', '@app-moon:atumplatform.com'),
  '22023', 'matrix_invalid',
  'app MXID rejected in agent_contact_unblock'
);
select throws_ok(
  format('select atum.agent_contact_unblock(%L::uuid, %L::uuid, %L, false)', :'alice', :'agent_a1', '@alice0645:atumplatform.com'),
  '22023', 'matrix_invalid',
  'self-unblock rejected in agent_contact_unblock'
);
select throws_ok(
  format('select atum.agent_contact_unblock(%L::uuid, %L::uuid, %L, false)', :'alice', :'agent_a1', '@nobody0645:atumplatform.com'),
  'P0001', 'matrix_not_found',
  'unknown visitorMxid raises matrix_not_found for owner'
);
select throws_ok(
  format('select atum.agent_contact_blocks_list(null, %L::uuid)', :'agent_a1'),
  '22023', 'matrix_invalid',
  'null owner rejected in agent_contact_blocks_list'
);
select throws_ok(
  format('select atum.agent_contact_blocks_list(%L::uuid, null)', :'alice'),
  '22023', 'matrix_invalid',
  'null agent rejected in agent_contact_blocks_list'
);

-- Non-owner rejected (including unknown MXID: zero visitor existence oracle).
select throws_ok(
  format('select atum.agent_contact_unblock(%L::uuid, %L::uuid, %L, false)', :'bob', :'agent_a1', '@carol0645:atumplatform.com'),
  'P0001', 'matrix_denied',
  'non-owner Bob rejected in agent_contact_unblock'
);
select throws_ok(
  format('select atum.agent_contact_unblock(%L::uuid, %L::uuid, %L, false)', :'bob', :'agent_a1', '@nobody0645:atumplatform.com'),
  'P0001', 'matrix_denied',
  'non-owner Bob gets matrix_denied (not matrix_not_found) on unknown MXID'
);
select throws_ok(
  format('select atum.agent_contact_blocks_list(%L::uuid, %L::uuid)', :'bob', :'agent_a1'),
  'P0001', 'matrix_denied',
  'non-owner Bob rejected in agent_contact_blocks_list'
);

-- ── 4. Per-agent vs all-assistants block/unblock & list read-back ────────────

select is(
  atum.agent_contact_blocks_list(:'alice', :'agent_a1'),
  '{"blocks":[]}'::jsonb,
  'fresh assistant has empty contact blocks list'
);

-- Bob also blocks Carol on Bob's assistant B1 to prove cross-owner isolation.
select atum.agent_contact_block(:'bob', :'agent_b1', '@carol0645:atumplatform.com', true);
select is(
  atum.agent_contact_blocks_list(:'alice', :'agent_a1'),
  '{"blocks":[]}'::jsonb,
  'owner isolation: Bob blocking Carol does not appear in Alice blocks list'
);

-- Alice blocks Carol on A1 only (per-assistant).
select atum.agent_contact_block(:'alice', :'agent_a1', '@carol0645:atumplatform.com', false);

select set_config('t.list_a1', atum.agent_contact_blocks_list(:'alice', :'agent_a1')::text, true);
select is(
  jsonb_array_length((current_setting('t.list_a1')::jsonb)->'blocks'),
  1,
  'agent_contact_blocks_list on A1 returns 1 per-assistant block'
);
select ok(
  ((current_setting('t.list_a1')::jsonb)->'blocks'->0)->>'visitorMxid' = '@carol0645:atumplatform.com'
  and ((current_setting('t.list_a1')::jsonb)->'blocks'->0)->>'visitorPrincipal' = :'carol'
  and (((current_setting('t.list_a1')::jsonb)->'blocks'->0)->>'blockAllAssistants')::boolean = false
  and length(coalesce(((current_setting('t.list_a1')::jsonb)->'blocks'->0)->>'blockedAt', '')) > 0,
  'block entry carries visitorMxid, visitorPrincipal, blockAllAssistants=false, and blockedAt'
);
select is(
  atum.agent_contact_blocks_list(:'alice', :'agent_a2'),
  '{"blocks":[]}'::jsonb,
  'per-assistant block on A1 does not appear on A2'
);

-- Per-agent unblock on A2 clears nothing and leaves A1 block intact.
select is(
  atum.agent_contact_unblock(:'alice', :'agent_a2', '@carol0645:atumplatform.com', false),
  jsonb_build_object(
    'blocked', false,
    'unblocked', true,
    'visitorMxid', '@carol0645:atumplatform.com',
    'blockedAllAssistants', false,
    'clearedRows', 0
  ),
  'per-agent unblock on unaffected A2 clears 0 rows'
);
select is(
  jsonb_array_length(atum.agent_contact_blocks_list(:'alice', :'agent_a1')->'blocks'),
  1,
  'per-agent unblock on A2 leaves A1 block untouched'
);

-- Per-agent unblock on A1 clears the row.
select is(
  atum.agent_contact_unblock(:'alice', :'agent_a1', '@carol0645:atumplatform.com', false),
  jsonb_build_object(
    'blocked', false,
    'unblocked', true,
    'visitorMxid', '@carol0645:atumplatform.com',
    'blockedAllAssistants', false,
    'clearedRows', 1
  ),
  'per-agent unblock on A1 clears 1 row and reports unblocked=true'
);
select is(
  atum.agent_contact_blocks_list(:'alice', :'agent_a1'),
  '{"blocks":[]}'::jsonb,
  'A1 blocks list is empty after per-agent unblock'
);

-- Idempotent repeat unblock clears 0 rows and remains unblocked=true.
select is(
  atum.agent_contact_unblock(:'alice', :'agent_a1', '@carol0645:atumplatform.com', false),
  jsonb_build_object(
    'blocked', false,
    'unblocked', true,
    'visitorMxid', '@carol0645:atumplatform.com',
    'blockedAllAssistants', false,
    'clearedRows', 0
  ),
  'idempotent repeat unblock reports clearedRows=0 and unblocked=true'
);

-- Global (all-assistants) block + per-agent block interplay.
select atum.agent_contact_block(:'alice', :'agent_a1', '@carol0645:atumplatform.com', true);
select is(
  jsonb_array_length(atum.agent_contact_blocks_list(:'alice', :'agent_a1')->'blocks'),
  1,
  'global block appears on A1'
);
select is(
  jsonb_array_length(atum.agent_contact_blocks_list(:'alice', :'agent_a2')->'blocks'),
  1,
  'global block appears on A2'
);
select is(
  ((atum.agent_contact_blocks_list(:'alice', :'agent_a2')->'blocks'->0)->>'blockAllAssistants')::boolean,
  true,
  'global block entry reports blockAllAssistants=true'
);

-- Per-agent unblock while global block exists reports blocked=true, unblocked=false, blockedAllAssistants=true.
select is(
  atum.agent_contact_unblock(:'alice', :'agent_a1', '@carol0645:atumplatform.com', false),
  jsonb_build_object(
    'blocked', true,
    'unblocked', false,
    'visitorMxid', '@carol0645:atumplatform.com',
    'blockedAllAssistants', true,
    'clearedRows', 0
  ),
  'per-agent unblock with only global block reports blocked=true and blockedAllAssistants=true honestly'
);

-- Add per-agent rows on A1 and A2 alongside the global row.
select atum.agent_contact_block(:'alice', :'agent_a1', '@carol0645:atumplatform.com', false);
select atum.agent_contact_block(:'alice', :'agent_a2', '@carol0645:atumplatform.com', false);
select is(
  jsonb_array_length(atum.agent_contact_blocks_list(:'alice', :'agent_a1')->'blocks'),
  2,
  'A1 blocks list returns both per-agent and global block rows when both exist'
);

-- Per-agent unblock on A1 removes A1 row (clearedRows=1) while honestly reporting global block still active.
select is(
  atum.agent_contact_unblock(:'alice', :'agent_a1', '@carol0645:atumplatform.com', false),
  jsonb_build_object(
    'blocked', true,
    'unblocked', false,
    'visitorMxid', '@carol0645:atumplatform.com',
    'blockedAllAssistants', true,
    'clearedRows', 1
  ),
  'per-agent unblock clears A1 row while reporting remaining global block honestly'
);

-- All-assistants unblock clears global + A2 per-agent row (2 rows) and does NOT touch Bob's block!
select is(
  atum.agent_contact_unblock(:'alice', :'agent_a1', '@carol0645:atumplatform.com', true),
  jsonb_build_object(
    'blocked', false,
    'unblocked', true,
    'visitorMxid', '@carol0645:atumplatform.com',
    'blockedAllAssistants', false,
    'clearedRows', 2
  ),
  'unblockAllAssistants=true clears both global and remaining per-agent rows for Alice'
);
select is(
  atum.agent_contact_blocks_list(:'alice', :'agent_a1'),
  '{"blocks":[]}'::jsonb,
  'Alice A1 blocks list is empty after unblockAllAssistants=true'
);
select is(
  atum.agent_contact_blocks_list(:'alice', :'agent_a2'),
  '{"blocks":[]}'::jsonb,
  'Alice A2 blocks list is empty after unblockAllAssistants=true'
);
select is(
  jsonb_array_length(atum.agent_contact_blocks_list(:'bob', :'agent_b1')->'blocks'),
  1,
  'owner isolation: Alice unblockAllAssistants does not remove Bob block on Carol'
);

-- ── 5. Post-unblock contact reach admissibility & 0610/0643 parity ───────────

-- 5a. Preemptively blocked manual contact Dave: blocked -> refused; unblocked -> contact reach succeeds!
select atum.agent_contact_block(:'alice', :'agent_a1', '@dave0645:atumplatform.com', false);
select throws_ok(
  format('select atum.public_agent_start_context(%L::uuid, null, null, null, %L)',
    :'dave', '@alice0645:atumplatform.com'),
  '42501', 'public_agent_unavailable',
  'blocked manual contact Dave is refused with public_agent_unavailable'
);
select throws_ok(
  format('select atum.contact_reach_bind(%L::uuid, %L::uuid, %L)',
    :'dave', :'agent_a1', '!dave_blocked_0645:atumplatform.com'),
  '42501', 'public_agent_unavailable',
  'blocked manual contact Dave is refused in contact_reach_bind'
);

select is(
  (atum.agent_contact_unblock(:'alice', :'agent_a1', '@dave0645:atumplatform.com', false)->>'unblocked')::boolean,
  true,
  'unblocking Dave succeeds'
);
select is(
  atum.public_agent_start_context(:'dave', null, null, null, '@alice0645:atumplatform.com')->>'accessKind',
  'contact',
  'post-unblock: Dave is admissible for contact reach in public_agent_start_context'
);
select is(
  atum.contact_reach_bind(:'dave', :'agent_a1', '!dave_unblocked_0645:atumplatform.com')->>'bindAs',
  'contact',
  'post-unblock: Dave succeeds in contact_reach_bind'
);

-- 5b. Previously bound reach contact Erin + blocked stranger session:
-- Unblock clears block row ONLY; does NOT reopen blocked stranger session or fabricate/enable guest grant!
select atum.contact_reach_bind(:'erin', :'agent_a1', '!erin_reach_0645:atumplatform.com');
insert into atum_private.stranger_sessions(owner, agent, visitor_principal, visitor_mxid, room, state, daily_turns_limit)
values (:'alice', :'agent_a1', :'erin', '@erin0645:atumplatform.com', '!erin_stranger_0645:atumplatform.com', 'pending_approval', 5);

select atum.agent_contact_block(:'alice', :'agent_a1', '@erin0645:atumplatform.com', false);
select is(
  (select state from atum_private.stranger_sessions where owner = :'alice' and agent = :'agent_a1' and visitor_principal = :'erin'),
  'blocked',
  'agent_contact_block marks Erin stranger session blocked'
);
select is(
  (select enabled from atum_private.guest_contacts where owner = :'alice' and agent = :'agent_a1' and mxid = '@erin0645:atumplatform.com'),
  false,
  'agent_contact_block disables Erin guest_contacts row'
);

select is(
  (atum.agent_contact_unblock(:'alice', :'agent_a1', '@erin0645:atumplatform.com', false)->>'unblocked')::boolean,
  true,
  'unblocking Erin succeeds'
);
select is(
  (select state from atum_private.stranger_sessions where owner = :'alice' and agent = :'agent_a1' and visitor_principal = :'erin'),
  'blocked',
  '0610 parity: unblock does NOT auto-reopen blocked stranger session'
);
select is(
  (select enabled from atum_private.guest_contacts where owner = :'alice' and agent = :'agent_a1' and mxid = '@erin0645:atumplatform.com'),
  false,
  '0643 parity: unblock does NOT fabricate or auto-enable disabled guest_contacts row'
);
select throws_ok(
  format('select atum.public_agent_start_context(%L::uuid, null, null, null, %L)',
    :'erin', '@alice0645:atumplatform.com'),
  '42501', 'friends_only',
  '0643 parity: post-unblock Erin follows normal 0643 sticky owner-disable policy (friends_only, not block refusal)'
);

-- Owner explicitly re-enabling Erin via guest_contact_bind_intro works with cleared block (ceiling non-null).
select atum.guest_contact_bind_intro(:'alice', :'agent_a1', '@erin0645:atumplatform.com', '!erin_regranted_0645:atumplatform.com', 400000);
select id as erin_guest_id from atum_private.guest_contacts where agent = :'agent_a1' and mxid = '@erin0645:atumplatform.com' \gset
insert into atum_private.hermes_usage_keys(key_hash, payer, agent, audience_type, audience_scope_id, state, purpose, guest_model)
values (repeat('e', 64), :'alice', :'agent_a1', 'guest', :'erin_guest_id', '{"final":false}'::jsonb, 'chat', 'openai/gpt-6-luna');
insert into atum_private.guest_key_months(key_hash, month, baseline)
values (repeat('e', 64), date_trunc('month', clock_timestamp() at time zone 'UTC')::date, 0);
select is(
  atum.guest_usage_ceiling(:'alice', :'agent_a1', :'erin_guest_id', repeat('e', 64)),
  400000::bigint,
  'post-unblock: explicit owner re-grant yields active non-null guest_usage_ceiling'
);

-- ── 6. Retired & non-active lifecycle rejection ──────────────────────────────

update atum.assistants set status = 'retired' where principal = :'agent_a2';
select throws_ok(
  format('select atum.agent_contact_unblock(%L::uuid, %L::uuid, %L, false)', :'alice', :'agent_a2', '@carol0645:atumplatform.com'),
  'P0001', 'matrix_denied',
  'retired assistant rejected in agent_contact_unblock'
);
select throws_ok(
  format('select atum.agent_contact_blocks_list(%L::uuid, %L::uuid)', :'alice', :'agent_a2'),
  'P0001', 'matrix_denied',
  'retired assistant rejected in agent_contact_blocks_list'
);

-- Guard requires an active account_deletion_requests row before transitioning principal state -> deleting.
insert into atum_private.account_deletion_requests(
  id, principal, idempotency_key, body_digest, recovery_bearer_hash,
  status_token_hash, mas_subject, completes_by, apple_code_presented
) values (
  gen_random_uuid(), :'alice', gen_random_uuid()::text, repeat('1', 64), repeat('2', 64),
  repeat('3', 64), 'Alice0645', clock_timestamp() + interval '29 days', false
);
update atum.principals set state = 'deleting' where id = :'alice';
select throws_ok(
  format('select atum.agent_contact_unblock(%L::uuid, %L::uuid, %L, false)', :'alice', :'agent_a1', '@carol0645:atumplatform.com'),
  'P0001', 'matrix_denied',
  'deleting owner rejected in agent_contact_unblock'
);
select throws_ok(
  format('select atum.agent_contact_blocks_list(%L::uuid, %L::uuid)', :'alice', :'agent_a1'),
  'P0001', 'matrix_denied',
  'deleting owner rejected in agent_contact_blocks_list'
);

select * from finish();
rollback;
