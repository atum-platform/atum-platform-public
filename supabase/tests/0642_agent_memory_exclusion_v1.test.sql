-- REQ-AGENT-INCOGNITO-01 — Platform Wave P1 (Migration 0642).
-- Verifies client-trust invariant, RLS/ACL boundaries, §4.2 Rule 2 (0259 fence),
-- §4.3 purge obligation & preserved sink_epoch, §5.1 two-phase OFF cut & stream boundary,
-- §9.3 placement-backed eligibility, §9.4 per-room runtime capability,
-- §16 Binding Amendment #1 (same-read revision + purgeDebt snapshot in chat_memory_gate),
-- §16 Binding Amendment #4 (serialized one-time claim vs cancel, no timer-only closure),
-- and §10 S10 account erasure (full chain, surviving owner untouched, replay, post-fence denial).
\set ON_ERROR_STOP on
begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select no_plan();

create function pg_temp.err(q text) returns text language plpgsql as $$
begin
  execute q;
  return 'no error';
exception when others then
  return sqlerrm;
end $$;

-- ── 1. Schema, RLS, SECURITY DEFINER, search_path & least-privilege ACLs ────

select ok(
  c.relrowsecurity
  and not has_table_privilege('public', c.oid, 'SELECT,INSERT,UPDATE,DELETE')
  and not has_table_privilege('anon', c.oid, 'SELECT,INSERT,UPDATE,DELETE')
  and not has_table_privilege('authenticated', c.oid, 'SELECT,INSERT,UPDATE,DELETE,TRUNCATE')
  and not has_table_privilege('service_role', c.oid, 'SELECT,INSERT,UPDATE,DELETE')
  and not has_table_privilege('ledger_service', c.oid, 'SELECT,INSERT,UPDATE,DELETE')
  and not has_table_privilege('atum_drive_ingress', c.oid, 'SELECT,INSERT,UPDATE,DELETE')
  and not has_table_privilege('atum_ratelimit_preparer', c.oid, 'SELECT,INSERT,UPDATE,DELETE'),
  'atum_private.' || c.relname || ' has RLS enabled and empty non-owner table grants'
)
from pg_class c
join pg_namespace n on n.oid = c.relnamespace
where n.nspname = 'atum_private'
  and c.relkind = 'r'
  and c.relname in (
    'chat_memory_owner',
    'chat_memory_room',
    'chat_memory_effect',
    'chat_memory_capability'
  )
order by c.relname;

select ok(
  p.prosecdef
  and p.proconfig @> array['search_path=pg_catalog, pg_temp']
  and has_function_privilege('service_role', p.oid, 'EXECUTE')
  and not has_function_privilege('public', p.oid, 'EXECUTE')
  and not has_function_privilege('anon', p.oid, 'EXECUTE')
  and not has_function_privilege('authenticated', p.oid, 'EXECUTE')
  and not has_function_privilege('ledger_service', p.oid, 'EXECUTE')
  and not has_function_privilege('atum_drive_ingress', p.oid, 'EXECUTE')
  and not has_function_privilege('atum_ratelimit_preparer', p.oid, 'EXECUTE'),
  'atum.' || p.proname || ' has pinned SECURITY DEFINER service_role-only boundary'
)
from pg_proc p
join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'atum'
  and p.proname in (
    'chat_memory_list',
    'chat_memory_room_read',
    'chat_memory_set',
    'chat_memory_set_boundary',
    'chat_memory_check',
    'chat_memory_effect_open',
    'chat_memory_effect_claim',
    'chat_memory_effect_cancel',
    'chat_memory_effect_close',
    'chat_memory_effect_list_open',
    'chat_memory_purge_ack',
    'chat_memory_capability_observe'
  )
order by p.proname;

select ok(
  p.prosecdef
  and p.proconfig @> array['search_path=pg_catalog, pg_temp']
  and has_function_privilege('service_role', p.oid, 'EXECUTE')
  and not has_function_privilege('public', p.oid, 'EXECUTE')
  and not has_function_privilege('anon', p.oid, 'EXECUTE')
  and not has_function_privilege('authenticated', p.oid, 'EXECUTE')
  and not has_function_privilege('ledger_service', p.oid, 'EXECUTE')
  and not has_function_privilege('atum_drive_ingress', p.oid, 'EXECUTE')
  and not has_function_privilege('atum_ratelimit_preparer', p.oid, 'EXECUTE'),
  'atum_private.chat_memory_gate has pinned SECURITY DEFINER service_role-only boundary (matching 0259)'
)
from pg_proc p
join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'atum_private'
  and p.proname = 'chat_memory_gate';

select ok(
  p.proconfig @> array['search_path=pg_catalog, pg_temp']
  and not has_function_privilege('public', p.oid, 'EXECUTE')
  and not has_function_privilege('anon', p.oid, 'EXECUTE')
  and not has_function_privilege('authenticated', p.oid, 'EXECUTE')
  and not has_function_privilege('service_role', p.oid, 'EXECUTE')
  and not has_function_privilege('ledger_service', p.oid, 'EXECUTE')
  and not has_function_privilege('atum_drive_ingress', p.oid, 'EXECUTE')
  and not has_function_privilege('atum_ratelimit_preparer', p.oid, 'EXECUTE'),
  'atum_private.' || p.proname || ' has pinned search_path and empty execute grants'
)
from pg_proc p
join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'atum_private'
  and p.proname in (
    'chat_memory_room_id_valid',
    'chat_memory_epoch_ms',
    'chat_memory_eligibility',
    'chat_memory_capability_enforced',
    'chat_memory_bump_0259',
    'chat_memory_room_json',
    'chat_memory_erase_principal'
  )
order by p.proname;

-- T6.8: Dynamic execution check as anon and authenticated is refused for tables and RPCs.
savepoint sp_acl_anon;
set local role anon;
select throws_ok(
  $$select * from atum_private.chat_memory_room$$,
  '42501', null, 'T6.8: anon direct read of chat_memory_room is denied'
);
select throws_ok(
  $$select atum.chat_memory_list('00000000-0000-4000-8000-000000000001')$$,
  '42501', null, 'T6.8: anon RPC execution of chat_memory_list is denied'
);
select throws_ok(
  $$select atum_private.chat_memory_gate('00000000-0000-4000-8000-000000000001')$$,
  '42501', null, 'T6.8: anon execution of chat_memory_gate is denied'
);
rollback to savepoint sp_acl_anon;

savepoint sp_acl_auth;
set local role authenticated;
select throws_ok(
  $$select * from atum_private.chat_memory_effect$$,
  '42501', null, 'T6.8: authenticated direct read of chat_memory_effect is denied'
);
select throws_ok(
  $$select atum.chat_memory_set('00000000-0000-4000-8000-000000000001','!r:example.com',true,0,gen_random_uuid())$$,
  '42501', null, 'T6.8: authenticated RPC execution of chat_memory_set is denied'
);
rollback to savepoint sp_acl_auth;

-- Verify S10 wiring preserves 0635 -> 0636 -> 0641 contiguous markers and appends 0642.
select ok(
  position(
    'perform atum_private.work_phone_erase_principal(p);' || E'\n perform atum_private.chat_memory_erase_principal(p);'
    in pg_get_functiondef('atum_private.account_deletion_erase_principal(uuid,uuid,text)'::regprocedure)
  ) > 0,
  '0642 registers chat_memory_erase_principal right after 0641 marker'
);
select ok(
  position(
    'perform atum_private.contacts_erase_principal(p);'
    || E'\n perform atum_private.company_descriptions_erase_principal(p);'
    || E'\n perform atum_private.work_phone_erase_principal(p);'
    in pg_get_functiondef('atum_private.account_deletion_erase_principal(uuid,uuid,text)'::regprocedure)
  ) > 0,
  '0642 preserves 0635 -> 0636 -> 0641 contiguous S10 marker chain'
);

-- ── 2. Synthetic principals, hosts, placements & rooms ──────────────────────

select set_config('cm.issuer', 'https://auth.atumplatform.com/', true);
select
  (atum.matrix_resolve_principal_named(current_setting('cm.issuer'), 'CmOwnerA0642', 'Owner A')->>'principal') as owner_a,
  (atum.matrix_resolve_principal_named(current_setting('cm.issuer'), 'CmOwnerNoBrain0642', 'Owner NoBrain')->>'principal') as owner_nobrain,
  (atum.matrix_resolve_principal_named(current_setting('cm.issuer'), 'CmOwnerOff0642', 'Owner Off0259')->>'principal') as owner_off,
  (atum.matrix_resolve_principal_named(current_setting('cm.issuer'), 'CmOwnerForgot0642', 'Owner Forgotten')->>'principal') as owner_forgot,
  (atum.matrix_resolve_principal_named(current_setting('cm.issuer'), 'CmOwnerSusp0642', 'Owner Susp')->>'principal') as owner_susp,
  (atum.matrix_resolve_principal_named(current_setting('cm.issuer'), 'CmOwnerErase0642', 'Owner Erase')->>'principal') as owner_erase
\gset

select atum.matrix_human_user_record(:'owner_a', current_setting('cm.issuer'), 'CmOwnerA0642', '@cmownera0642:atumplatform.com');
select atum.matrix_human_user_record(:'owner_nobrain', current_setting('cm.issuer'), 'CmOwnerNoBrain0642', '@cmnobrain0642:atumplatform.com');
select atum.matrix_human_user_record(:'owner_off', current_setting('cm.issuer'), 'CmOwnerOff0642', '@cmoff0642:atumplatform.com');
select atum.matrix_human_user_record(:'owner_forgot', current_setting('cm.issuer'), 'CmOwnerForgot0642', '@cmforgot0642:atumplatform.com');
select atum.matrix_human_user_record(:'owner_susp', current_setting('cm.issuer'), 'CmOwnerSusp0642', '@cmsusp0642:atumplatform.com');
select atum.matrix_human_user_record(:'owner_erase', current_setting('cm.issuer'), 'CmOwnerErase0642', '@cmerase0642:atumplatform.com');
update atum.principals set state = 'suspended' where id = :'owner_susp';

-- Synthetic placement host for Hermes agents.
select
  '06420000-0000-4000-8000-00000000h001'::text as host_seed,
  '06420000-0000-4000-8000-000000000101'::uuid as host_a,
  '06420000-0000-4000-8000-000000000102'::uuid as host_b,
  '06420000-0000-4000-8000-000000000201'::uuid as inc_a1,
  '06420000-0000-4000-8000-000000000202'::uuid as inc_a2,
  '06420000-0000-4000-8000-000000000203'::uuid as inc_a1_new
\gset

insert into atum_private.agent_runtime_hosts(computer, incarnation, digest)
values
  (:'host_a', :'inc_a1', repeat('1', 64)),
  (:'host_b', :'inc_a2', repeat('2', 64));

insert into atum_private.agent_runtime_placement_hosts(computer, capacity, enabled, image, home_root, credential_binding)
values
  (:'host_a', 10, true, 'atum-hermes:test', '/srv/atum/homes', 'binding-test-a'),
  (:'host_b', 10, true, 'atum-hermes:test', '/srv/atum/homes', 'binding-test-b');

-- Assign personal agents:
-- owner_a has two placed agents (agent_a1 -> room_a1, agent_a2 -> room_a2) + one revoked placement (agent_a3 -> room_revoked)
-- + one projection-only room (room_proj_only) with NO placement row.
select
  atum.matrix_assign_agent(:'owner_a', current_setting('cm.issuer'), 'cm-agent-a1', '@cmagenta1:atumplatform.com')::text as agent_a1,
  atum.matrix_assign_agent(:'owner_nobrain', current_setting('cm.issuer'), 'cm-agent-nb', '@cmagentnb:atumplatform.com')::text as agent_nb,
  atum.matrix_assign_agent(:'owner_off', current_setting('cm.issuer'), 'cm-agent-off', '@cmagentoff:atumplatform.com')::text as agent_off,
  atum.matrix_assign_agent(:'owner_forgot', current_setting('cm.issuer'), 'cm-agent-fg', '@cmagentfg:atumplatform.com')::text as agent_fg,
  atum.matrix_assign_agent(:'owner_erase', current_setting('cm.issuer'), 'cm-agent-er', '@cmagenter:atumplatform.com')::text as agent_er
\gset

-- Second personal agent for owner_a (multi-agent T6.6 / T6.11).
select
  '06420000-0000-4000-8000-000000000302'::uuid as agent_a2,
  '06420000-0000-4000-8000-000000000303'::uuid as agent_a3
\gset

insert into atum.principals(id, kind, state)
values
  (:'agent_a2', 'agent', 'active'),
  (:'agent_a3', 'agent', 'active');

insert into atum.matrix_agents(owner, principal, issuer, mas_user, matrix_user, app_id)
values
  (:'owner_a', :'agent_a2', current_setting('cm.issuer'), 'cm-agent-a2', '@cmagenta2:atumplatform.com', null),
  (:'owner_a', :'agent_a3', current_setting('cm.issuer'), 'cm-agent-a3', '@cmagenta3:atumplatform.com', null);

insert into atum.assistants(owner_principal, principal, identity_id, display_name, is_default, status)
values
  (:'owner_a', :'agent_a2', gen_random_uuid(), 'Second Assistant', false, 'active'),
  (:'owner_a', :'agent_a3', gen_random_uuid(), 'Revoked Placement Assistant', false, 'active')
on conflict do nothing;

-- Runtime rows & placements.
insert into atum_private.agent_runtime(agent, owner, runtime, generation, state, desired, computer, incarnation, image, home_root, credential_binding)
values
  (:'agent_a1', :'owner_a', 'hermes', 1, 'active', 'running', :'host_a', :'inc_a1', 'atum-hermes:test', '/srv/atum/homes/a1', 'binding-test-a'),
  (:'agent_a2', :'owner_a', 'hermes', 1, 'active', 'running', :'host_b', :'inc_a2', 'atum-hermes:test', '/srv/atum/homes/a2', 'binding-test-b'),
  (:'agent_a3', :'owner_a', 'hermes', 1, 'active', 'running', :'host_a', :'inc_a1', 'atum-hermes:test', '/srv/atum/homes/a3', 'binding-test-a'),
  (:'agent_nb', :'owner_nobrain', 'hermes', 1, 'active', 'running', :'host_a', :'inc_a1', 'atum-hermes:test', '/srv/atum/homes/nb', 'binding-test-a'),
  (:'agent_off', :'owner_off', 'hermes', 1, 'active', 'running', :'host_a', :'inc_a1', 'atum-hermes:test', '/srv/atum/homes/off', 'binding-test-a'),
  (:'agent_fg', :'owner_forgot', 'hermes', 1, 'active', 'running', :'host_a', :'inc_a1', 'atum-hermes:test', '/srv/atum/homes/fg', 'binding-test-a'),
  (:'agent_er', :'owner_erase', 'hermes', 1, 'active', 'running', :'host_b', :'inc_a2', 'atum-hermes:test', '/srv/atum/homes/er', 'binding-test-b');

insert into atum_private.agent_runtime_placements(agent, owner, computer, disclosure_version, state, room_id)
values
  (:'agent_a1', :'owner_a', :'host_a', 1, 'active', '!rooma1:atumplatform.com'),
  (:'agent_a2', :'owner_a', :'host_b', 1, 'active', '!rooma2:atumplatform.com'),
  (:'agent_a3', :'owner_a', :'host_a', 1, 'revoked', '!roomrevoked:atumplatform.com'),
  (:'agent_nb', :'owner_nobrain', :'host_a', 1, 'active', '!roomnb:atumplatform.com'),
  (:'agent_off', :'owner_off', :'host_a', 1, 'active', '!roomoff:atumplatform.com'),
  (:'agent_fg', :'owner_forgot', :'host_a', 1, 'active', '!roomfg:atumplatform.com'),
  (:'agent_er', :'owner_erase', :'host_b', 1, 'active', '!roomer:atumplatform.com');

-- Create a synthetic company workspace + channel room + private CoS binding for T6.9.
insert into atum_private.company_creation_allowlist(principal, note)
values (:'owner_a', '0642 fixture')
on conflict do nothing;

select (atum.company_workspace_command_v11(
  :'owner_a', 'create', null,
  jsonb_build_object('requestId', gen_random_uuid(), 'displayName', 'CM 0642 Fixture Co')
)#>>'{company,id}') as company_id
\gset

select (select membership_incarnation::text from atum_private.company_private_cos_pairs
        where company = :'company_id' and member = :'owner_a' and state <> 'retired' limit 1) as cos_pair
\gset

select
  '06420000-0000-4000-8000-000000000401'::uuid as cos_agent,
  '06420000-0000-4000-8000-000000000402'::uuid as cos_exec,
  '06420000-0000-4000-8000-000000000403'::uuid as cos_home
\gset

insert into atum.principals(id, kind, state) values (:'cos_agent', 'agent', 'active');
insert into atum.matrix_agents(owner, principal, issuer, mas_user, matrix_user, app_id)
values (:'company_id', :'cos_agent', current_setting('cm.issuer'), 'cm-cos-agent', '@cmcos0642:atumplatform.com', null);
insert into atum.matrix_executors(id, owner, device, operation_id, state, agent, kind)
values (:'cos_exec', :'company_id', 'PRIVATE_COS_0642_TEST', gen_random_uuid(), 'active', :'cos_agent', 'company_private_cos');
insert into atum_private.agent_home_placements(
  home_id, owner_principal, agent_principal, location_kind,
  home_epoch, placement_revision, selected_generation, rollback_floor_generation
) values (
  :'cos_home', :'company_id', :'cos_agent', 'cloud', 1, 1, 1, 1
);
insert into atum_private.company_private_cos_identity_jobs(
  membership_incarnation, company, member, agent, executor, home, request, username, issuer, mas_user, matrix_user, state
) values (
  :'cos_pair', :'company_id', :'owner_a', :'cos_agent', :'cos_exec', :'cos_home',
  gen_random_uuid(), 'agent-06420000000000000001',
  current_setting('cm.issuer'), 'cm-cos-agent', '@cmcos0642:atumplatform.com', 'bound'
);
insert into atum_private.company_private_cos_bindings(
  membership_incarnation, company, member, agent, executor, home, room, profile_digest
) values (
  :'cos_pair', :'company_id', :'owner_a', :'cos_agent', :'cos_exec', :'cos_home',
  '!companycos0642:atumplatform.com', repeat('a', 64)
);

-- Seed a company channel room for T6.9.
select (select id::text from atum_private.company_channels where company = :'company_id' limit 1) as company_channel_id
\gset
insert into atum_private.company_channel_rooms(company, channel, create_attempted, room, room_digest)
values (:'company_id', :'company_channel_id', true, '!companychan0642:atumplatform.com', repeat('b', 64))
on conflict (company, channel) do update
  set room = '!companychan0642:atumplatform.com',
      room_digest = repeat('b', 64),
      create_attempted = true;

-- Setup 0259 brain_memory_control states:
-- owner_a -> 'on' (rev 1)
-- owner_nobrain -> NO 0259 row (T1.9)
-- owner_off -> 'off' (rev 1) (T1.5)
-- owner_forgot -> 'forgotten' (terminal)
-- owner_erase -> 'forgotten' (terminal, must survive S10 erasure untouched)
select atum_private.brain_memory_control(:'owner_a', 'create');
select atum_private.brain_memory_control(:'owner_off', 'off');
select atum_private.brain_memory_control(:'owner_forgot', 'forget');
select atum_private.brain_memory_control(:'owner_erase', 'forget');

-- ── 3. Eligibility (§9.3, T6.9) & absent-row GET (§9.1) ─────────────────────

select is(
  atum.chat_memory_room_read(:'owner_a', '!rooma1:atumplatform.com'),
  jsonb_build_object(
    'roomId', '!rooma1:atumplatform.com',
    'eligible', true,
    'capability', jsonb_build_object('enforced', false),
    'state', 'included',
    'generation', 0,
    'enforcement', 'confirmed',
    'knowledgeBase', 'none'
  ),
  'Absent-row GET for placed personal room returns generation 0, eligible true, capability false'
);

select is(
  atum.chat_memory_room_read(:'owner_a', '!unbound0642:atumplatform.com')->>'ineligibleReason',
  'no_verified_binding',
  'T6.9: Unbound / projection-only room without placement is ineligible (no_verified_binding)'
);

select is(
  atum.chat_memory_room_read(:'owner_a', '!roomrevoked:atumplatform.com')->>'ineligibleReason',
  'no_verified_binding',
  'T6.9: Room whose placement is revoked is ineligible (no_verified_binding)'
);

select is(
  atum.chat_memory_room_read(:'owner_a', '!companycos0642:atumplatform.com')->>'ineligibleReason',
  'company_cos_room',
  'T6.9: Company Chief-of-Staff room is ineligible (company_cos_room)'
);

select is(
  atum.chat_memory_room_read(:'owner_a', '!companychan0642:atumplatform.com')->>'ineligibleReason',
  'company_room',
  'T6.9: Company channel room is ineligible (company_room)'
);

select is(
  atum.chat_memory_set(:'owner_a', '!companycos0642:atumplatform.com', true, 0, gen_random_uuid())->>'outcome',
  'ineligible',
  'T6.9: ON refused with ineligible for company CoS room'
);

select is(
  atum.chat_memory_set(:'owner_a', '!roomrevoked:atumplatform.com', true, 0, gen_random_uuid())->>'outcome',
  'ineligible',
  'T6.9: ON refused with ineligible for revoked placement room'
);

select throws_ok(
  format($$select atum.chat_memory_room_read(%L, '#alias:atumplatform.com')$$, :'owner_a'),
  '22023', 'chat_memory_invalid',
  'T6.9: Matrix room alias is rejected as invalid canonical room ID'
);

select throws_ok(
  format($$select atum.chat_memory_list(%L)$$, :'owner_susp'),
  '42501', 'chat_memory_denied',
  'Suspended owner principal is denied'
);

-- ── 4. Per-room capability (§9.4, T6.6) ─────────────────────────────────────

select is(
  atum.chat_memory_set(:'owner_a', '!rooma1:atumplatform.com', true, 0, gen_random_uuid())->>'outcome',
  'enforcement_unavailable',
  'T6.6: ON refused with enforcement_unavailable before runtime capability is observed'
);

-- Stale generation, wrong computer, wrong incarnation, wrong room are all refused.
select throws_ok(
  format(
    $$select atum.chat_memory_capability_observe(%L, %L, '!rooma1:atumplatform.com', 2, %L, %L)$$,
    :'owner_a', :'agent_a1', :'host_a', :'inc_a1'::text
  ),
  '42501', 'chat_memory_denied',
  'Capability observe rejects mismatched binding_generation'
);

select throws_ok(
  format(
    $$select atum.chat_memory_capability_observe(%L, %L, '!rooma2:atumplatform.com', 1, %L, %L)$$,
    :'owner_a', :'agent_a1', :'host_a', :'inc_a1'::text
  ),
  '42501', 'chat_memory_denied',
  'Capability observe rejects room mismatch against placement'
);

select throws_ok(
  format(
    $$select atum.chat_memory_capability_observe(%L, %L, '!rooma1:atumplatform.com', 1, %L, %L)$$,
    :'owner_a', :'agent_a1', :'host_a', :'inc_a2'::text
  ),
  '42501', 'chat_memory_denied',
  'Capability observe rejects mismatched runtime incarnation'
);

-- Observe capability for agent_a1 ONLY (agent_a2 remains unobserved -> mixed rollout T6.6).
select is(
  (atum.chat_memory_capability_observe(
    :'owner_a', :'agent_a1', '!rooma1:atumplatform.com', 1, :'host_a', :'inc_a1'::text
  )->>'enforced')::boolean,
  true,
  'T6.6: Observing live Hermes binding enables capability for room_a1'
);

select is(
  (atum.chat_memory_room_read(:'owner_a', '!rooma1:atumplatform.com')->'capability'->>'enforced')::boolean,
  true,
  'T6.6: room_a1 reports capability.enforced = true'
);

select is(
  (atum.chat_memory_room_read(:'owner_a', '!rooma2:atumplatform.com')->'capability'->>'enforced')::boolean,
  false,
  'T6.6: room_a2 under same owner still reports capability.enforced = false'
);

select is(
  atum.chat_memory_set(:'owner_a', '!rooma2:atumplatform.com', true, 0, gen_random_uuid())->>'outcome',
  'enforcement_unavailable',
  'T6.6: ON still refused for room_a2 while allowed for room_a1'
);

-- Observe capability for owner_nobrain, owner_off, owner_forgot, owner_erase.
select atum.chat_memory_capability_observe(:'owner_nobrain', :'agent_nb', '!roomnb:atumplatform.com', 1, :'host_a', :'inc_a1'::text);
select atum.chat_memory_capability_observe(:'owner_off', :'agent_off', '!roomoff:atumplatform.com', 1, :'host_a', :'inc_a1'::text);
select atum.chat_memory_capability_observe(:'owner_forgot', :'agent_fg', '!roomfg:atumplatform.com', 1, :'host_a', :'inc_a1'::text);
select atum.chat_memory_capability_observe(:'owner_erase', :'agent_er', '!roomer:atumplatform.com', 1, :'host_b', :'inc_a2'::text);

-- ── 5. Rule 2 (0259 fence), Purge Obligation, Epoch & §16 Amendment #1 ──────

-- T1.9: Owner with no 0259 row -> knowledgeBase 'none', chat_memory_gate returns null.
select is(
  atum.chat_memory_set(:'owner_nobrain', '!roomnb:atumplatform.com', true, 0, gen_random_uuid())->'room'->>'knowledgeBase',
  'none',
  'T1.9: ON without 0259 row creates no purge obligation (knowledgeBase = none)'
);
select is(
  atum_private.chat_memory_gate(:'owner_nobrain'),
  null::jsonb,
  'chat_memory_gate returns null when owner has no 0259 row'
);

-- T1.5: Owner with 0259 'off' -> ON bumps 0259 revision and creates durable purge debt.
select is(
  (atum.chat_memory_set(:'owner_off', '!roomoff:atumplatform.com', true, 0, gen_random_uuid())->'room'->>'knowledgeBase'),
  'reconciling',
  'T1.5: ON while 0259 is off creates purge obligation (reconciling)'
);
select is(
  (atum_private.chat_memory_gate(:'owner_off')->>'revision')::bigint,
  2::bigint,
  'T1.5 / Rule 2: ON bumped 0259 revision from 1 to 2 even while 0259 state is off'
);
select is(
  (atum_private.chat_memory_gate(:'owner_off')->>'purgeDebt')::boolean,
  true,
  'T1.5 / §16 Amendment #1: gate reports purgeDebt = true while 0259 is off'
);
select atum_private.brain_memory_control(:'owner_off', 'on');
select is(
  (atum_private.chat_memory_gate(:'owner_off')->>'purgeDebt')::boolean,
  true,
  'T1.5: purgeDebt persists when 0259 later turns on until explicitly acknowledged'
);

-- Terminal 0259 'forgotten' is untouched by ON.
select is(
  (atum.chat_memory_set(:'owner_forgot', '!roomfg:atumplatform.com', true, 0, gen_random_uuid())->'room'->>'knowledgeBase'),
  'none',
  'ON when 0259 is forgotten creates no purge obligation'
);
select ok(
  (atum_private.chat_memory_gate(:'owner_forgot')->>'state') = 'forgotten'
  and (atum_private.chat_memory_gate(:'owner_forgot')->>'revision')::bigint = 1
  and (atum_private.chat_memory_gate(:'owner_forgot')->>'purgeAllowed')::boolean = false,
  'Rule 2: terminal 0259 forgotten row is untouched and purgeAllowed is false'
);

-- owner_a: 0259 is 'on' at rev 1. Turn ON room_a1.
select gen_random_uuid()::text as req_on_1 \gset
select atum.chat_memory_set(:'owner_a', '!rooma1:atumplatform.com', true, 0, :'req_on_1'::uuid) as res_on_1 \gset

select ok(
  (:'res_on_1'::jsonb->>'outcome') = 'ok'
  and (:'res_on_1'::jsonb->'room'->>'state') = 'excluded'
  and (:'res_on_1'::jsonb->'room'->>'generation')::bigint = 1
  and (:'res_on_1'::jsonb->'room'->>'enforcement') = 'confirmed'
  and (:'res_on_1'::jsonb->'room'->>'knowledgeBase') = 'reconciling',
  'ON transitions room_a1 to excluded gen 1, confirmed, reconciling'
);

-- §16 Binding Amendment #1: single-read authoritative snapshot reports rev 2 + purgeDebt true + purgeAllowed true.
select is(
  atum_private.chat_memory_gate(:'owner_a') - 'owner',
  jsonb_build_object(
    'state', 'on',
    'revision', 2,
    'withdrawalId', null,
    'forgottenAt', null,
    'chatMemoryRevision', 1,
    'purgeDebt', true,
    'purgeOwedCount', 1,
    'purgeAllowed', true
  ),
  '§16 Amendment #1: chat_memory_gate returns revision 2, purgeDebt true, purgeAllowed true from one snapshot'
);

-- Sol R1 P1-1: Rotating ONLY the registered host incarnation (0455:317 parity) immediately
-- drops capability.enforced to false on fresh room reads AND refuses stale host-incarnation
-- capability observations, even while agent_runtime.incarnation still carries the old value.
update atum_private.agent_runtime_hosts
   set incarnation = :'inc_a1_new'
 where computer = :'host_a';

select ok(
  (atum.chat_memory_room_read(:'owner_a', '!rooma1:atumplatform.com')->>'state') = 'excluded'
  and (atum.chat_memory_room_read(:'owner_a', '!rooma1:atumplatform.com')->'capability'->>'enforced')::boolean = false,
  'Sol R1 P1-1: Rotating registered host incarnation immediately drops capability.enforced to false on fresh room read'
);

select throws_ok(
  format(
    $$select atum.chat_memory_capability_observe(%L, %L, '!rooma1:atumplatform.com', 1, %L, %L)$$,
    :'owner_a', :'agent_a1', :'host_a', :'inc_a1'::text
  ),
  '42501', 'chat_memory_denied',
  'Sol R1 P1-1: chat_memory_capability_observe refuses stale host incarnation even when agent_runtime still holds old incarnation'
);

-- Runtime replacement under excluded room_a1 (T6.6): updating agent_runtime to match the new
-- registered host incarnation STILL keeps capability.enforced = false until re-observed.
update atum_private.agent_runtime
   set incarnation = :'inc_a1_new'
 where agent = :'agent_a1';

select ok(
  (atum.chat_memory_room_read(:'owner_a', '!rooma1:atumplatform.com')->>'state') = 'excluded'
  and (atum.chat_memory_room_read(:'owner_a', '!rooma1:atumplatform.com')->'capability'->>'enforced')::boolean = false,
  'T6.6: Replacing runtime incarnation under excluded room keeps room excluded and capability.enforced false until re-observed'
);

-- Re-observe new incarnation matching BOTH agent_runtime AND registered agent_runtime_hosts restores capability.enforced = true.
select atum.chat_memory_capability_observe(:'owner_a', :'agent_a1', '!rooma1:atumplatform.com', 1, :'host_a', :'inc_a1_new'::text);
select is(
  (atum.chat_memory_room_read(:'owner_a', '!rooma1:atumplatform.com')->'capability'->>'enforced')::boolean,
  true,
  'T6.6 / P1-1: Re-observing replacement runtime matching registered host incarnation restores capability.enforced = true'
);

-- Purge ACK records sink_epoch and discharges debt WITHOUT bumping 0259 revision or room generation (§4.1, §4.3).
select throws_ok(
  format($$select atum.chat_memory_purge_ack(%L, '!rooma1:atumplatform.com', 99, 7)$$, :'owner_a'),
  '22023', 'chat_memory_invalid',
  'chat_memory_purge_ack rejects generation exceeding purge_due'
);

select is(
  atum.chat_memory_purge_ack(:'owner_a', '!rooma1:atumplatform.com', 1, 7),
  jsonb_build_object(
    'outcome', 'ok',
    'roomId', '!rooma1:atumplatform.com',
    'purgeDue', 1,
    'purged', 1,
    'sinkEpoch', 7,
    'knowledgeBase', 'purged'
  ),
  '§4.3: chat_memory_purge_ack discharges purge_due=1 and stores sink_epoch=7'
);

-- §16 Amendment #1: after ACK, same 0259 revision (2) now reports purgeDebt = false!
select ok(
  (atum_private.chat_memory_gate(:'owner_a')->>'revision')::bigint = 2
  and (atum_private.chat_memory_gate(:'owner_a')->>'chatMemoryRevision')::bigint = 1
  and (atum_private.chat_memory_gate(:'owner_a')->>'purgeDebt')::boolean = false
  and (atum_private.chat_memory_gate(:'owner_a')->>'purgeOwedCount')::bigint = 0,
  '§4.1 & §16 Amendment #1: purge_ack bumps NOTHING and clears purgeDebt at the same 0259 revision (2)'
);

-- ── 6. Two-phase OFF cut (§5.1), stream boundary (§1), T6.1 & T6.2 ──────────

-- T6.1: Wrong expectedGeneration returns generation_conflict with authoritative Room.
select is(
  atum.chat_memory_set(:'owner_a', '!rooma1:atumplatform.com', false, 0, gen_random_uuid())->>'outcome',
  'generation_conflict',
  'T6.1: Stale expectedGeneration returns generation_conflict'
);
select is(
  (atum.chat_memory_set(:'owner_a', '!rooma1:atumplatform.com', false, 0, gen_random_uuid())->'room'->>'generation')::bigint,
  1::bigint,
  'T6.1: generation_conflict returns current authoritative Room at generation 1'
);

-- OFF Phase 1: excluded (gen 1) -> resuming (gen 2), 0259 rev 2 -> 3.
select gen_random_uuid()::text as req_off_1 \gset
select atum.chat_memory_set(:'owner_a', '!rooma1:atumplatform.com', false, 1, :'req_off_1'::uuid) as res_off_1 \gset

select ok(
  (:'res_off_1'::jsonb->>'outcome') = 'ok'
  and (:'res_off_1'::jsonb->>'needsBoundary')::boolean = true
  and (:'res_off_1'::jsonb->'room'->>'state') = 'resuming'
  and (:'res_off_1'::jsonb->'room'->>'generation')::bigint = 2
  and not ((:'res_off_1'::jsonb->'room') ? 'resumedAtMs')
  and (atum_private.chat_memory_gate(:'owner_a')->>'revision')::bigint = 3,
  '§5.1 Phase 1: excluded -> resuming (gen 2), no resumedAtMs, 0259 rev bumped to 3'
);

-- Enforcers treat resuming as restricted (not memory-eligible).
select is(
  atum.chat_memory_check(:'owner_a', '!rooma1:atumplatform.com', 999)->>'decision',
  'resuming',
  '§5.1: chat_memory_check reports resuming (restricted)'
);
select is(
  (atum.chat_memory_effect_open(:'owner_a', '!rooma1:atumplatform.com', 999, 'memory')->>'allowed')::boolean,
  false,
  '§5.1: chat_memory_effect_open refuses writes during resuming'
);

-- Phase 2 rejects mismatched generation.
select is(
  atum.chat_memory_set_boundary(:'owner_a', '!rooma1:atumplatform.com', 1, 's500_0', 500)->>'outcome',
  'generation_conflict',
  '§5.1 Phase 2: wrong generation returns generation_conflict'
);

-- OFF Phase 2: resuming (gen 2) -> included (gen 3), token 's500_0', pos 500, 0259 rev 3 -> 4.
select atum.chat_memory_set_boundary(:'owner_a', '!rooma1:atumplatform.com', 2, 's500_0', 500) as res_bound \gset

select ok(
  (:'res_bound'::jsonb->>'outcome') = 'ok'
  and (:'res_bound'::jsonb->'room'->>'state') = 'included'
  and (:'res_bound'::jsonb->'room'->>'generation')::bigint = 3
  and ((:'res_bound'::jsonb->'room') ? 'resumedAtMs')
  and (:'res_bound'::jsonb->'room'->>'knowledgeBase') = 'purged'
  and (atum_private.chat_memory_gate(:'owner_a')->>'revision')::bigint = 4,
  '§5.1 Phase 2: resuming -> included (gen 3), resumedAtMs set, 0259 rev bumped to 4'
);

-- Verify sink_epoch (7) and resume_token/position preserved in collectorRooms of chat_memory_list.
select ok(
  (atum.chat_memory_list(:'owner_a')->'collectorRooms'->0->>'sinkEpoch')::bigint = 7
  and (atum.chat_memory_list(:'owner_a')->'collectorRooms'->0->>'resumeToken') = 's500_0'
  and (atum.chat_memory_list(:'owner_a')->'collectorRooms'->0->>'resumePosition')::bigint = 500,
  '§4.3 & §4.4: chat_memory_list preserves sink_epoch=7, resumeToken, and resumePosition across OFF'
);

-- T6.2: Replaying OFF requestId returns the stored finalized included outcome.
select ok(
  (atum.chat_memory_set(:'owner_a', '!rooma1:atumplatform.com', false, 1, :'req_off_1'::uuid)->>'replayed')::boolean = true
  and (atum.chat_memory_set(:'owner_a', '!rooma1:atumplatform.com', false, 1, :'req_off_1'::uuid)->'room'->>'state') = 'included'
  and (atum.chat_memory_set(:'owner_a', '!rooma1:atumplatform.com', false, 1, :'req_off_1'::uuid)->'room'->>'generation')::bigint = 3,
  'T6.2: Replaying OFF requestId returns finalized included room (gen 3)'
);

-- Reusing same requestId with opposite excluded flag is rejected.
select throws_ok(
  format($$select atum.chat_memory_set(%L, '!rooma1:atumplatform.com', true, 3, %L::uuid)$$, :'owner_a', :'req_off_1'),
  '22023', 'chat_memory_invalid',
  'Reusing requestId with conflicting excluded intent is rejected'
);

-- §1 Rule 1: Strict stream-position boundary (pos <= 500 stale, pos null unknown, pos > 500 eligible).
select is(
  atum.chat_memory_check(:'owner_a', '!rooma1:atumplatform.com', 499)->>'decision',
  'stale',
  'Rule 1: position 499 (< 500) is stale'
);
select is(
  atum.chat_memory_check(:'owner_a', '!rooma1:atumplatform.com', 500)->>'decision',
  'stale',
  'Rule 1: exact boundary position 500 (<= 500) is stale'
);
select is(
  atum.chat_memory_check(:'owner_a', '!rooma1:atumplatform.com', null)->>'decision',
  'unknown',
  'Rule 1: unknown/null position fails closed when boundary exists'
);
select is(
  atum.chat_memory_check(:'owner_a', '!rooma1:atumplatform.com', 501)->>'decision',
  'eligible',
  'Rule 1: position 501 (> 500) is eligible'
);
select is(
  (atum.chat_memory_effect_open(:'owner_a', '!rooma1:atumplatform.com', 500, 'memory')->>'allowed')::boolean,
  false,
  'Rule 1: chat_memory_effect_open refuses position at boundary (500)'
);

-- ── 7. Effects & §16 Binding Amendment #4 (claim vs cancel, no timer closure) ─

-- Open five effects while room_a1 is included and event pos 600 > 500:
-- eff_note_unclaimed (GBrain note: will expire & be cancelled pre-claim)
-- eff_note_claimed   (GBrain note: will be claimed before cancel, then closed as terminated)
-- eff_mem_fsync      (local memory write held through slow fsync past commit_by)
-- eff_skill_local    (local skill write — MUST NOT be cancellable while active)
-- eff_inbox_local    (local inbox write — MUST NOT be cancellable while active)
select
  (atum.chat_memory_effect_open(:'owner_a', '!rooma1:atumplatform.com', 600, 'note')->>'effectId') as eff_note_unclaimed,
  (atum.chat_memory_effect_open(:'owner_a', '!rooma1:atumplatform.com', 601, 'note')->>'effectId') as eff_note_claimed,
  (atum.chat_memory_effect_open(:'owner_a', '!rooma1:atumplatform.com', 602, 'memory')->>'effectId') as eff_mem_fsync,
  (atum.chat_memory_effect_open(:'owner_a', '!rooma1:atumplatform.com', 603, 'skill')->>'effectId') as eff_skill_local,
  (atum.chat_memory_effect_open(:'owner_a', '!rooma1:atumplatform.com', 604, 'inbox')->>'effectId') as eff_inbox_local
\gset

-- Sol R1 P1-2: Gate claim and pre-claim cancel are strictly reserved for GBrain 'note' effects.
select ok(
  (atum.chat_memory_effect_claim(:'owner_a', :'eff_mem_fsync'::uuid, 'drive-brain-gate')->>'claimed')::boolean = false
  and (atum.chat_memory_effect_claim(:'owner_a', :'eff_mem_fsync'::uuid, 'drive-brain-gate')->>'reason') = 'not_claimable_kind'
  and (atum.chat_memory_effect_claim(:'owner_a', :'eff_skill_local'::uuid, 'drive-brain-gate')->>'reason') = 'not_claimable_kind'
  and (atum.chat_memory_effect_claim(:'owner_a', :'eff_inbox_local'::uuid, 'drive-brain-gate')->>'reason') = 'not_claimable_kind',
  'Sol R1 P1-2: chat_memory_effect_claim refuses non-note local effects (memory, skill, inbox)'
);

-- Gate claims eff_note_claimed while within commit_by.
select ok(
  (atum.chat_memory_effect_claim(:'owner_a', :'eff_note_claimed'::uuid, 'drive-brain-gate-1')->>'claimed')::boolean = true
  and (atum.chat_memory_effect_claim(:'owner_a', :'eff_note_claimed'::uuid, 'drive-brain-gate-2')->>'claimed')::boolean = false
  and (atum.chat_memory_effect_claim(:'owner_a', :'eff_note_claimed'::uuid, 'drive-brain-gate-2')->>'reason') = 'already_claimed',
  '§16 Amendment #4: one-time gate claim succeeds once and refuses duplicate claim'
);

-- Cancellation against an already-claimed effect MUST be refused!
select ok(
  (atum.chat_memory_effect_cancel(:'owner_a', :'eff_note_claimed'::uuid)->>'cancelled')::boolean = false
  and (atum.chat_memory_effect_cancel(:'owner_a', :'eff_note_claimed'::uuid)->>'reason') = 'already_claimed',
  '§16 Amendment #4: chat_memory_effect_cancel refuses already-claimed effect'
);
select ok(
  (atum.chat_memory_effect_close(:'eff_note_claimed'::uuid, 'cancelled')->>'closed')::boolean = false
  and (atum.chat_memory_effect_close(:'eff_note_claimed'::uuid, 'cancelled')->>'reason') = 'cannot_cancel_claimed',
  '§16 Amendment #4: chat_memory_effect_close refuses outcome=cancelled on claimed effect'
);

-- Turn ON room_a1 (gen 3 -> gen 4) while effects are open: ON MUST be 'applying'!
select atum.chat_memory_set(:'owner_a', '!rooma1:atumplatform.com', true, 3, gen_random_uuid()) as res_on_2 \gset
select ok(
  (:'res_on_2'::jsonb->'room'->>'state') = 'excluded'
  and (:'res_on_2'::jsonb->'room'->>'generation')::bigint = 4
  and (:'res_on_2'::jsonb->'room'->>'enforcement') = 'applying'
  and (:'res_on_2'::jsonb->'room'->>'knowledgeBase') = 'reconciling',
  '§7.3: Re-ON while effects are open reports enforcement=applying and knowledgeBase=reconciling (purge_due=4 > purged=1)'
);

-- No new effects can open once excluded.
select is(
  (atum.chat_memory_effect_open(:'owner_a', '!rooma1:atumplatform.com', 700, 'skill')->>'allowed')::boolean,
  false,
  '§7.3: chat_memory_effect_open refuses new writes after ON'
);

-- Age ALL open/claimed effects well past commit_by (simulating slow fsync T4.2d & slow upstream T4.2).
update atum_private.chat_memory_effect
   set commit_by = clock_timestamp() - interval '120 seconds'
 where owner = :'owner_a' and closed_at is null;

-- §16 Amendment #4: Expiry MUST NOT auto-confirm ON or auto-close any admitted writer!
select is(
  atum.chat_memory_room_read(:'owner_a', '!rooma1:atumplatform.com')->>'enforcement',
  'applying',
  '§16 Amendment #4: expired commit_by NEVER confirms ON by timer alone'
);
select is(
  jsonb_array_length(atum.chat_memory_effect_list_open(:'owner_a', '!rooma1:atumplatform.com')->'effects'),
  5,
  '§16 Amendment #4: all 5 open/claimed effects remain listed past commit_by'
);

-- §16 Amendment #4: Permit expiry refuses a NEW publication claim, without closing the row.
select ok(
  (atum.chat_memory_effect_claim(:'owner_a', :'eff_note_unclaimed'::uuid, 'drive-brain-gate-late')->>'claimed')::boolean = false
  and (atum.chat_memory_effect_claim(:'owner_a', :'eff_note_unclaimed'::uuid, 'drive-brain-gate-late')->>'reason') = 'expired'
  and (select state = 'open' and closed_at is null from atum_private.chat_memory_effect where effect_id = :'eff_note_unclaimed'::uuid),
  '§16 Amendment #4: expired permit refuses new gate claim without auto-closing row'
);

-- Host recovery cancels the unclaimed note effect -> subsequent claim sees already_closed and NEVER dispatches!
select ok(
  (atum.chat_memory_effect_cancel(:'owner_a', :'eff_note_unclaimed'::uuid)->>'cancelled')::boolean = true
  and (atum.chat_memory_effect_claim(:'owner_a', :'eff_note_unclaimed'::uuid, 'drive-brain-gate-race')->>'claimed')::boolean = false
  and (atum.chat_memory_effect_claim(:'owner_a', :'eff_note_unclaimed'::uuid, 'drive-brain-gate-race')->>'reason') = 'already_closed'
  and (atum.chat_memory_effect_claim(:'owner_a', :'eff_note_unclaimed'::uuid, 'drive-brain-gate-race')->>'outcome') = 'cancelled',
  '§16 Amendment #4 (T4.2c): cancelled effect can NEVER dispatch on subsequent claim'
);

-- Still 2 effects open (claimed note + fsync memory) -> STILL applying!
select is(
  atum.chat_memory_room_read(:'owner_a', '!rooma1:atumplatform.com')->>'enforcement',
  'applying',
  'Room stays applying while claimed note and fsync memory effects remain open'
);

-- Close claimed note via verified termination ('terminated') and verify terminal immutability.
select ok(
  (atum.chat_memory_effect_close(:'eff_note_claimed'::uuid, 'terminated')->>'closed')::boolean = true
  and (atum.chat_memory_effect_close(:'eff_note_claimed'::uuid, 'committed')->>'alreadyClosed')::boolean = true
  and (atum.chat_memory_effect_close(:'eff_note_claimed'::uuid, 'committed')->>'outcome') = 'terminated',
  '§16 Amendment #4 (T4.2a): claimed note closes on verified termination and outcome is immutable'
);

-- Sol R1 P1-2: chat_memory_effect_cancel and close(..., 'cancelled') MUST refuse local
-- memory, skill, and inbox effects even while 'open' and past commit_by — protection MUST stay 'applying'.
select ok(
  (atum.chat_memory_effect_cancel(:'owner_a', :'eff_mem_fsync'::uuid)->>'cancelled')::boolean = false
  and (atum.chat_memory_effect_cancel(:'owner_a', :'eff_mem_fsync'::uuid)->>'reason') = 'not_cancellable_kind'
  and (atum.chat_memory_effect_cancel(:'owner_a', :'eff_skill_local'::uuid)->>'cancelled')::boolean = false
  and (atum.chat_memory_effect_cancel(:'owner_a', :'eff_skill_local'::uuid)->>'reason') = 'not_cancellable_kind'
  and (atum.chat_memory_effect_cancel(:'owner_a', :'eff_inbox_local'::uuid)->>'cancelled')::boolean = false
  and (atum.chat_memory_effect_cancel(:'owner_a', :'eff_inbox_local'::uuid)->>'reason') = 'not_cancellable_kind',
  'Sol R1 P1-2: chat_memory_effect_cancel refuses open local memory, skill, and inbox effects'
);

select ok(
  (atum.chat_memory_effect_close(:'eff_mem_fsync'::uuid, 'cancelled')->>'closed')::boolean = false
  and (atum.chat_memory_effect_close(:'eff_mem_fsync'::uuid, 'cancelled')->>'reason') = 'cannot_cancel_non_note'
  and (atum.chat_memory_effect_close(:'eff_skill_local'::uuid, 'cancelled')->>'reason') = 'cannot_cancel_non_note'
  and (atum.chat_memory_effect_close(:'eff_inbox_local'::uuid, 'cancelled')->>'reason') = 'cannot_cancel_non_note',
  'Sol R1 P1-2: chat_memory_effect_close refuses outcome=cancelled on non-note local effects'
);

-- Still 3 local effects open (memory, skill, inbox) -> STILL applying!
select is(
  atum.chat_memory_room_read(:'owner_a', '!rooma1:atumplatform.com')->>'enforcement',
  'applying',
  '§16 Amendment #4 (T4.2d / Sol R1 P1-2): room stays applying while active local memory/skill/inbox writers remain open'
);

-- Close skill & inbox via verified terminal outcomes -> still 1 local memory effect open -> STILL applying!
select atum.chat_memory_effect_close(:'eff_skill_local'::uuid, 'committed');
select atum.chat_memory_effect_close(:'eff_inbox_local'::uuid, 'terminated');
select is(
  atum.chat_memory_room_read(:'owner_a', '!rooma1:atumplatform.com')->>'enforcement',
  'applying',
  '§16 Amendment #4 (T4.2d): room stays applying until final local memory writer closes after fsync'
);

-- Close slow-fsync memory write -> NOW zero open effects -> ON becomes 'confirmed'!
select atum.chat_memory_effect_close(:'eff_mem_fsync'::uuid, 'committed');
select is(
  atum.chat_memory_room_read(:'owner_a', '!rooma1:atumplatform.com')->>'enforcement',
  'confirmed',
  '§7.3 & §16 Amendment #4: room becomes confirmed ONLY after all open/claimed effects close'
);

-- Verify CHECK constraints reject direct SQL cancellation of a claimed note OR any non-note effect.
select throws_ok(
  $$insert into atum_private.chat_memory_effect(owner, room_id, kind, state, commit_by, claimed_at, claimed_by, closed_at, outcome)
    values ('00000000-0000-4000-8000-000000000001', '!chk:atumplatform.com', 'note', 'closed', clock_timestamp(), clock_timestamp(), 'gate', clock_timestamp(), 'cancelled')$$,
  '23514', null,
  'CHECK constraint prohibits outcome=cancelled when claimed_at is non-null'
);
select throws_ok(
  $$insert into atum_private.chat_memory_effect(owner, room_id, kind, state, commit_by, closed_at, outcome)
    values ('00000000-0000-4000-8000-000000000001', '!chk2:atumplatform.com', 'memory', 'closed', clock_timestamp(), clock_timestamp(), 'cancelled')$$,
  '23514', null,
  'Sol R1 P1-2: CHECK constraint prohibits outcome=cancelled on non-note local effect'
);

-- ── 8. S10 Account Erasure (§10) ────────────────────────────────────────────

-- Populate ALL FOUR tables for owner_erase:
-- 1) open an effect before ON, 2) turn ON roomer (populates owner, room, effect, capability).
select (atum.chat_memory_effect_open(:'owner_erase', '!roomer:atumplatform.com', null, 'inbox')->>'effectId') as eff_erase \gset
select atum.chat_memory_set(:'owner_erase', '!roomer:atumplatform.com', true, 0, gen_random_uuid());

select ok(
  (select count(*) from atum_private.chat_memory_owner where owner = :'owner_erase') = 1
  and (select count(*) from atum_private.chat_memory_room where owner = :'owner_erase') = 1
  and (select count(*) from atum_private.chat_memory_effect where owner = :'owner_erase') = 1
  and (select count(*) from atum_private.chat_memory_capability where owner = :'owner_erase') = 1,
  'S10 setup: owner_erase has rows in all four chat_memory tables'
);

-- Snapshot surviving owner_a counts before erasure.
select
  (select count(*) from atum_private.chat_memory_owner where owner = :'owner_a') as surv_owner_cnt,
  (select count(*) from atum_private.chat_memory_room where owner = :'owner_a') as surv_room_cnt,
  (select count(*) from atum_private.chat_memory_effect where owner = :'owner_a') as surv_eff_cnt,
  (select count(*) from atum_private.chat_memory_capability where owner = :'owner_a') as surv_cap_cnt
\gset

-- Execute real S10 shutdown + account_deletion_erase_principal chain for owner_erase.
select gen_random_uuid()::text as erase_req \gset
insert into atum_private.account_deletion_requests(
  id, principal, idempotency_key, body_digest, recovery_bearer_hash,
  status_token_hash, mas_subject, completes_by, apple_code_presented
) values (
  :'erase_req'::uuid, :'owner_erase', 'cm-erase-0642', repeat('a', 64), repeat('b', 64),
  repeat('c', 64), 'CmOwnerErase0642', clock_timestamp() + interval '29 days', false
);
update atum.principals set state = 'deleting' where id = :'owner_erase';
select atum.account_deletion_confirm_lock(:'erase_req'::uuid, repeat('c', 64));

-- Post-fence final write attempt during deletion is DENIED and writes nothing.
select throws_ok(
  format($$select atum.chat_memory_set(%L, '!roomer:atumplatform.com', false, 1, gen_random_uuid())$$, :'owner_erase'),
  '42501', 'chat_memory_denied',
  'S10: deleting principal cannot execute concurrent final chat_memory_set'
);
select throws_ok(
  format($$select atum.chat_memory_effect_open(%L, '!roomer:atumplatform.com', null, 'memory')$$, :'owner_erase'),
  '42501', 'chat_memory_denied',
  'S10: deleting principal cannot open new effect'
);

insert into atum_private.account_deletion_steps(request, system, ordinal, state)
select :'erase_req'::uuid, s, o, case when s = 'principal' then 'running' else 'done' end
from unnest(array[
  'turns_and_cloud','apps_and_agents','drive','knowledge','storage',
  'commerce','apple_and_google','matrix','telemetry','principal'
]) with ordinality t(s, o);

select atum_private.account_deletion_operator_prepare(:'erase_req'::uuid, 'ops.chatmemory.test') as erase_prep \gset
select atum_private.account_deletion_operator_shutdown(
  :'erase_req'::uuid,
  'ops.chatmemory.test',
  :'erase_prep'::jsonb,
  '{"drained":true,"stopped":true,"credentialsRevoked":true,"storageFenced":true,"workspaceReconciled":true}'
);

set local session authorization account_deletion_verifier;
select atum_private.account_deletion_attest_legacy(:'erase_req'::uuid, :'owner_erase', null, null, repeat('d', 64));
reset session authorization;
set local session authorization account_deletion_operator;
select atum_private.account_deletion_operator_legacy(:'erase_req'::uuid, 'ops.chatmemory.test', null, null);
reset session authorization;

-- Simulated transient failure before commit + retry succeeds cleanly.
savepoint s10_retry_0642;
select lives_ok(
  format('select atum_private.account_deletion_erase_principal(%L,%L,%L)', :'erase_req', :'owner_erase', 'ops.chatmemory.test'),
  'S10: first attempt executes deployed 0642 hook cleanly before simulated rollback'
);
rollback to savepoint s10_retry_0642;

select lives_ok(
  format('select atum_private.account_deletion_erase_principal(%L,%L,%L)', :'erase_req', :'owner_erase', 'ops.chatmemory.test'),
  'S10: account_deletion_erase_principal executes deployed 0642 chat_memory_erase_principal hook cleanly'
);

select ok(
  (select count(*) from atum_private.chat_memory_owner where owner = :'owner_erase') = 0
  and (select count(*) from atum_private.chat_memory_room where owner = :'owner_erase') = 0
  and (select count(*) from atum_private.chat_memory_effect where owner = :'owner_erase') = 0
  and (select count(*) from atum_private.chat_memory_capability where owner = :'owner_erase') = 0,
  'S10: all four chat_memory tables are completely erased for owner_erase'
);

-- Terminal 0259 brain_memory_control row MUST remain untouched!
select ok(
  exists (
    select 1 from atum_private.brain_memory_control
    where owner = :'owner_erase' and state = 'forgotten'
  ),
  'S10: terminal 0259 brain_memory_control forgotten row survives erasure untouched'
);

-- Surviving owner_a MUST be completely untouched!
select ok(
  (select count(*) from atum_private.chat_memory_owner where owner = :'owner_a') = :'surv_owner_cnt'::bigint
  and (select count(*) from atum_private.chat_memory_room where owner = :'owner_a') = :'surv_room_cnt'::bigint
  and (select count(*) from atum_private.chat_memory_effect where owner = :'owner_a') = :'surv_eff_cnt'::bigint
  and (select count(*) from atum_private.chat_memory_capability where owner = :'owner_a') = :'surv_cap_cnt'::bigint,
  'S10: surviving owner_a chat_memory rows are completely untouched'
);

-- T6.11: Second agent room_a2 under owner_a operates completely independently of room_a1.
select atum.chat_memory_capability_observe(:'owner_a', :'agent_a2', '!rooma2:atumplatform.com', 1, :'host_b', :'inc_a2'::text);
select ok(
  (atum.chat_memory_set(:'owner_a', '!rooma2:atumplatform.com', true, 0, gen_random_uuid())->>'outcome') = 'ok'
  and (atum.chat_memory_room_read(:'owner_a', '!rooma2:atumplatform.com')->>'state') = 'excluded'
  and (atum.chat_memory_room_read(:'owner_a', '!rooma2:atumplatform.com')->>'generation')::bigint = 5
  and (atum.chat_memory_room_read(:'owner_a', '!rooma1:atumplatform.com')->>'generation')::bigint = 4
  and jsonb_array_length(atum.chat_memory_list(:'owner_a')->'rooms') = 2,
  'T6.11: Two agents under same owner maintain independent room rows'
);

-- Replay of chat_memory_erase_principal is idempotent and post-erasure writes remain denied.
select lives_ok(
  format('select atum_private.chat_memory_erase_principal(%L)', :'owner_erase'),
  'S10: replay of chat_memory_erase_principal is idempotent'
);
select throws_ok(
  format($$select atum.chat_memory_set(%L, '!roomer:atumplatform.com', true, 0, gen_random_uuid())$$, :'owner_erase'),
  '42501', 'chat_memory_denied',
  'S10: erased principal remains permanently denied from chat_memory_set'
);

select * from finish();
rollback;
