-- Wave W2 (Migration 0643 / Track 2A): "My contacts can message my assistant".
-- Covers plan §6.1–§6.7, §7.1–§7.2, §10, §11 (R-10, R-12, R-12a, R-12b, R-12c, R-13, R-14,
-- R-15, R-16, R-17, R-18, R-19, R-20, R-22a, R-22b, R-22c, R-23, R-24, R-25, R-26, R-28, R-29,
-- R-30, R-32, R-34, R-36, R-39), OD-2 = Yes, OD-6 defaults, OD-7 = No, Client-Trust ACLs,
-- and S10 erasure parity.
-- Real multi-session concurrent races (R-11, R-21, R-22, R-31, R-35, R-37, R-38) and
-- full R -> C -> P rollback/reapply/data-drop (R-40, R-42) are proven on native PG 17.11.
\set ON_ERROR_STOP on
begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select no_plan();

-- ── 1. Schema, RLS, SECURITY DEFINER, search_path & least-privilege ACLs ─────

select ok(
  not has_table_privilege('anon', t, 'select,insert,update,delete')
  and not has_table_privilege('authenticated', t, 'select,insert,update,delete')
  and not has_table_privilege('service_role', t, 'select,insert,update,delete'),
  'existing zero direct table grants preserved on ' || t
)
from unnest(array[
  'atum_private.agent_public_access',
  'atum_private.stranger_sessions',
  'atum_private.agent_stranger_blocks',
  'atum_private.personal_contacts',
  'atum_private.audience_admission_stops'
]) t;

select ok(
  not has_table_privilege('anon', 'atum_private.guest_contacts', 'select,insert,update,delete')
  and not has_table_privilege('authenticated', 'atum_private.guest_contacts', 'select,insert,update,delete'),
  'guest_contacts grants zero privileges to anon/authenticated'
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
  'atum.guest_usage_ceiling(uuid,uuid,uuid,text)',
  'atum.guest_contact_bind_intro(uuid,uuid,text,text,bigint)',
  'atum.agent_public_access_read(uuid,uuid)',
  'atum.agent_public_access_write(uuid,uuid,bigint,jsonb)',
  'atum.agent_stranger_approve(uuid,uuid,uuid,boolean,bigint)',
  'atum.agent_stranger_block(uuid,uuid,uuid,boolean)',
  'atum.agent_contact_block(uuid,uuid,text,boolean)',
  'atum.public_agent_start_context(uuid,text,text,text)',
  'atum.public_agent_start_context(uuid,text,text,text,text)',
  'atum.public_agent_start_bind(uuid,uuid,text,text)',
  'atum.contact_reach_bind(uuid,uuid,text)',
  'atum.contact_reach_unbind(uuid,uuid,text)'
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
  f || ' has pinned search_path and zero execute grants'
)
from unnest(array[
  'atum_private.agent_contacts_add_carry(uuid,uuid,date,bigint)',
  'atum_private.guest_contacts_source_guard()',
  'atum_private.contacts_reach_s10_prelock(uuid)',
  'atum_private.contacts_close_reach_on_remove()'
]) f
join pg_proc p on p.oid = to_regprocedure(f);

-- ── 2. Fixtures: Alice (+ A1 primary, A2 secondary), Bob, Carol, Dave, Erin, Fiona ──

select set_config('t.issuer', 'https://auth.atumplatform.com/', true);
select
  (atum.matrix_resolve_principal(current_setting('t.issuer'), 'Alice0643')->>'principal') as alice,
  (atum.matrix_resolve_principal(current_setting('t.issuer'), 'Bob0643')->>'principal') as bob,
  (atum.matrix_resolve_principal(current_setting('t.issuer'), 'Carol0643')->>'principal') as carol,
  (atum.matrix_resolve_principal(current_setting('t.issuer'), 'Dave0643')->>'principal') as dave,
  (atum.matrix_resolve_principal(current_setting('t.issuer'), 'Erin0643')->>'principal') as erin,
  (atum.matrix_resolve_principal(current_setting('t.issuer'), 'Fiona0643')->>'principal') as fiona,
  (atum.matrix_resolve_principal(current_setting('t.issuer'), 'Grace0643')->>'principal') as grace
\gset

select atum.matrix_human_user_record(:'alice', current_setting('t.issuer'), 'Alice0643', '@alice0643:atumplatform.com');
select atum.matrix_human_user_record(:'bob', current_setting('t.issuer'), 'Bob0643', '@bob0643:atumplatform.com');
select atum.matrix_human_user_record(:'carol', current_setting('t.issuer'), 'Carol0643', '@carol0643:atumplatform.com');
select atum.matrix_human_user_record(:'dave', current_setting('t.issuer'), 'Dave0643', '@dave0643:atumplatform.com');
select atum.matrix_human_user_record(:'erin', current_setting('t.issuer'), 'Erin0643', '@erin0643:atumplatform.com');
select atum.matrix_human_user_record(:'fiona', current_setting('t.issuer'), 'Fiona0643', '@fiona0643:atumplatform.com');
select atum.matrix_human_user_record(:'grace', current_setting('t.issuer'), 'Grace0643', '@grace0643:atumplatform.com');

select atum.matrix_assign_agent(:'alice', current_setting('t.issuer'), 'AgentA10643', '@agent-0643aaaa000000000001:atumplatform.com') as agent_a1 \gset
select '@' || (atum.matrix_agent_create_begin(
  :'alice', '06430000-0000-4000-8000-0000000000a2', 'Alice Second 0643'
)->>'username') || ':atumplatform.com' as agent_a2_mxid \gset
select (atum.matrix_agent_create_finish(
  :'alice', '06430000-0000-4000-8000-0000000000a2', current_setting('t.issuer'), 'AgentA20643', :'agent_a2_mxid'
)->'agent'->>'principal') as agent_a2 \gset

insert into atum_private.agent_runtime(agent, owner, runtime, computer, state, desired) values
  (:'agent_a1', :'alice', 'hermes', gen_random_uuid(), 'active', 'running'),
  (:'agent_a2', :'alice', 'hermes', gen_random_uuid(), 'active', 'running');

-- ── 3. Policy model, defaults, preconditions & client-trust (§6.1, §6.7, 0654 default-ON) ──

select is(
  atum.agent_public_access_read(:'alice', :'agent_a1')->>'contactsReach',
  'true',
  '0654: default contactsReach is true (Contacts-only ON)'
);
select ok(
  atum.agent_public_access_read(:'alice', :'agent_a1') @>
    '{"audienceMode":"friends","contactMonthlyMicroUsd":500000,"contactsMonthlyBudgetMicroUsd":10000000}'::jsonb,
  'OD-6 + 0654: a fresh assistant reports friends mode with the approved $0.50/$10 caps'
);
select is(
  (atum.agent_public_access_read(:'alice', :'agent_a1')->>'contactsAllocatedMicroUsd')::bigint,
  0::bigint,
  'default contactsAllocatedMicroUsd is 0'
);

-- Client-trust: reject unknown / server-owned keys in agent_public_access_write.
select throws_ok(
  format('select atum.agent_public_access_write(%L::uuid, %L::uuid, 0, %L::jsonb)',
    :'alice', :'agent_a1', '{"audienceMode":"friends","contactsCarryMicroUsd":0}'),
  '22023', 'matrix_invalid',
  'client-trust: contactsCarryMicroUsd rejected in agent_public_access_write'
);
select throws_ok(
  format('select atum.agent_public_access_write(%L::uuid, %L::uuid, 0, %L::jsonb)',
    :'alice', :'agent_a1', '{"audienceMode":"only_me","contactsReach":true,"contactMonthlyMicroUsd":500000,"contactsMonthlyBudgetMicroUsd":10000000}'),
  '22023', 'matrix_invalid',
  'explicit contactsReach=true with audienceMode=only_me rejected'
);
select throws_ok(
  format('select atum.agent_public_access_write(%L::uuid, %L::uuid, 0, %L::jsonb)',
    :'alice', :'agent_a1', '{"audienceMode":"friends","contactsReach":true,"contactMonthlyMicroUsd":1000000,"contactsMonthlyBudgetMicroUsd":500000}'),
  '22023', 'matrix_invalid',
  'budget smaller than per-contact cap rejected'
);

-- Unfunded owner gets PT409 funding_required when raising reach budget above default or re-enabling from off.
select throws_ok(
  format('select atum.agent_public_access_write(%L::uuid, %L::uuid, 0, %L::jsonb)',
    :'alice', :'agent_a1', '{"audienceMode":"friends","contactsReach":true,"contactMonthlyMicroUsd":500000,"contactsMonthlyBudgetMicroUsd":15000000}'),
  'PT409', 'funding_required',
  '§6.7: raising reach budget without wallet funding raises PT409 funding_required'
);

-- Fund Alice's wallet (100_000_000 micro-USD). Note: Alice has NO agent_managed_selections row (OD-2 = Yes!).
select ledger.topup(:'alice', 100000000, 'topup-0643-1', '0643-fund-alice-1');

-- Runtime not running -> PT409 assistant_not_ready.
update atum_private.agent_runtime set desired = 'stopped' where agent = :'agent_a1';
select throws_ok(
  format('select atum.agent_public_access_write(%L::uuid, %L::uuid, 0, %L::jsonb)',
    :'alice', :'agent_a1', '{"audienceMode":"friends","contactsReach":true,"contactMonthlyMicroUsd":600000,"contactsMonthlyBudgetMicroUsd":10000000}'),
  'PT409', 'assistant_not_ready',
  '§6.7: raising the contact cap when runtime is stopped raises PT409 assistant_not_ready'
);
update atum_private.agent_runtime set desired = 'running' where agent = :'agent_a1';

-- Contacts admission stop -> PT503 contacts_reach_paused when raising cap/budget or enabling from off.
select atum.audience_admission_stop_set('contacts', true, 'test-stop');
select throws_ok(
  format('select atum.agent_public_access_write(%L::uuid, %L::uuid, 0, %L::jsonb)',
    :'alice', :'agent_a1', '{"audienceMode":"friends","contactsReach":true,"contactMonthlyMicroUsd":500000,"contactsMonthlyBudgetMicroUsd":15000000}'),
  'PT503', 'contacts_reach_paused',
  'R-39: raising reach budget under contacts admission stop raises PT503 contacts_reach_paused'
);
select atum.audience_admission_stop_set('contacts', false, 'test-clear');

-- OD-2 = Yes: funded Alice enables reach WITHOUT any agent_managed_selections row!
select is(
  (atum.agent_public_access_write(:'alice', :'agent_a1', 0,
    '{"audienceMode":"friends","contactsReach":true,"contactMonthlyMicroUsd":500000,"contactsMonthlyBudgetMicroUsd":500000}'::jsonb)->>'contactsReach')::boolean,
  true,
  'OD-2 = Yes: funded owner enables effective reach without managed affirmation'
);
select is(
  (atum.invite_guard_agent_policies())->>'@agent-0643aaaa000000000001:atumplatform.com',
  'anyone',
  '§6.7: invite_guard_agent_policies emits anyone for effective reach'
);

-- §6.7: moving from only_me without contactsReach writes contactsReach = false (tested on agent_a2 then cleaned up).
select ok(
  atum.agent_public_access_write(:'alice', :'agent_a2', 0, '{"audienceMode":"friends","contactsReach":true}'::jsonb) @>
    '{"contactsReach":true,"contactMonthlyMicroUsd":500000,"contactsMonthlyBudgetMicroUsd":10000000}'::jsonb,
  'OD-6: first explicit opt-in uses the same caps when amounts are omitted'
);
select atum.agent_public_access_write(:'alice', :'agent_a2', 1, '{"audienceMode":"only_me"}'::jsonb);
select is(
  (atum.agent_public_access_write(:'alice', :'agent_a2', 2, '{"audienceMode":"friends"}'::jsonb)->>'contactsReach')::boolean,
  false,
  '§6.7: moving audienceMode from only_me without contactsReach resets contactsReach to false'
);
delete from atum_private.agent_public_access where agent = :'agent_a2';

-- ── 4. §6.2 Eligibility (OD-7 = No) & p_owner_mxid selector ──────────────────

-- Non-contact Carol gets friends_only.
select throws_ok(
  format('select atum.public_agent_start_context(%L::uuid, null, null, null, %L)',
    :'carol', '@alice0643:atumplatform.com'),
  '42501', 'friends_only',
  '§6.2: non-contact targeting ownerMxid gets friends_only'
);

-- Invite-origin contact Dave (without Keep) gets friends_only (OD-7 = No).
insert into atum_private.personal_contact_books(owner, revision) values (:'alice', 1) on conflict do nothing;
insert into atum_private.personal_contacts(owner, subject, updated_via, origin)
values (:'alice', :'dave', 'server', 'invite');

select throws_ok(
  format('select atum.public_agent_start_context(%L::uuid, null, null, null, %L)',
    :'dave', '@alice0643:atumplatform.com'),
  '42501', 'friends_only',
  'OD-7 = No: invite-origin contact without Keep is refused with friends_only in start_context'
);
select throws_ok(
  format('select atum.contact_reach_bind(%L::uuid, %L::uuid, %L)',
    :'dave', :'agent_a1', '!dave_fail_0643:atumplatform.com'),
  '42501', 'friends_only',
  'OD-7 = No: invite-origin contact without Keep is refused with friends_only in contact_reach_bind'
);

-- Keep Dave -> becomes manual -> now eligible via p_owner_mxid selector!
select id as dave_contact_id, revision as dave_rev
  from atum_private.personal_contacts
 where owner = :'alice' and subject = :'dave' \gset
select atum.contact_keep(:'alice', :'dave_contact_id', :'dave_rev', 'desktop');

select is(
  atum.public_agent_start_context(:'dave', null, null, null, '@alice0643:atumplatform.com')->>'accessKind',
  'contact',
  '§6.2 & §6.7: Kept contact resolves primary assistant via p_owner_mxid as accessKind=contact'
);
select is(
  atum.public_agent_start_context(:'dave', null, null, null, '@alice0643:atumplatform.com')->>'agent',
  :'agent_a1',
  '§6.7: p_owner_mxid selects owner primary (is_default) assistant'
);
-- Clean Dave back out so Bob/Carol have clean budget below.
delete from atum_private.personal_contacts where owner = :'alice' and subject = :'dave';
delete from atum_private.personal_contact_removals where owner = :'alice' and subject = :'dave';

-- ── 5. Monthly Ceiling: R-10, R-12, R-12a (Astra R2 #5), R-12b, R-12c, R-13, R-14, R-16, R-19 ──

-- Save Bob and Carol as manual contacts.
select atum.contact_save(:'alice', (select revision from atum_private.personal_contact_books where owner = :'alice'), '@bob0643:atumplatform.com', 'Bob', null, null, 'desktop');
select atum.contact_save(:'alice', (select revision from atum_private.personal_contact_books where owner = :'alice'), '@carol0643:atumplatform.com', 'Carol', null, null, 'desktop');

-- R-10 & R-12a (Astra R2 #5): Budget = $0.50 (500_000), cap = $0.50 (500_000).
-- Step 1: Bob binds -> preparing (no key yet), created=true.
select set_config('t.bob_bind', (
  atum.contact_reach_bind(:'bob', :'agent_a1', '!bob_r12a_0643:atumplatform.com')
)::text, true);
select is((current_setting('t.bob_bind')::jsonb)->>'bindAs', 'contact', 'R-10: Bob binds as contact');
select is((current_setting('t.bob_bind')::jsonb)->>'state', 'preparing', '§6.7: new reach bind reports state=preparing before key exists');
select is(((current_setting('t.bob_bind')::jsonb)->>'created')::boolean, true, 'R-10: created=true');
select is(
  (atum.agent_public_access_read(:'alice', :'agent_a1')->>'contactsAllocatedMicroUsd')::bigint,
  500000::bigint,
  'R-10: allocated is 500_000 after Bob binds'
);

-- Provision Bob's guest key & baseline so Bob can spend and test R-16 & R-19.
select id as bob_guest_id from atum_private.guest_contacts
 where agent = :'agent_a1' and mxid = '@bob0643:atumplatform.com' \gset
select set_config('t.bob_key1', repeat('b', 64), true);
insert into atum_private.hermes_usage_keys(key_hash, payer, agent, audience_type, audience_scope_id, state, purpose, guest_model)
values (
  current_setting('t.bob_key1'), :'alice', :'agent_a1', 'guest', :'bob_guest_id',
  '{"final":false,"provider_disabled":false,"disable_reason":null,"applied_limit":500000,"settled":200000}'::jsonb,
  'chat', 'openai/gpt-6-luna'
);
insert into atum_private.hermes_cap_outbox(key_hash, payer, audience_type, audience_scope_id, revision, delivered)
values (current_setting('t.bob_key1'), :'alice', 'guest', :'bob_guest_id', 1, 1);
insert into atum_private.guest_key_months(key_hash, month, baseline)
values (current_setting('t.bob_key1'), date_trunc('month', clock_timestamp() at time zone 'UTC')::date, 0);

select is(
  atum.public_agent_start_context(:'bob', null, null, null, '@alice0643:atumplatform.com')->>'desiredState',
  'active',
  '§6.7: existing reach contact reports desiredState=active once non-final key exists'
);
select is(
  atum.guest_usage_ceiling(:'alice', :'agent_a1', :'bob_guest_id', current_setting('t.bob_key1')),
  500000::bigint,
  'baseline reach guest_usage_ceiling returns baseline + cap'
);
select is(
  (atum.agent_public_access_read(:'alice', :'agent_a1')->>'contactsSpendMicroUsd')::bigint,
  200000::bigint,
  '§6.3: contactsSpendMicroUsd reflects settled - baseline display spend'
);

-- R-19: Wallet top-up mid-month does NOT change ceiling.
select ledger.topup(:'alice', 50000000, 'topup-0643-2', '0643-fund-alice-topup');
select is(
  atum.guest_usage_ceiling(:'alice', :'agent_a1', :'bob_guest_id', current_setting('t.bob_key1')),
  500000::bigint,
  'R-19: wallet top-up mid-month leaves reach ceiling unchanged'
);

-- R-16: Second key for same reach contact in same month -> ceiling returns NULL (owner friend unaffected).
update atum_private.hermes_usage_keys set state = state || '{"final":true}'::jsonb
 where key_hash = current_setting('t.bob_key1');
insert into atum_private.hermes_usage_keys(key_hash, payer, agent, audience_type, audience_scope_id, state, purpose, guest_model)
values (
  repeat('e', 64), :'alice', :'agent_a1', 'guest', :'bob_guest_id',
  '{"final":false,"provider_disabled":false,"disable_reason":null,"applied_limit":500000,"settled":0}'::jsonb,
  'chat', 'openai/gpt-6-luna'
);
insert into atum_private.guest_key_months(key_hash, month, baseline)
values (repeat('e', 64), date_trunc('month', clock_timestamp() at time zone 'UTC')::date, 0);
select is(
  atum.guest_usage_ceiling(:'alice', :'agent_a1', :'bob_guest_id', repeat('e', 64)),
  null::bigint,
  'R-16: second key in current month for reach row returns null ceiling'
);
delete from atum_private.guest_key_months where key_hash = repeat('e', 64);
delete from atum_private.hermes_usage_keys where key_hash = repeat('e', 64);
update atum_private.hermes_usage_keys set state = state || '{"final":false}'::jsonb
 where key_hash = current_setting('t.bob_key1');

-- R-13: Budget lowered below allocated (500_000) refused with PT409 budget_below_allocated + figure in detail.
do $r13$
declare
  v_state text;
  v_msg text;
  v_detail text;
begin
  begin
    perform atum.agent_public_access_write(
      (select owner from atum_private.guest_contacts where room = '!bob_r12a_0643:atumplatform.com'),
      (select agent from atum_private.guest_contacts where room = '!bob_r12a_0643:atumplatform.com'),
      1,
      '{"audienceMode":"friends","contactsReach":true,"contactMonthlyMicroUsd":250000,"contactsMonthlyBudgetMicroUsd":250000}'::jsonb
    );
    raise exception 'expected budget_below_allocated';
  exception when others then
    get stacked diagnostics v_state = returned_sqlstate, v_msg = message_text, v_detail = pg_exception_detail;
    perform set_config('t.r13_state', v_state, true);
    perform set_config('t.r13_msg', v_msg, true);
    perform set_config('t.r13_detail', v_detail, true);
  end;
end $r13$;
select is(current_setting('t.r13_state'), 'PT409', 'R-13: budget_below_allocated SQLSTATE is PT409');
select is(current_setting('t.r13_msg'), 'budget_below_allocated', 'R-13: message is budget_below_allocated');
select is(current_setting('t.r13_detail'), '500000', 'R-13: detail carries exact allocated figure 500000');
select throws_ok(
  format('select atum.agent_public_access_write(%L, %L, 1, %L::jsonb)',
    :'alice', :'agent_a1', '{"audienceMode":"friends","contactsReach":false,"contactsMonthlyBudgetMicroUsd":0}'),
  'PT409', 'budget_below_allocated',
  'R-13: switching reach off does not free this month''s allocation for a simultaneous budget cut'
);

-- R-10 & R-12a Step 2: Remove Bob from personal_contacts -> row closed, source stays 'contacts', reach_closed_month stamped, outbox bumped.
select revision as bob_outbox_before from atum_private.hermes_cap_outbox where key_hash = current_setting('t.bob_key1') \gset
select id as bob_pc_id, revision as bob_pc_rev
  from atum_private.personal_contacts
 where owner = :'alice' and subject = :'bob' \gset
select atum.contact_remove(:'alice'::uuid, :'bob_pc_id'::uuid, :'bob_pc_rev'::bigint);

select is(
  (select enabled from atum_private.guest_contacts where id = :'bob_guest_id'),
  false,
  'R-10: contact removal closes reach guest_contacts row'
);
select is(
  (select source from atum_private.guest_contacts where id = :'bob_guest_id'),
  'contacts',
  'R-10: contact removal keeps source = contacts'
);
select is(
  (select reach_closed_month from atum_private.guest_contacts where id = :'bob_guest_id'),
  date_trunc('month', clock_timestamp() at time zone 'UTC')::date,
  'R-10: contact removal stamps reach_closed_month = current UTC month'
);
select is(
  (select revision from atum_private.hermes_cap_outbox where key_hash = current_setting('t.bob_key1')),
  :'bob_outbox_before'::bigint + 1,
  'R-10: contact removal bumps hermes_cap_outbox revision'
);
select is(
  (atum.agent_public_access_read(:'alice', :'agent_a1')->>'contactsAllocatedMicroUsd')::bigint,
  500000::bigint,
  'R-10/R-15: closed reach row stays allocated for current UTC month'
);

-- Carol tries to bind while budget = $0.50 is exhausted by closed Bob -> PT429 contacts_budget_exhausted.
select throws_ok(
  format('select atum.contact_reach_bind(%L::uuid, %L::uuid, %L)',
    :'carol', :'agent_a1', '!carol_r10_0643:atumplatform.com'),
  'PT429', 'contacts_budget_exhausted',
  'R-10: Carol refused until next UTC month when Bob exhausted the budget'
);

-- R-12a Step 3: Cut per-contact cap to $0.25 (250_000), keeping budget $0.50 (500_000).
-- Closed Bob row is NOT repriced by the policy edit (Rule 4).
select atum.agent_public_access_write(:'alice', :'agent_a1', 1,
  '{"audienceMode":"friends","contactsReach":true,"contactMonthlyMicroUsd":250000,"contactsMonthlyBudgetMicroUsd":500000}'::jsonb);
select is(
  (select monthly_micro_usd from atum_private.guest_contacts where id = :'bob_guest_id'),
  500000::bigint,
  'R-12a Rule 4: closed row is NOT repriced when per-contact cap is lowered'
);

-- R-12a Step 4: Save Bob again manually and re-bind Bob in the same month!
select atum.contact_save(:'alice', (select revision from atum_private.personal_contact_books where owner = :'alice'), '@bob0643:atumplatform.com', 'Bob Again', null, null, 'desktop');
select is(
  (atum.contact_reach_bind(:'bob', :'agent_a1', '!bob_r12a_rebind_0643:atumplatform.com')->>'created')::boolean,
  true,
  'R-12a: Bob re-binds in same month at lowered cap $0.25'
);
select is(
  (select monthly_micro_usd from atum_private.guest_contacts where id = :'bob_guest_id'),
  250000::bigint,
  'R-12a: Bob row cap is now 250_000'
);
select is(
  (select contacts_carry_micro_usd from atum_private.agent_public_access where agent = :'agent_a1'),
  250000::bigint,
  'R-12a: Rule 0 moved the 250_000 reduction into carry'
);
select is(
  (atum.agent_public_access_read(:'alice', :'agent_a1')->>'contactsAllocatedMicroUsd')::bigint,
  500000::bigint,
  'R-12a: allocated remains 500_000 (250_000 row + 250_000 carry)'
);
-- R-12a Step 5: Carol STILL refused because allocated = 500_000!
select throws_ok(
  format('select atum.contact_reach_bind(%L::uuid, %L::uuid, %L)',
    :'carol', :'agent_a1', '!carol_r12a_0643:atumplatform.com'),
  'PT429', 'contacts_budget_exhausted',
  'R-12a (Astra R2 #5): Carol is STILL refused after Bob re-bound at lowered cap'
);

-- R-12: Lower per-contact cap on ENABLED reach row (250_000 -> 100_000): lowers row, bumps outbox, moves 150_000 to carry, allocated unchanged!
select atum.agent_public_access_write(:'alice', :'agent_a1', 2,
  '{"audienceMode":"friends","contactsReach":true,"contactMonthlyMicroUsd":100000,"contactsMonthlyBudgetMicroUsd":500000}'::jsonb);
select is(
  (select monthly_micro_usd from atum_private.guest_contacts where id = :'bob_guest_id'),
  100000::bigint,
  'R-12: enabled reach row lowered to 100_000'
);
select is(
  (select contacts_carry_micro_usd from atum_private.agent_public_access where agent = :'agent_a1'),
  400000::bigint,
  'R-12: difference (150_000) added to carry (now 400_000)'
);
select is(
  (atum.agent_public_access_read(:'alice', :'agent_a1')->>'contactsAllocatedMicroUsd')::bigint,
  500000::bigint,
  'R-12: allocated unchanged at 500_000'
);

-- R-12b (the raise): Close Bob (turn reach off), raise cap to 200_000 -> first with 0 left refused, then raise budget by 100_000 -> succeeds!
-- Turn reach off -> Bob closed at 100_000 (carry=400_000, row=100_000, allocated=500_000).
select atum.agent_public_access_write(:'alice', :'agent_a1', 3,
  '{"audienceMode":"friends","contactsReach":false}'::jsonb);
-- Re-enable at cap 200_000, budget 500_000 (0 remaining).
select atum.agent_public_access_write(:'alice', :'agent_a1', 4,
  '{"audienceMode":"friends","contactsReach":true,"contactMonthlyMicroUsd":200000,"contactsMonthlyBudgetMicroUsd":500000}'::jsonb);
select throws_ok(
  format('select atum.contact_reach_bind(%L::uuid, %L::uuid, %L)',
    :'bob', :'agent_a1', '!bob_r12b_fail:atumplatform.com'),
  'PT429', 'contacts_budget_exhausted',
  'R-12b: re-bind at higher cap with zero remaining budget is refused'
);
select is(
  (select enabled from atum_private.guest_contacts where id = :'bob_guest_id'),
  false,
  'R-12b: refused re-bind leaves Bob row unchanged and still closed'
);
-- Raise budget to 600_000 (100_000 remaining = exact delta 200_000 - 100_000).
select atum.agent_public_access_write(:'alice', :'agent_a1', 5,
  '{"audienceMode":"friends","contactsReach":true,"contactMonthlyMicroUsd":200000,"contactsMonthlyBudgetMicroUsd":600000}'::jsonb);
select is(
  (atum.contact_reach_bind(:'bob', :'agent_a1', '!bob_r12b_ok:atumplatform.com')->>'created')::boolean,
  true,
  'R-12b: re-bind at higher cap succeeds when remaining budget covers delta'
);
select is(
  (atum.agent_public_access_read(:'alice', :'agent_a1')->>'contactsAllocatedMicroUsd')::bigint,
  600000::bigint,
  'R-12b: allocated increased by exact delta (+100_000 -> 600_000)'
);

-- R-14: Month rollover — closed rows and carry from previous month stop counting; enabled rows still count.
-- Save current carry & Bob state, simulate rollover, verify, then restore for subsequent tests.
select contacts_carry_month as r14_carry_m, contacts_carry_micro_usd as r14_carry_u
  from atum_private.agent_public_access where agent = :'agent_a1' \gset
update atum_private.agent_public_access
   set contacts_carry_month = (date_trunc('month', clock_timestamp() at time zone 'UTC')::date - interval '1 month')::date
 where agent = :'agent_a1';
select is(
  (atum.agent_public_access_read(:'alice', :'agent_a1')->>'contactsAllocatedMicroUsd')::bigint,
  200000::bigint,
  'R-14: previous-month carry drops out on rollover while enabled reach row still counts'
);
select set_config('atum.guest_writer', 'reach', true);
update atum_private.guest_contacts
   set enabled = false,
       reach_closed_month = (date_trunc('month', clock_timestamp() at time zone 'UTC')::date - interval '1 month')::date
 where id = :'bob_guest_id';
select set_config('atum.guest_writer', '', true);
-- Reset carry month to previous month (the backdate above triggered Rule 0 carry for current month).
update atum_private.agent_public_access
   set contacts_carry_month = (date_trunc('month', clock_timestamp() at time zone 'UTC')::date - interval '1 month')::date
 where agent = :'agent_a1';
select is(
  (atum.agent_public_access_read(:'alice', :'agent_a1')->>'contactsAllocatedMicroUsd')::bigint,
  0::bigint,
  'R-14: row closed in previous month stops counting on rollover'
);
-- Restore Bob enabled at 200_000 & carry for current month.
select set_config('atum.guest_writer', 'reach', true);
update atum_private.guest_contacts
   set enabled = true, reach_closed_month = null, room = '!bob_r12a_rebind_0643:atumplatform.com', monthly_micro_usd = 100000
 where id = :'bob_guest_id';
select set_config('atum.guest_writer', '', true);
update atum_private.agent_public_access
   set contacts_carry_month = :'r14_carry_m'::date, contacts_carry_micro_usd = :'r14_carry_u'::bigint
 where agent = :'agent_a1';

-- R-12c: Monotonicity property over close, cap cut, re-bind, cap raise, owner conversion, and deletion within one month.
do $r12c$
declare
  v_owner uuid := (select owner from atum_private.guest_contacts where room = '!bob_r12a_rebind_0643:atumplatform.com');
  v_agent uuid := (select agent from atum_private.guest_contacts where room = '!bob_r12a_rebind_0643:atumplatform.com');
  v_prev bigint;
  v_cur bigint;
  v_rev bigint;
begin
  v_prev := (atum.agent_public_access_read(v_owner, v_agent)->>'contactsAllocatedMicroUsd')::bigint;
  v_rev := (atum.agent_public_access_read(v_owner, v_agent)->>'revision')::bigint;
  -- Step 1: lower cap 100k -> 50k (enabled row lowered -> carry +50k)
  v_cur := (atum.agent_public_access_write(v_owner, v_agent, v_rev,
    '{"audienceMode":"friends","contactsReach":true,"contactMonthlyMicroUsd":50000,"contactsMonthlyBudgetMicroUsd":600000}'::jsonb)->>'contactsAllocatedMicroUsd')::bigint;
  if v_cur < v_prev then raise exception 'R-12c violation after cap cut: % < %', v_cur, v_prev; end if;
  v_prev := v_cur; v_rev := v_rev + 1;
  -- Step 2: turn reach off (row closed in M)
  v_cur := (atum.agent_public_access_write(v_owner, v_agent, v_rev,
    '{"audienceMode":"friends","contactsReach":false}'::jsonb)->>'contactsAllocatedMicroUsd')::bigint;
  if v_cur < v_prev then raise exception 'R-12c violation after reach off: % < %', v_cur, v_prev; end if;
  v_prev := v_cur; v_rev := v_rev + 1;
  -- Step 3: re-enable at higher cap 100k & budget 700k and re-bind Bob (+50k)
  perform atum.agent_public_access_write(v_owner, v_agent, v_rev,
    '{"audienceMode":"friends","contactsReach":true,"contactMonthlyMicroUsd":100000,"contactsMonthlyBudgetMicroUsd":700000}'::jsonb);
  perform atum.contact_reach_bind((select principal from atum_private.human_matrix_users where matrix_user = '@bob0643:atumplatform.com'), v_agent, '!bob_r12a_rebind_0643:atumplatform.com');
  v_cur := (atum.agent_public_access_read(v_owner, v_agent)->>'contactsAllocatedMicroUsd')::bigint;
  if v_cur < v_prev then raise exception 'R-12c violation after re-bind raise: % < %', v_cur, v_prev; end if;
end $r12c$;
select pass('R-12c: allocated is strictly monotonic non-decreasing across cut, close, raise, and re-bind');

-- ── 6. Transition Table: R-20, R-22a/b/c (Astra R2 #6), R-23, R-24, R-25, R-26, R-28, R-29, R-18 ──

-- Raise Alice's budget to 5_000_000, cap 500_000 for transition tests.
select atum.agent_public_access_write(:'alice', :'agent_a1',
  (select revision from atum_private.agent_public_access where agent = :'agent_a1'),
  '{"audienceMode":"friends","contactsReach":true,"contactMonthlyMicroUsd":500000,"contactsMonthlyBudgetMicroUsd":5000000}'::jsonb);

-- R-20 cells 2 & 3: Bob is already contacts+enabled in !bob_r12a_rebind_0643.
select is(
  atum.contact_reach_bind(:'bob', :'agent_a1', '!bob_r12a_rebind_0643:atumplatform.com')->>'created',
  'false',
  'R-20 cell 2: contacts enabled same room returns created=false'
);
select is(
  atum.contact_reach_bind(:'bob', :'agent_a1', '!bob_other_room:atumplatform.com')->>'room',
  '!bob_r12a_rebind_0643:atumplatform.com',
  'R-20 cell 3: contacts enabled other room returns existing winning room'
);

-- R-22c: Metadata-only receipt on untouched enabled reach row keeps source='contacts', cap & carry untouched.
select contacts_carry_micro_usd as carry_before_r22c from atum_private.agent_public_access where agent = :'agent_a1' \gset
select atum.guest_contact_record_intro(:'alice', :'agent_a1', :'bob_guest_id', '$ev_r22c_meta');
select is(
  (select source from atum_private.guest_contacts where id = :'bob_guest_id'),
  'contacts',
  'R-22c: intro receipt on untouched reach row keeps source=contacts'
);
select is(
  (select contacts_carry_micro_usd from atum_private.agent_public_access where agent = :'agent_a1'),
  :'carry_before_r22c'::bigint,
  'R-22c: intro receipt on untouched reach row adds zero carry'
);

-- R-22a & R-22b (Astra R2 #6): Carol wins room R via reach at $0.50; owner intro at $0.10 proposes room R2.
select set_config('t.carol_bind', (
  atum.contact_reach_bind(:'carol', :'agent_a1', '!carol_win_R:atumplatform.com')
)::text, true);
select id as carol_guest_id, revision as carol_rev_before
  from atum_private.guest_contacts where agent = :'agent_a1' and mxid = '@carol0643:atumplatform.com' \gset
insert into atum_private.hermes_usage_keys(key_hash, payer, agent, audience_type, audience_scope_id, state, purpose, guest_model)
values (repeat('c', 64), :'alice', :'agent_a1', 'guest', :'carol_guest_id', '{"final":false}'::jsonb, 'chat', 'openai/gpt-6-luna');
insert into atum_private.hermes_cap_outbox(key_hash, payer, audience_type, audience_scope_id, revision, delivered)
values (repeat('c', 64), :'alice', 'guest', :'carol_guest_id', 1, 1);
select contacts_carry_micro_usd as carry_before_r22a from atum_private.agent_public_access where agent = :'agent_a1' \gset

select set_config('t.r22a_intro', (
  atum.guest_contact_bind_intro(:'alice', :'agent_a1', '@carol0643:atumplatform.com', '!owner_proposed_R2:atumplatform.com', 100000)
)::text, true);
-- Checked AFTER bind and BEFORE receipt!
select is((current_setting('t.r22a_intro')::jsonb)->>'room', '!carol_win_R:atumplatform.com', 'R-22a: keeps winning room R');
select is(((current_setting('t.r22a_intro')::jsonb)->>'monthly_micro_usd')::bigint, 100000::bigint, 'R-22a: applies owner requested cap 100_000 at bind');
select is((current_setting('t.r22a_intro')::jsonb)->>'source', 'owner', 'R-22a: converts source to owner at bind');
select is(((current_setting('t.r22a_intro')::jsonb)->>'revision')::bigint, :'carol_rev_before'::bigint + 1, 'R-22a: bumps revision at bind');
select is((select revision from atum_private.hermes_cap_outbox where key_hash = repeat('c', 64)), 2::bigint, 'R-22a: bumps outbox at bind');
select is(
  (select contacts_carry_micro_usd from atum_private.agent_public_access where agent = :'agent_a1'),
  :'carry_before_r22a'::bigint + 500000::bigint,
  'R-22a: carries old 500_000 reach contribution'
);

-- R-22b: Receipt after bind leaves cap, source, revision, outbox identical; survives toggle-off & contact removal!
select atum.guest_contact_record_intro(:'alice', :'agent_a1', :'carol_guest_id', '$ev_r22b_receipt');
select is(
  (select (monthly_micro_usd, source, revision) from atum_private.guest_contacts where id = :'carol_guest_id'),
  row(100000::bigint, 'owner'::text, :'carol_rev_before'::bigint + 1),
  'R-22b: receipt leaves cap, source, and revision identical'
);
select is((select revision from atum_private.hermes_cap_outbox where key_hash = repeat('c', 64)), 2::bigint, 'R-22b: receipt leaves outbox untouched');

-- R-20 cell 5: owner enabled row -> contact_reach_bind returns existing room, created=false.
select is(
  atum.contact_reach_bind(:'carol', :'agent_a1', '!carol_extra:atumplatform.com')->>'room',
  '!carol_win_R:atumplatform.com',
  'R-20 cell 5: owner enabled row returns existing room'
);
select is(
  (atum.contact_reach_bind(:'carol', :'agent_a1', '!carol_extra:atumplatform.com')->>'created')::boolean,
  false,
  'R-20 cell 5: owner enabled row returns created=false'
);

-- R-24 / R-18: Owner edits Bob's reach row via guest_contact_set -> converts to owner, carries 100_000, survives toggle-off!
select contacts_carry_micro_usd as carry_before_r24 from atum_private.agent_public_access where agent = :'agent_a1' \gset
select atum.guest_contact_set(:'alice', :'agent_a1', '@bob0643:atumplatform.com', '!bob_r12a_rebind_0643:atumplatform.com', true, 300000);
select is((select source from atum_private.guest_contacts where id = :'bob_guest_id'), 'owner', 'R-18/R-24: guest_contact_set converts reach row to owner');
select is(
  (select contacts_carry_micro_usd from atum_private.agent_public_access where agent = :'agent_a1'),
  :'carry_before_r24'::bigint + 100000::bigint,
  'R-18/R-24: converting reach row to owner carries its contribution (100_000)'
);

-- R-23: Owner disables Carol's owner row -> Carol gets friends_only; row stays owner, disabled even after reach toggle-off.
select atum.guest_contact_set(:'alice', :'agent_a1', '@carol0643:atumplatform.com', '!carol_win_R:atumplatform.com', false, 100000);
select throws_ok(
  format('select atum.public_agent_start_context(%L::uuid, null, null, null, %L)',
    :'carol', '@alice0643:atumplatform.com'),
  '42501', 'friends_only',
  'R-23: owner-disabled row is refused with friends_only in start_context'
);
select throws_ok(
  format('select atum.contact_reach_bind(%L::uuid, %L::uuid, %L)',
    :'carol', :'agent_a1', '!carol_retry:atumplatform.com'),
  '42501', 'friends_only',
  'R-20 cell 6 / R-23: owner-disabled row is refused with friends_only in contact_reach_bind'
);
select is(
  (select (source, enabled) from atum_private.guest_contacts where id = :'carol_guest_id'),
  row('owner'::text, false),
  'R-23: row stays owner and disabled'
);

-- R-26: contact_reach_unbind releases unused allocation ONLY when zero guest_events exist.
select atum.contact_save(:'alice', (select revision from atum_private.personal_contact_books where owner = :'alice'), '@erin0643:atumplatform.com', 'Erin', null, null, 'desktop');
select (atum.agent_public_access_read(:'alice', :'agent_a1')->>'contactsAllocatedMicroUsd')::bigint as alloc_before_r26 \gset
select atum.contact_reach_bind(:'erin', :'agent_a1', '!erin_r26:atumplatform.com');
select is(
  (atum.agent_public_access_read(:'alice', :'agent_a1')->>'contactsAllocatedMicroUsd')::bigint,
  :'alloc_before_r26'::bigint + 500000::bigint,
  'R-26: Erin bind adds 500_000 allocation'
);
select is(
  (atum.contact_reach_unbind(:'erin', :'agent_a1', '!erin_r26:atumplatform.com')->>'released')::boolean,
  true,
  'R-26: unbind with zero guest_events reports released=true'
);
select is(
  (atum.agent_public_access_read(:'alice', :'agent_a1')->>'contactsAllocatedMicroUsd')::bigint,
  :'alloc_before_r26'::bigint,
  'R-26: Rule 9 released unused allocation cleanly back to prior allocated'
);
-- Now re-bind Erin, record a guest_events row, and unbind -> must NOT release allocation!
select atum.contact_reach_bind(:'erin', :'agent_a1', '!erin_r26_used:atumplatform.com');
select id as erin_guest_id from atum_private.guest_contacts where agent = :'agent_a1' and mxid = '@erin0643:atumplatform.com' \gset
insert into atum_private.guest_events(agent, room, event, contact, revision, state)
values (:'agent_a1', '!erin_r26_used:atumplatform.com', '$ev_erin_1', :'erin_guest_id', 2, 'reserved');
select is(
  (atum.contact_reach_unbind(:'erin', :'agent_a1', '!erin_r26_used:atumplatform.com')->>'released')::boolean,
  false,
  'R-26: unbind AFTER a guest_events row exists does NOT release allocation'
);
select is(
  (atum.agent_public_access_read(:'alice', :'agent_a1')->>'contactsAllocatedMicroUsd')::bigint,
  :'alloc_before_r26'::bigint + 500000::bigint,
  'R-26: allocation stays counted when guest_events exists'
);

-- R-25 & R-29 (session -> reach promotion in room S) & R-28 (delayed stranger bind finds guest row F).
-- Enable anyone_front_desk with reach ON.
select atum.agent_public_access_write(:'alice', :'agent_a1',
  (select revision from atum_private.agent_public_access where agent = :'agent_a1'),
  '{"audienceMode":"anyone_front_desk","strangerMonthlyMicroUsd":1000000,"contactsReach":true,"contactMonthlyMicroUsd":500000,"contactsMonthlyBudgetMicroUsd":5000000}'::jsonb);

-- Fiona starts as a stranger in room S (not yet a contact).
select set_config('t.fiona_stranger', (
  atum.public_agent_start_bind(:'fiona', :'agent_a1', '!fiona_stranger_S:atumplatform.com', 'Hi!')
)::text, true);
select is((current_setting('t.fiona_stranger')::jsonb)->>'state', 'active', 'R-25/R-29: Fiona starts active stranger session in S');
-- Alice saves Fiona manually; Fiona's start_context now returns accessKind='contact' with existingRoom=S!
select atum.contact_save(:'alice', (select revision from atum_private.personal_contact_books where owner = :'alice'), '@fiona0643:atumplatform.com', 'Fiona', null, null, 'desktop');
select is(
  atum.public_agent_start_context(:'fiona', null, '@agent-0643aaaa000000000001:atumplatform.com', null)->>'accessKind',
  'contact',
  'R-25: saved stranger resolves as contact BEFORE existing-session return'
);
select is(
  atum.public_agent_start_context(:'fiona', null, '@agent-0643aaaa000000000001:atumplatform.com', null)->>'existingRoom',
  '!fiona_stranger_S:atumplatform.com',
  'R-25a: context carries existing stranger session room S'
);
-- R-29: reach bind proposing a different room F binds guest row to S and promotes session to promoted_guest!
select set_config('t.fiona_reach', (
  atum.contact_reach_bind(:'fiona', :'agent_a1', '!fiona_proposed_F:atumplatform.com')
)::text, true);
select is((current_setting('t.fiona_reach')::jsonb)->>'room', '!fiona_stranger_S:atumplatform.com', 'R-25/R-29: reach bind binds guest row to existing session room S');
select is(((current_setting('t.fiona_reach')::jsonb)->>'promotedFromSession')::boolean, true, 'R-25/R-29: promotedFromSession=true');
select is(
  (select state from atum_private.stranger_sessions where agent = :'agent_a1' and visitor_principal = :'fiona'),
  'promoted_guest',
  'R-25/R-29: stranger session transitioned to promoted_guest'
);

-- R-28 (Astra R2 #7): Grace binds as contact in room F; delayed stranger bind creates NO session and returns bindAs='friend', room=F!
select atum.contact_save(:'alice', (select revision from atum_private.personal_contact_books where owner = :'alice'), '@grace0643:atumplatform.com', 'Grace', null, null, 'desktop');
select atum.contact_reach_bind(:'grace', :'agent_a1', '!grace_friend_F:atumplatform.com');
select set_config('t.grace_late_stranger', (
  atum.public_agent_start_bind(:'grace', :'agent_a1', '!grace_stale_S:atumplatform.com', 'Late')
)::text, true);
select is((current_setting('t.grace_late_stranger')::jsonb)->>'bindAs', 'friend', 'R-28 (Astra R2 #7): delayed stranger bind returns bindAs=friend');
select is((current_setting('t.grace_late_stranger')::jsonb)->>'room', '!grace_friend_F:atumplatform.com', 'R-28: delayed stranger bind returns winning friend room F');
select is((current_setting('t.grace_late_stranger')::jsonb)->>'sessionId', null, 'R-28: delayed stranger bind returns sessionId=null');
select is(
  (select count(*)::int from atum_private.stranger_sessions where agent = :'agent_a1' and visitor_principal = :'grace'),
  0,
  'R-28: delayed stranger bind creates ZERO stranger_sessions rows'
);

-- ── 7. Block (R-30, R-32), Admission Stop (R-39), Lifecycle (R-34, R-36), S10 (R-17) ──

-- R-30: Block reach-only contact Grace (NO stranger session) on agent_a1.
select id as grace_guest_id from atum_private.guest_contacts
 where agent = :'agent_a1' and mxid = '@grace0643:atumplatform.com' \gset
insert into atum_private.hermes_usage_keys(key_hash, payer, agent, audience_type, audience_scope_id, state, purpose, guest_model)
values (repeat('9', 64), :'alice', :'agent_a1', 'guest', :'grace_guest_id', '{"final":false}'::jsonb, 'chat', 'openai/gpt-6-luna');
insert into atum_private.hermes_cap_outbox(key_hash, payer, audience_type, audience_scope_id, revision, delivered)
values (repeat('9', 64), :'alice', 'guest', :'grace_guest_id', 1, 1);
insert into atum_private.guest_key_months(key_hash, month, baseline)
values (repeat('9', 64), date_trunc('month', clock_timestamp() at time zone 'UTC')::date, 0);

select set_config('t.grace_block', (
  atum.agent_contact_block(:'alice', :'agent_a1', '@grace0643:atumplatform.com', false)
)::text, true);
select is(((current_setting('t.grace_block')::jsonb)->>'blocked')::boolean, true, 'R-30: agent_contact_block succeeds without stranger session');
select is(jsonb_array_length((current_setting('t.grace_block')::jsonb)->'rooms'), 1, 'R-30: returns affected reach room');
select is(
  (select (enabled, source) from atum_private.guest_contacts where id = :'grace_guest_id'),
  row(false, 'owner'::text),
  'R-30: block disables guest row and converts to owner'
);
select is(
  (select revision from atum_private.hermes_cap_outbox where key_hash = repeat('9', 64)),
  2::bigint,
  'R-30: block bumps guest cap outbox'
);
select is(
  atum.guest_usage_ceiling(:'alice', :'agent_a1', :'grace_guest_id', repeat('9', 64)),
  null::bigint,
  'R-30: ceiling immediately returns null after contact block'
);
select throws_ok(
  format('select atum.public_agent_start_context(%L::uuid, null, null, null, %L)',
    :'grace', '@alice0643:atumplatform.com'),
  '42501', 'public_agent_unavailable',
  'R-30/P4: blocked contact gets generic public_agent_unavailable (no block oracle)'
);

-- R-32: Block all assistants closes guest rows across BOTH agent_a1 and agent_a2!
select atum.agent_public_access_write(:'alice', :'agent_a2', 0,
  '{"audienceMode":"friends","contactsReach":true,"contactMonthlyMicroUsd":500000,"contactsMonthlyBudgetMicroUsd":5000000}'::jsonb);
select atum.contact_reach_bind(:'fiona', :'agent_a2', '!fiona_a2_r32:atumplatform.com');
select set_config('t.fiona_block_all', (
  atum.agent_contact_block(:'alice', :'agent_a1', '@fiona0643:atumplatform.com', true)
)::text, true);
select is(
  jsonb_array_length((current_setting('t.fiona_block_all')::jsonb)->'rooms'),
  2,
  'R-32: blockAllAssistants returns affected rooms across all assistants'
);
select is(
  (select count(*)::int from atum_private.guest_contacts where owner = :'alice' and mxid = '@fiona0643:atumplatform.com' and enabled),
  0,
  'R-32: blockAllAssistants disables every guest row of visitor across all assistants'
);
select is(
  (select state from atum_private.stranger_sessions where owner = :'alice' and visitor_principal = :'fiona'),
  'blocked',
  'R-32: blockAllAssistants marks stranger sessions blocked'
);

-- R-39: contacts admission stop blocks reach turns, reach binds, and reach policy clause while owner-made friend stays live!
-- Re-bind Erin on agent_a2 with a live key so we have an active reach row AND Bob is an owner-made friend on agent_a1!
select atum.contact_reach_bind(:'erin', :'agent_a2', '!erin_a2_r39:atumplatform.com');
select id as erin_a2_guest_id from atum_private.guest_contacts where agent = :'agent_a2' and mxid = '@erin0643:atumplatform.com' \gset
insert into atum_private.hermes_usage_keys(key_hash, payer, agent, audience_type, audience_scope_id, state, purpose, guest_model)
values (repeat('d', 64), :'alice', :'agent_a2', 'guest', :'erin_a2_guest_id', '{"final":false}'::jsonb, 'chat', 'openai/gpt-6-luna');
insert into atum_private.hermes_cap_outbox(key_hash, payer, audience_type, audience_scope_id, revision, delivered)
values (repeat('d', 64), :'alice', 'guest', :'erin_a2_guest_id', 1, 1);
insert into atum_private.guest_key_months(key_hash, month, baseline)
values (repeat('d', 64), date_trunc('month', clock_timestamp() at time zone 'UTC')::date, 0);

select is(
  (atum.audience_admission_stop_set('contacts', true, 'r39-drill')->>'outboxBumped')::bigint,
  1::bigint,
  'R-39: contacts stop bumps live reach guest outbox (and NOT owner-made friend Bob)'
);
select is(
  atum.guest_usage_ceiling(:'alice', :'agent_a2', :'erin_a2_guest_id', repeat('d', 64)),
  null::bigint,
  'R-39: contacts stop immediately nulls reach guest_usage_ceiling'
);
select is(
  atum.guest_usage_ceiling(:'alice', :'agent_a1', :'bob_guest_id', current_setting('t.bob_key1')),
  300000::bigint,
  'R-39: owner-made friend Bob ceiling is UNAFFECTED by contacts admission stop'
);
select is(
  (atum.invite_guard_agent_policies())->>:'agent_a2_mxid',
  'friends',
  'R-39: contacts stop removes reach anyone clause from invite_guard_agent_policies'
);
select throws_ok(
  format('select atum.contact_reach_bind(%L::uuid, %L::uuid, %L)',
    :'bob', :'agent_a2', '!bob_a2_r39:atumplatform.com'),
  'PT503', 'contacts_reach_paused',
  'R-39: contact_reach_bind refused under contacts stop'
);
-- Turning reach OFF still succeeds under contacts stop (owner controls stay up!).
select is(
  (atum.agent_public_access_write(:'alice', :'agent_a2', 1,
    '{"audienceMode":"friends","contactsReach":false}'::jsonb)->>'contactsReach')::boolean,
  false,
  'R-39: owner can still disable reach while contacts stop is set'
);
select atum.audience_admission_stop_set('contacts', false, 'r39-clear');

-- R-36: Stopped runtime refuses contact_reach_bind.
select atum.agent_public_access_write(:'alice', :'agent_a2', 2,
  '{"audienceMode":"friends","contactsReach":true,"contactMonthlyMicroUsd":500000,"contactsMonthlyBudgetMicroUsd":5000000}'::jsonb);
update atum_private.agent_runtime set desired = 'stopped' where agent = :'agent_a2';
select throws_ok(
  format('select atum.contact_reach_bind(%L::uuid, %L::uuid, %L)',
    :'bob', :'agent_a2', '!bob_r36:atumplatform.com'),
  '42501', 'public_agent_unavailable',
  'R-36: stopped runtime refuses contact_reach_bind'
);
update atum_private.agent_runtime set desired = 'running' where agent = :'agent_a2';

-- R-17: S10 erasure of reach contact Erin mid-month carries cap into owner policy row & bounds new binds!
create function pg_temp.prepare_erasure_0643(p_id uuid, p_subject text, p_token text) returns uuid
language plpgsql as $$
declare req uuid := gen_random_uuid(); prep jsonb;
begin
  insert into atum_private.account_deletion_requests(
    id, principal, idempotency_key, body_digest, recovery_bearer_hash,
    status_token_hash, mas_subject, completes_by, apple_code_presented
  )
  values (
    req, p_id, gen_random_uuid()::text, repeat('1', 64), md5(req::text) || md5(p_id::text),
    p_token, p_subject, clock_timestamp() + interval '29 days', false
  );
  update atum.principals set state = 'deleting' where id = p_id;
  perform atum.account_deletion_confirm_lock(req, p_token);
  insert into atum_private.account_deletion_steps(request, system, ordinal, state)
    select req, s, o, case when s = 'principal' then 'running' else 'done' end
    from unnest(array[
      'turns_and_cloud','apps_and_agents','drive','knowledge','storage',
      'commerce','apple_and_google','matrix','telemetry','principal'
    ]) with ordinality t(s, o);
  prep := atum_private.account_deletion_operator_prepare(req, 'ops.contacts.0643');
  perform atum_private.account_deletion_operator_shutdown(
    req, 'ops.contacts.0643', prep,
    '{"drained":true,"stopped":true,"credentialsRevoked":true,"storageFenced":true,"workspaceReconciled":true}'
  );
  return req;
end $$;

-- Re-bind Erin on agent_a2 and tighten budget to exact allocated (Fiona 500k carry + Erin 500k row = 1_000_000).
select atum.contact_reach_bind(:'erin', :'agent_a2', '!erin_a2_r17:atumplatform.com');
select atum.agent_public_access_write(:'alice', :'agent_a2', 3,
  '{"audienceMode":"friends","contactsReach":true,"contactMonthlyMicroUsd":500000,"contactsMonthlyBudgetMicroUsd":1000000}'::jsonb);
-- Execute real S10 erasure of Erin!
select pg_temp.prepare_erasure_0643(:'erin', 'Erin0643', repeat('e', 64)) as erin_del_req \gset
set local session authorization account_deletion_verifier;
select atum_private.account_deletion_attest_legacy(:'erin_del_req', :'erin', null, null, repeat('c', 64));
reset session authorization;
set local session authorization account_deletion_operator;
select atum_private.account_deletion_operator_legacy(:'erin_del_req', 'ops.contacts.0643', null, null);
reset session authorization;
select lives_ok(
  format('select atum_private.account_deletion_erase_principal(%L,%L,%L)', :'erin_del_req', :'erin', 'ops.contacts.0643'),
  'R-17: S10 erasure of reach contact Erin completes cleanly'
);
select is(
  (select count(*)::int from atum_private.guest_contacts where agent = :'agent_a2' and mxid = '@erin0643:atumplatform.com'),
  0,
  'R-17: S10 erasure deleted Erin guest_contacts row'
);
select is(
  (select contacts_carry_micro_usd from atum_private.agent_public_access where agent = :'agent_a2'),
  1000000::bigint,
  'R-17: S10 erasure moved Erin reach cap (+500_000 -> 1_000_000) into owner carry'
);
select throws_ok(
  format('select atum.contact_reach_bind(%L::uuid, %L::uuid, %L)',
    :'bob', :'agent_a2', '!bob_a2_r17:atumplatform.com'),
  'PT429', 'contacts_budget_exhausted',
  'R-17: Bob is refused on agent_a2 because carry exhausts the 1_000_000 budget'
);

-- R-34: Retirement with reach on succeeds (no constraint failure), disables rows & carries cap.
select atum.agent_public_access_write(:'alice', :'agent_a2', 4,
  '{"audienceMode":"friends","contactsReach":true,"contactMonthlyMicroUsd":500000,"contactsMonthlyBudgetMicroUsd":2000000}'::jsonb);
select atum.contact_reach_bind(:'bob', :'agent_a2', '!bob_a2_r34:atumplatform.com');
update atum.assistants set status = 'retired' where principal = :'agent_a2';
select is(
  (select audience_mode from atum_private.agent_public_access where agent = :'agent_a2'),
  'only_me',
  'R-34: retirement with reach on sets audience_mode = only_me without constraint failure'
);
select is(
  (select contacts_carry_micro_usd from atum_private.agent_public_access where agent = :'agent_a2'),
  1500000::bigint,
  'R-34: retirement carries Bob reach row cap (+500_000 -> 1_500_000) into contacts_carry_micro_usd'
);
select is(
  (select count(*)::int from atum_private.guest_contacts where agent = :'agent_a2' and enabled),
  0,
  'R-34: retirement disables all guest rows'
);

-- R-38 (owner S10 parity): prepare Alice's erasure and mark her test usage keys retired (S7 precondition), then erase Alice cleanly!
select pg_temp.prepare_erasure_0643(:'alice', 'Alice0643', repeat('a', 64)) as alice_del_req \gset
update atum_private.hermes_usage_keys
   set state = state || '{"final":true,"provider_disabled":true,"write_state":"idle"}'::jsonb,
       retired_at = clock_timestamp(),
       account_deletion_verified_at = clock_timestamp() + interval '1 second'
 where payer = :'alice';
set local session authorization account_deletion_verifier;
select atum_private.account_deletion_attest_legacy(:'alice_del_req', :'alice', null, null, repeat('d', 64));
reset session authorization;
set local session authorization account_deletion_operator;
select atum_private.account_deletion_operator_legacy(:'alice_del_req', 'ops.contacts.0643', null, null);
reset session authorization;
select lives_ok(
  format('select atum_private.account_deletion_erase_principal(%L,%L,%L)', :'alice_del_req', :'alice', 'ops.contacts.0643'),
  'R-38: S10 erasure of owner Alice with reach rows & carry completes cleanly'
);
select is(
  (select count(*)::int from atum_private.agent_public_access where owner = :'alice')
  + (select count(*)::int from atum_private.guest_contacts where owner = :'alice')
  + (select count(*)::int from atum_private.personal_contacts where owner = :'alice'),
  0,
  'R-38: owner S10 leaves zero residue across agent_public_access, guest_contacts, and personal_contacts'
);

select * from finish();
rollback;
