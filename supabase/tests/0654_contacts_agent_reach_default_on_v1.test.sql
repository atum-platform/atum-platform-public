-- REQ-BOT-COMMS-SETTINGS-AND-CONTACTS-DEFAULT-01 (Migration 0654):
-- Personal-agent Contacts reachability default-ON (friends / contactsReach = true,
-- $0.50/contact, $10/month total) with strict funding, runtime, admission-stop,
-- blocklist, sticky-disable, personal-only, and explicit-row preservation guards.
\set ON_ERROR_STOP on
begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select no_plan();

-- ── 1. Schema defaults, client-trust & least-privilege ACLs ──────────────────

select ok(
  pg_get_expr(d.adbin, d.adrelid) like '%friends%',
  'agent_public_access.audience_mode default is friends'
)
from pg_attribute a
join pg_attrdef d on d.adrelid = a.attrelid and d.adnum = a.attnum
where a.attrelid = 'atum_private.agent_public_access'::regclass
  and a.attname = 'audience_mode'
  and not a.attisdropped;

select ok(
  pg_get_expr(d.adbin, d.adrelid) = 'true',
  'agent_public_access.contacts_reach default is true'
)
from pg_attribute a
join pg_attrdef d on d.adrelid = a.attrelid and d.adnum = a.attnum
where a.attrelid = 'atum_private.agent_public_access'::regclass
  and a.attname = 'contacts_reach'
  and not a.attisdropped;

select ok(
  not has_table_privilege('anon', t, 'select,insert,update,delete')
  and not has_table_privilege('authenticated', t, 'select,insert,update,delete')
  and not has_table_privilege('service_role', t, 'select,insert,update,delete'),
  'zero direct table grants preserved on ' || t
)
from unnest(array[
  'atum_private.agent_public_access',
  'atum_private.agent_stranger_blocks',
  'atum_private.personal_contacts',
  'atum_private.audience_admission_stops'
]) t;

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
  'atum.agent_public_access_read(uuid,uuid)',
  'atum.agent_public_access_write(uuid,uuid,bigint,jsonb)',
  'atum.public_agent_start_context(uuid,text,text,text,text)',
  'atum.public_agent_start_bind(uuid,uuid,text,text)',
  'atum.contact_reach_bind(uuid,uuid,text)'
]) f
join pg_proc p on p.oid = to_regprocedure(f);

select ok(
  p.prosecdef
  and p.proconfig @> array['search_path=pg_catalog, pg_temp']
  and has_function_privilege('atum_ratelimit_preparer', p.oid, 'EXECUTE')
  and not has_function_privilege('public', p.oid, 'EXECUTE')
  and not has_function_privilege('anon', p.oid, 'EXECUTE')
  and not has_function_privilege('authenticated', p.oid, 'EXECUTE')
  and not has_function_privilege('service_role', p.oid, 'EXECUTE'),
  'atum.invite_guard_agent_policies() remains strictly atum_ratelimit_preparer-only'
)
from pg_proc p where p.oid = 'atum.invite_guard_agent_policies()'::regprocedure;

select ok(
  p.proconfig @> array['search_path=pg_catalog, pg_temp']
  and not has_function_privilege('public', p.oid, 'EXECUTE')
  and not has_function_privilege('anon', p.oid, 'EXECUTE')
  and not has_function_privilege('authenticated', p.oid, 'EXECUTE')
  and not has_function_privilege('service_role', p.oid, 'EXECUTE'),
  'atum_private.agent_contacts_add_carry has pinned search_path and zero execute grants'
)
from pg_proc p where p.oid = 'atum_private.agent_contacts_add_carry(uuid,uuid,date,bigint)'::regprocedure;

-- ── 2. Fixtures: Alice (A1 primary, A2 secondary), Bob (manual), Carol (stranger), Dave (invite), Erin (manual) ──

select set_config('t.issuer', 'https://auth.atumplatform.com/', true);
select
  (atum.matrix_resolve_principal(current_setting('t.issuer'), 'Alice0654')->>'principal') as alice,
  (atum.matrix_resolve_principal(current_setting('t.issuer'), 'Bob0654')->>'principal') as bob,
  (atum.matrix_resolve_principal(current_setting('t.issuer'), 'Carol0654')->>'principal') as carol,
  (atum.matrix_resolve_principal(current_setting('t.issuer'), 'Dave0654')->>'principal') as dave,
  (atum.matrix_resolve_principal(current_setting('t.issuer'), 'Erin0654')->>'principal') as erin
\gset

select atum.matrix_human_user_record(:'alice', current_setting('t.issuer'), 'Alice0654', '@alice0654:atumplatform.com');
select atum.matrix_human_user_record(:'bob', current_setting('t.issuer'), 'Bob0654', '@bob0654:atumplatform.com');
select atum.matrix_human_user_record(:'carol', current_setting('t.issuer'), 'Carol0654', '@carol0654:atumplatform.com');
select atum.matrix_human_user_record(:'dave', current_setting('t.issuer'), 'Dave0654', '@dave0654:atumplatform.com');
select atum.matrix_human_user_record(:'erin', current_setting('t.issuer'), 'Erin0654', '@erin0654:atumplatform.com');

select atum.matrix_assign_agent(:'alice', current_setting('t.issuer'), 'AgentA10654', '@agent-0654aaaa000000000001:atumplatform.com') as agent_a1 \gset
select '@' || (atum.matrix_agent_create_begin(
  :'alice', '06540000-0000-4000-8000-0000000000a2', 'Alice Second 0654'
)->>'username') || ':atumplatform.com' as agent_a2_mxid \gset
select (atum.matrix_agent_create_finish(
  :'alice', '06540000-0000-4000-8000-0000000000a2', current_setting('t.issuer'), 'AgentA20654', :'agent_a2_mxid'
)->'agent'->>'principal') as agent_a2 \gset

insert into atum_private.agent_runtime(agent, owner, runtime, computer, state, desired) values
  (:'agent_a1', :'alice', 'hermes', gen_random_uuid(), 'active', 'running'),
  (:'agent_a2', :'alice', 'hermes', gen_random_uuid(), 'active', 'running');

-- Save Bob & Erin as manual contacts, Dave as invite-origin (unkept), Carol not a contact.
insert into atum_private.personal_contact_books(owner, revision) values (:'alice', 1) on conflict do nothing;
select atum.contact_save(:'alice', (select revision from atum_private.personal_contact_books where owner = :'alice'), '@bob0654:atumplatform.com', 'Bob', null, null, 'desktop');
select atum.contact_save(:'alice', (select revision from atum_private.personal_contact_books where owner = :'alice'), '@erin0654:atumplatform.com', 'Erin', null, null, 'desktop');
insert into atum_private.personal_contacts(owner, subject, updated_via, origin)
values (:'alice', :'dave', 'server', 'invite');

-- ── 3. Default Contacts-only ON read (revision = 0, no row) & unfunded fail-closed ──

select ok(
  atum.agent_public_access_read(:'alice', :'agent_a1') @>
    '{"audienceMode":"friends","contactsReach":true,"contactMonthlyMicroUsd":500000,"contactsMonthlyBudgetMicroUsd":10000000,"publicDiscoverable":false,"strangerMonthlyMicroUsd":0,"payerMode":"owner_capped","fundingReady":false,"revision":0}'::jsonb,
  'default revision=0 read returns Contacts-only ON with $0.50/$10 caps and fundingReady=false when unfunded'
);
select is(
  (select count(*)::int from atum_private.agent_public_access where agent = :'agent_a1'),
  0,
  'agent_public_access_read creates no row on default read'
);

-- Unfunded owner MUST fail closed on invite_guard, start_context, AND contact_reach_bind (never overspend!).
select is(
  (atum.invite_guard_agent_policies())->'@agent-0654aaaa000000000001:atumplatform.com',
  null::jsonb,
  'unfunded default-ON agent is omitted from invite_guard_agent_policies'
);
select throws_ok(
  format('select atum.public_agent_start_context(%L::uuid, null, null, null, %L)',
    :'bob', '@alice0654:atumplatform.com'),
  '42501', 'public_agent_unavailable',
  'unfunded default-ON owner fails closed in public_agent_start_context (zero balance oracle)'
);
select throws_ok(
  format('select atum.contact_reach_bind(%L::uuid, %L::uuid, %L)',
    :'bob', :'agent_a1', '!bob_unfunded_0654:atumplatform.com'),
  '42501', 'public_agent_unavailable',
  'unfunded default-ON owner fails closed in contact_reach_bind'
);

-- Revision zero is already ON. Only expansions require operational readiness.
select throws_ok(
  format('select atum.agent_public_access_write(%L, %L, 0, %L)',
    :'alice', :'agent_a1', '{"audienceMode":"friends","contactMonthlyMicroUsd":600000}'),
  'PT409', 'funding_required', 'raising only the per-contact cap requires funding'
);
select throws_ok(
  format('select atum.agent_public_access_write(%L, %L, 0, %L)',
    :'alice', :'agent_a1', '{"audienceMode":"anyone_requests","contactsReach":false}'),
  'PT409', 'funding_required', 'turning Contacts off cannot also enable unfunded strangers'
);
savepoint narrow;
select atum.audience_admission_stop_set('contacts', true, '0654-narrow');
update atum_private.agent_runtime set state = 'moving', handover = gen_random_uuid(),
  target_runtime = 'controller', desired = 'stopped' where agent in (:'agent_a1', :'agent_a2');
select ok(
  atum.agent_public_access_write(:'alice', :'agent_a1', 0,
    '{"audienceMode":"friends","contactsReach":false}') @> '{"contactsReach":false,"revision":1}',
  'Off works while unfunded, moving, stopped and paused'
);
select throws_ok(
  format('select atum.agent_public_access_write(%L, %L, 0, %L)',
    :'alice', :'agent_a1', '{"audienceMode":"friends","contactsReach":true}'),
  'PT409', 'matrix_conflict', 'a stale revision zero cannot undo Off'
);
select ok(
  atum.agent_public_access_write(:'alice', :'agent_a2', 0,
    '{"audienceMode":"friends","contactMonthlyMicroUsd":250000,"contactsMonthlyBudgetMicroUsd":500000}') @>
    '{"contactsReach":true,"contactMonthlyMicroUsd":250000,"contactsMonthlyBudgetMicroUsd":500000,"revision":1}',
  'lowering both caps works while unfunded, moving, stopped and paused'
);
-- Restore the untouched revision-zero fixtures before exercising first admission.
rollback to narrow;

-- ── 4. Funded default-ON admission (NO agent_public_access row required!) ────

select ledger.topup(:'alice', 50000000, 'topup-0654-1', '0654-fund-alice-1');

select is(
  (atum.agent_public_access_read(:'alice', :'agent_a1')->>'fundingReady')::boolean,
  true,
  'funded owner reports fundingReady=true on revision=0'
);
select is(
  (atum.invite_guard_agent_policies())->>'@agent-0654aaaa000000000001:atumplatform.com',
  'anyone',
  'funded active/running default-ON agent emits anyone in invite_guard_agent_policies'
);

select atum.audience_admission_stop_set('stranger', true, '0654-stranger-stop');
select throws_ok(
  format('select atum.agent_public_access_write(%L, %L, 0, %L)',
    :'alice', :'agent_a1', '{"audienceMode":"anyone_front_desk","strangerMonthlyMicroUsd":500000}'),
  'PT503', 'stranger_admission_paused', 'cannot open stranger admission during the stranger stop'
);
select atum.audience_admission_stop_set('stranger', false, '0654-stranger-clear');

-- Manual contact Bob is admitted and binds with zero agent_public_access row!
select is(
  atum.public_agent_start_context(:'bob', null, null, null, '@alice0654:atumplatform.com')->>'accessKind',
  'contact',
  'manual contact Bob is admitted under default-ON with no policy row'
);
select is(
  atum.public_agent_start_context(:'bob', null, null, null, '@alice0654:atumplatform.com')->>'audienceMode',
  'friends',
  'default-ON context reports audienceMode=friends'
);
select set_config('t.bob_bind', (
  atum.contact_reach_bind(:'bob', :'agent_a1', '!bob_default_on_0654:atumplatform.com')
)::text, true);
select is((current_setting('t.bob_bind')::jsonb)->>'bindAs', 'contact', 'Bob binds as contact under default-ON');
select is(((current_setting('t.bob_bind')::jsonb)->>'created')::boolean, true, 'Bob reach row created under default-ON');
select is(
  (select monthly_micro_usd from atum_private.guest_contacts where agent = :'agent_a1' and mxid = '@bob0654:atumplatform.com'),
  500000::bigint,
  'default-ON bind enforces $0.50 (500_000 micro-USD) per-contact cap'
);
select is(
  (atum.agent_public_access_read(:'alice', :'agent_a1')->>'contactsAllocatedMicroUsd')::bigint,
  500000::bigint,
  'revision=0 read reflects 500_000 allocated from default-ON bind'
);

select ok(
  atum.public_agent_start_context(:'bob', null, null, null, '@alice0654:atumplatform.com') @>
    '{"accessKind":"contact","existingRoom":"!bob_default_on_0654:atumplatform.com"}',
  'existing Contacts rooms still require Shell reach and a live contact bind'
);
-- Non-contact Carol and invite-origin Dave (OD-7=No) are strictly refused!
select throws_ok(
  format('select atum.public_agent_start_context(%L::uuid, null, null, null, %L)',
    :'carol', '@alice0654:atumplatform.com'),
  '42501', 'friends_only',
  'stranger Carol is refused with friends_only under default-ON'
);
select throws_ok(
  format('select atum.public_agent_start_bind(%L::uuid, %L::uuid, %L, %L)',
    :'carol', :'agent_a1', '!carol_stranger_0654:atumplatform.com', 'Hi'),
  '42501', 'public_agent_unavailable',
  'stranger Carol cannot create a stranger session under default-ON'
);
select throws_ok(
  format('select atum.public_agent_start_context(%L::uuid, null, null, null, %L)',
    :'dave', '@alice0654:atumplatform.com'),
  '42501', 'friends_only',
  'invite-origin contact Dave without Keep is refused with friends_only under default-ON'
);

-- ── 5. Strict safety gates under default-ON (stop, payer stop, runtime, block, sticky disable) ──

-- Contacts admission stop -> PT503 contacts_reach_paused + omitted from invite_guard!
select atum.audience_admission_stop_set('contacts', true, '0654-stop');
select is(
  (atum.invite_guard_agent_policies())->'@agent-0654aaaa000000000001:atumplatform.com',
  null::jsonb,
  'contacts stop removes default-ON agent from invite_guard_agent_policies'
);
select throws_ok(
  format('select atum.public_agent_start_context(%L::uuid, null, null, null, %L)',
    :'erin', '@alice0654:atumplatform.com'),
  'PT503', 'contacts_reach_paused',
  'contacts stop refuses manual contact Erin in public_agent_start_context with PT503'
);
select throws_ok(
  format('select atum.contact_reach_bind(%L::uuid, %L::uuid, %L)',
    :'erin', :'agent_a1', '!erin_stop_0654:atumplatform.com'),
  'PT503', 'contacts_reach_paused',
  'contacts stop refuses manual contact Erin in contact_reach_bind with PT503'
);
select atum.audience_admission_stop_set('contacts', false, '0654-clear');

-- Payer stop -> fail closed!
insert into atum_private.hermes_payer_stops(payer, reason) values (:'alice', '0654-payer-stop');
select throws_ok(
  format('select atum.public_agent_start_context(%L::uuid, null, null, null, %L)',
    :'erin', '@alice0654:atumplatform.com'),
  '42501', 'public_agent_unavailable',
  'payer stop fails closed under default-ON in public_agent_start_context'
);
select throws_ok(
  format('select atum.contact_reach_bind(%L::uuid, %L::uuid, %L)',
    :'erin', :'agent_a1', '!erin_pstop_0654:atumplatform.com'),
  '42501', 'public_agent_unavailable',
  'payer stop fails closed under default-ON in contact_reach_bind'
);
select throws_ok(
  format('select atum.public_agent_start_context(%L, null, null, null, %L)',
    :'bob', '@alice0654:atumplatform.com'),
  '42501', 'public_agent_unavailable', 'payer stop also denies already-bound Contacts rooms'
);
select throws_ok(
  format('select atum.public_agent_start_bind(%L, %L, %L, null)',
    :'bob', :'agent_a1', '!bob_delayed_0654:atumplatform.com'),
  '42501', 'public_agent_unavailable', 'a delayed stranger bind cannot reuse a stopped Contacts room'
);
delete from atum_private.hermes_payer_stops where payer = :'alice';

-- Runtime desired = stopped -> fail closed!
update atum_private.agent_runtime set desired = 'stopped' where agent = :'agent_a1';
select throws_ok(
  format('select atum.public_agent_start_context(%L::uuid, null, null, null, %L)',
    :'erin', '@alice0654:atumplatform.com'),
  '42501', 'public_agent_unavailable',
  'stopped runtime fails closed under default-ON'
);
update atum_private.agent_runtime set desired = 'running' where agent = :'agent_a1';

-- Sticky owner disable (guest_contacts source='owner', enabled=false) -> friends_only!
insert into atum_private.guest_contacts(owner, agent, mxid, room, enabled, monthly_micro_usd, source)
values (:'alice', :'agent_a1', '@erin0654:atumplatform.com', '!erin_sticky_0654:atumplatform.com', false, 500000, 'owner');
select throws_ok(
  format('select atum.public_agent_start_context(%L::uuid, null, null, null, %L)',
    :'erin', '@alice0654:atumplatform.com'),
  '42501', 'friends_only',
  'sticky owner disable stays refused under default-ON in start_context'
);
select throws_ok(
  format('select atum.contact_reach_bind(%L::uuid, %L::uuid, %L)',
    :'erin', :'agent_a1', '!erin_sticky_0654:atumplatform.com'),
  '42501', 'friends_only',
  'sticky owner disable stays refused under default-ON in contact_reach_bind'
);

-- Exercise first-row carry through the same source guard as conversion and S10.
savepoint conversion;
select atum.guest_contact_set(:'alice', :'agent_a1', '@bob0654:atumplatform.com',
  '!bob_default_on_0654:atumplatform.com', true, 250000);
select is(
  (select contacts_carry_micro_usd from atum_private.agent_public_access where agent = :'agent_a1'),
  500000::bigint, 'conversion to an owner friend carries the full original default allocation'
);
rollback to conversion;

savepoint visitor_erasure;
insert into atum_private.account_deletion_requests(
  id, principal, idempotency_key, body_digest, recovery_bearer_hash,
  status_token_hash, mas_subject, completes_by, apple_code_presented
) values (
  gen_random_uuid(), :'bob', 'erasure-0654', repeat('1',64), repeat('2',64),
  repeat('3',64), 'Bob0654', clock_timestamp() + interval '29 days', false
);
update atum.principals set state = 'deleting' where id = :'bob';
select atum_private.contacts_reach_s10_prelock(:'bob');
delete from atum_private.guest_contacts where mxid = '@bob0654:atumplatform.com';
select is(
  (select contacts_carry_micro_usd from atum_private.agent_public_access where agent = :'agent_a1'),
  500000::bigint, 'S10 visitor deletion carries into a surviving owner’s first policy'
);
rollback to visitor_erasure;

savepoint owner_erasure;
insert into atum_private.account_deletion_requests(
  id, principal, idempotency_key, body_digest, recovery_bearer_hash,
  status_token_hash, mas_subject, completes_by, apple_code_presented
) values (
  gen_random_uuid(), :'alice', 'erasure-0654', repeat('1',64), repeat('2',64),
  repeat('3',64), 'Alice0654', clock_timestamp() + interval '29 days', false
);
update atum.principals set state = 'deleting' where id = :'alice';
select atum_private.contacts_reach_s10_prelock(:'alice');
delete from atum_private.guest_contacts where owner = :'alice';
select is(
  (select count(*)::int from atum_private.agent_public_access where owner = :'alice'),
  0, 'S10 owner deletion never creates a policy to hold carry'
);
rollback to owner_erasure;

-- Per-contact block of Bob (when NO policy row existed yet!) blocks Bob AND preserves Rule 0 carry!
select atum.agent_contact_block(:'alice', :'agent_a1', '@bob0654:atumplatform.com', false);
select throws_ok(
  format('select atum.public_agent_start_context(%L::uuid, null, null, null, %L)',
    :'bob', '@alice0654:atumplatform.com'),
  '42501', 'public_agent_unavailable',
  'blocked contact Bob gets generic public_agent_unavailable under default-ON'
);
select is(
  (select contacts_carry_micro_usd from atum_private.agent_public_access where agent = :'agent_a1'),
  500000::bigint,
  'Rule 0 carry preserved via agent_contacts_add_carry even when no policy row existed prior to block'
);

select throws_ok(
  format('select atum.agent_public_access_write(%L, %L, 0, %L)',
    :'alice', :'agent_a1', '{"audienceMode":"only_me"}'),
  'PT409', 'matrix_conflict', 'materializing carry invalidates a stale revision zero'
);
insert into atum_private.hermes_payer_stops(payer, reason) values (:'alice', '0654-carry-stop');
select isnt(
  atum.invite_guard_agent_policies()->>'@agent-0654aaaa000000000001:atumplatform.com',
  'anyone', 'a carry-only row does not bypass Contacts funding checks'
);
delete from atum_private.hermes_payer_stops where payer = :'alice';

-- ── 6. One-tap Off, cap edits, re-enable & explicit-row preservation on agent_a2 ──

-- Bind Erin on agent_a2 under default-ON (no policy row yet), then one-tap toggle OFF!
select atum.contact_reach_bind(:'erin', :'agent_a2', '!erin_a2_0654:atumplatform.com');
update atum_private.agent_runtime set desired = 'stopped' where agent = :'agent_a2';
select atum.audience_admission_stop_set('contacts', true, '0654-off');
insert into atum_private.hermes_payer_stops(payer, reason) values (:'alice', '0654-off');
select ok(
  atum.agent_public_access_write(:'alice', :'agent_a2', 0, '{"audienceMode":"only_me"}'::jsonb) @>
    '{"audienceMode":"only_me","contactsReach":false,"revision":1}'::jsonb,
  'one-tap Off (audienceMode=only_me) succeeds cleanly from revision=0 and sets contactsReach=false'
);
delete from atum_private.hermes_payer_stops where payer = :'alice';
select atum.audience_admission_stop_set('contacts', false, '0654-off-clear');
update atum_private.agent_runtime set desired = 'running' where agent = :'agent_a2';
select is(
  (select enabled from atum_private.guest_contacts where agent = :'agent_a2' and mxid = '@erin0654:atumplatform.com'),
  false,
  'one-tap Off from revision=0 closes enabled default-ON reach rows'
);
select throws_ok(
  format('select atum.public_agent_start_context(%L::uuid, null, %L, null)',
    :'erin', :'agent_a2_mxid'),
  '42501', 'public_agent_unavailable',
  'explicit only_me row (revision >= 1) is strictly honored and refuses manual contacts'
);
select is(
  (atum.invite_guard_agent_policies())->:'agent_a2_mxid',
  null::jsonb,
  'explicit only_me row is excluded from invite_guard_agent_policies'
);

-- Turning back ON from explicit only_me enforces contacts stop & succeeds once cleared!
select atum.audience_admission_stop_set('contacts', true, '0654-reenable-stop');
select throws_ok(
  format('select atum.agent_public_access_write(%L::uuid, %L::uuid, 1, %L::jsonb)',
    :'alice', :'agent_a2', '{"audienceMode":"friends","contactsReach":true}'),
  'PT503', 'contacts_reach_paused',
  're-enabling reach from explicit only_me enforces contacts admission stop'
);
select atum.audience_admission_stop_set('contacts', false, '0654-reenable-clear');
select ok(
  atum.agent_public_access_write(:'alice', :'agent_a2', 1,
    '{"audienceMode":"friends","contactsReach":true,"contactMonthlyMicroUsd":250000,"contactsMonthlyBudgetMicroUsd":5000000}'::jsonb) @>
    '{"audienceMode":"friends","contactsReach":true,"contactMonthlyMicroUsd":250000,"contactsMonthlyBudgetMicroUsd":5000000,"revision":2}'::jsonb,
  'owner can turn back ON and edit per-contact & monthly caps cleanly'
);

-- Explicit friends + contactsReach=false row is preserved and refuses manual contacts!
select ok(
  atum.agent_public_access_write(:'alice', :'agent_a2', 2,
    '{"audienceMode":"friends","contactsReach":false}'::jsonb) @>
    '{"audienceMode":"friends","contactsReach":false,"revision":3}'::jsonb,
  'owner can turn Contacts reach OFF while staying in friends mode'
);
select throws_ok(
  format('select atum.public_agent_start_context(%L::uuid, null, %L, null)',
    :'erin', :'agent_a2_mxid'),
  '42501', 'friends_only',
  'explicit friends + contactsReach=false row refuses manual contacts with friends_only'
);

-- Client-trust: server-owned fields rejected.
select throws_ok(
  format('select atum.agent_public_access_write(%L::uuid, %L::uuid, 3, %L::jsonb)',
    :'alice', :'agent_a2', '{"audienceMode":"friends","contactsCarryMicroUsd":0}'),
  '22023', 'matrix_invalid',
  'client-trust: server-owned columns rejected in agent_public_access_write'
);

-- ── 7. Strictly personal agents only (company agents & app bots NEVER admitted) ──

select gen_random_uuid() as org_owner, gen_random_uuid() as org_agent \gset
insert into atum.principals(id, kind, state) values
  (:'org_owner', 'organization', 'active'),
  (:'org_agent', 'agent', 'active');
insert into atum.assistants(principal, owner_principal, identity_id, display_name, status)
values (:'org_agent', :'org_owner', gen_random_uuid(), 'Company Bot 0654', 'active');
insert into atum.matrix_agents(principal, owner, issuer, mas_user, matrix_user, app_id)
values (:'org_agent', :'org_owner', current_setting('t.issuer'), 'OrgBot0654', '@agent-0654cccc000000000001:atumplatform.com', null);
insert into atum_private.agent_runtime(agent, owner, runtime, computer, state, desired)
values (:'org_agent', :'org_owner', 'hermes', gen_random_uuid(), 'active', 'running');

select throws_ok(
  format('select atum.agent_public_access_read(%L::uuid, %L::uuid)', :'org_owner', :'org_agent'),
  'P0001', 'matrix_denied',
  'company/organization agent is denied by agent_public_access_read'
);
select throws_ok(
  format('select atum.public_agent_start_context(%L::uuid, null, %L, null)',
    :'bob', '@agent-0654cccc000000000001:atumplatform.com'),
  '42501', 'public_agent_unavailable',
  'company/organization agent is refused by public_agent_start_context'
);
select is(
  (atum.invite_guard_agent_policies())->'@agent-0654cccc000000000001:atumplatform.com',
  null::jsonb,
  'company/organization agent is excluded from invite_guard_agent_policies'
);

select throws_ok(
  format('select atum.contact_reach_bind(%L, %L, %L)',
    :'bob', :'org_agent', '!company_0654:atumplatform.com'),
  '42501', 'public_agent_unavailable', 'organization-owned bots cannot bind a Contacts room'
);

select * from finish();
rollback;
