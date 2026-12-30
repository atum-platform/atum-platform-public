-- Wave WP (Migration 0639): Shared paid-admission hardening & emergency admission stops.
-- Covers plan §7.1 (P-1..P-6), §7.2 (W0-4, W0-5, W0-6, W0-12), client-trust ACLs,
-- and Astra R3 note #1 (existing table grants unchanged).
\set ON_ERROR_STOP on
begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select no_plan();

-- ── 1. RLS, SECURITY DEFINER, search_path & least-privilege ACLs ─────────────

select ok(
  (select relrowsecurity from pg_class where oid = 'atum_private.audience_admission_stops'::regclass)
  and not has_table_privilege('public', 'atum_private.audience_admission_stops', 'select')
  and not has_table_privilege('anon', 'atum_private.audience_admission_stops', 'select,insert,update,delete')
  and not has_table_privilege('authenticated', 'atum_private.audience_admission_stops', 'select,insert,update,delete,truncate')
  and not has_table_privilege('service_role', 'atum_private.audience_admission_stops', 'select,insert,update,delete')
  and not has_table_privilege('atum_ratelimit_preparer', 'atum_private.audience_admission_stops', 'select,insert,update,delete'),
  'audience_admission_stops has RLS enabled and zero non-owner table privileges'
);

select ok(
  not exists (
    select 1 from pg_roles where rolname = 'atum_gateway_billing'
  ) or not has_table_privilege('atum_gateway_billing', 'atum_private.audience_admission_stops', 'select,insert,update,delete'),
  'atum_gateway_billing has zero privileges on audience_admission_stops'
);

-- Astra R3 note #1: existing 0610 tables keep zero direct privileges for client & service_role.
select ok(
  not has_table_privilege('anon', t, 'select,insert,update,delete')
  and not has_table_privilege('authenticated', t, 'select,insert,update,delete')
  and not has_table_privilege('service_role', t, 'select,insert,update,delete'),
  'existing table grants unchanged (zero direct privileges) on ' || t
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
      'atum.audience_admission_stop_set(text,boolean,text)'::regprocedure,
      'atum.guest_usage_ceiling(uuid,uuid,uuid,text)'::regprocedure,
      'atum.stranger_usage_ceiling(uuid,uuid,text)'::regprocedure,
      'atum.invite_guard_agent_policies()'::regprocedure,
      'atum.directory_public_agents()'::regprocedure,
      'atum.invite_guard_stranger_rooms()'::regprocedure
    )),
  'all 0639 new and replaced functions are SECURITY DEFINER with pinned pg_catalog, pg_temp search_path'
);

select ok(
  not has_function_privilege('public', 'atum.audience_admission_stop_set(text,boolean,text)', 'execute')
  and not has_function_privilege('anon', 'atum.audience_admission_stop_set(text,boolean,text)', 'execute')
  and not has_function_privilege('authenticated', 'atum.audience_admission_stop_set(text,boolean,text)', 'execute')
  and not has_function_privilege('atum_ratelimit_preparer', 'atum.audience_admission_stop_set(text,boolean,text)', 'execute')
  and not has_function_privilege('ledger_service', 'atum.audience_admission_stop_set(text,boolean,text)', 'execute')
  and not has_function_privilege('atum_drive_ingress', 'atum.audience_admission_stop_set(text,boolean,text)', 'execute')
  and has_function_privilege('service_role', 'atum.audience_admission_stop_set(text,boolean,text)', 'execute')
  and (
    not exists (select 1 from pg_roles where rolname = 'atum_gateway_billing')
    or not has_function_privilege('atum_gateway_billing', 'atum.audience_admission_stop_set(text,boolean,text)', 'execute')
  ),
  'audience_admission_stop_set is strictly service_role-only'
);

select ok(
  not has_function_privilege('public', f, 'execute')
  and not has_function_privilege('anon', f, 'execute')
  and not has_function_privilege('authenticated', f, 'execute')
  and not has_function_privilege('atum_ratelimit_preparer', f, 'execute')
  and has_function_privilege('service_role', f, 'execute'),
  f || ' retains service_role execute and zero client/preparer access'
)
from unnest(array[
  'atum.guest_usage_ceiling(uuid,uuid,uuid,text)',
  'atum.stranger_usage_ceiling(uuid,uuid,text)'
]) f;

select ok(
  not has_function_privilege('public', f, 'execute')
  and not has_function_privilege('anon', f, 'execute')
  and not has_function_privilege('authenticated', f, 'execute')
  and not has_function_privilege('service_role', f, 'execute')
  and has_function_privilege('atum_ratelimit_preparer', f, 'execute'),
  f || ' remains strictly atum_ratelimit_preparer-only'
)
from unnest(array[
  'atum.invite_guard_agent_policies()',
  'atum.directory_public_agents()',
  'atum.invite_guard_stranger_rooms()'
]) f;

-- ── 2. Default post-migrate state & input validation ─────────────────────────

select is(
  (select array_agg(scope order by scope) from atum_private.audience_admission_stops),
  array['directory']::text[],
  '0639 installs the directory admission stop already set (stranger and contacts unset)'
);

select throws_ok(
  $$select atum.audience_admission_stop_set(null, true, 'x')$$,
  '22023', 'matrix_invalid',
  'null scope rejected with 22023 matrix_invalid'
);
select throws_ok(
  $$select atum.audience_admission_stop_set('bogus', true, 'x')$$,
  '22023', 'matrix_invalid',
  'unknown scope rejected with 22023 matrix_invalid'
);
select throws_ok(
  $$select atum.audience_admission_stop_set('stranger', null, 'x')$$,
  '22023', 'matrix_invalid',
  'null stopped rejected with 22023 matrix_invalid'
);
select throws_ok(
  format('select atum.audience_admission_stop_set(%L, true, %L)', 'stranger', repeat('r', 501)),
  '22023', 'matrix_invalid',
  'over-500-char reason rejected with 22023 matrix_invalid'
);

-- ── 3. Fixtures: Alice (+ A1, A2), Bob (+ B), Fiona (friend), Sam & Pat ──────

select set_config('t.issuer', 'https://auth.atumplatform.com/', true);
select (atum.matrix_resolve_principal(current_setting('t.issuer'), 'Alice0639')->>'principal') as alice,
       (atum.matrix_resolve_principal(current_setting('t.issuer'), 'Bob0639')->>'principal') as bob,
       (atum.matrix_resolve_principal(current_setting('t.issuer'), 'Fiona0639')->>'principal') as fiona,
       (atum.matrix_resolve_principal(current_setting('t.issuer'), 'Sam0639')->>'principal') as sam,
       (atum.matrix_resolve_principal(current_setting('t.issuer'), 'Pat0639')->>'principal') as pat \gset

select atum.matrix_assign_agent(:'alice', current_setting('t.issuer'), 'AgentA10639', '@agent-0639aaaa000000000001:atumplatform.com') as agent_a1,
       atum.matrix_assign_agent(:'bob', current_setting('t.issuer'), 'AgentB0639', '@agent-0639bbbb000000000003:atumplatform.com') as agent_b \gset

select '@' || (atum.matrix_agent_create_begin(
  :'alice', '06390000-0000-4000-8000-0000000000a2', 'Alice Second 0639'
)->>'username') || ':atumplatform.com' as agent_a2_mxid \gset
select (atum.matrix_agent_create_finish(
  :'alice', '06390000-0000-4000-8000-0000000000a2', current_setting('t.issuer'), 'AgentA20639', :'agent_a2_mxid'
)->'agent'->>'principal') as agent_a2 \gset

select atum.matrix_human_user_record(:'alice', current_setting('t.issuer'), 'Alice0639', '@alice0639:atumplatform.com');
select atum.matrix_human_user_record(:'bob', current_setting('t.issuer'), 'Bob0639', '@bob0639:atumplatform.com');
select atum.matrix_human_user_record(:'fiona', current_setting('t.issuer'), 'Fiona0639', '@fiona0639:atumplatform.com');
select atum.matrix_human_user_record(:'sam', current_setting('t.issuer'), 'Sam0639', '@sam0639:atumplatform.com');
select atum.matrix_human_user_record(:'pat', current_setting('t.issuer'), 'Pat0639', '@pat0639:atumplatform.com');

select gen_random_uuid() as computer, gen_random_uuid() as incarnation \gset
insert into atum_private.agent_runtime_hosts values (:'computer', :'incarnation', repeat('a', 64));
insert into atum_private.agent_runtime_placement_hosts(computer, capacity, image, home_root, credential_binding)
values (:'computer', 4, 'image:test', '/owners', 'test');
insert into atum_private.agent_runtime(agent, owner, runtime, computer, incarnation, generation, state, desired) values
  (:'agent_a1', :'alice', 'hermes', :'computer', :'incarnation', 1, 'active', 'running'),
  (:'agent_a2', :'alice', 'hermes', :'computer', :'incarnation', 1, 'active', 'running'),
  (:'agent_b',  :'bob',   'hermes', :'computer', :'incarnation', 1, 'active', 'running');
insert into atum_private.agent_runtime_placements(agent, owner, computer, disclosure_version, state, room_id) values
  (:'agent_a1', :'alice', :'computer', 1, 'active', '!owner_a1_0639:atumplatform.com');

-- Owner-made friends (guest_contacts) + funded guest keys + current-month baselines + outbox rows.
select atum.guest_contact_set(:'alice', :'agent_a1', '@fiona0639:atumplatform.com', '!friend_a1_0639:atumplatform.com', true, 1000000)->>'id' as contact_a1,
       atum.guest_contact_set(:'alice', :'agent_a2', '@fiona0639:atumplatform.com', '!friend_a2_0639:atumplatform.com', true, 800000)->>'id' as contact_a2,
       atum.guest_contact_set(:'bob',   :'agent_b',  '@fiona0639:atumplatform.com', '!friend_b_0639:atumplatform.com',  true, 900000)->>'id' as contact_b \gset

select repeat('1', 64) as guest_key_a1,
       repeat('2', 64) as guest_key_a2,
       repeat('3', 64) as guest_key_b,
       repeat('4', 64) as pool_key_a1,
       repeat('5', 64) as pool_key_a1_final,
       repeat('6', 64) as input_digest \gset

insert into atum_private.hermes_usage_keys(key_hash, payer, agent, audience_type, audience_scope_id, state, purpose, guest_model) values
  (:'guest_key_a1', :'alice', :'agent_a1', 'guest', :'contact_a1',
    '{"final":false,"provider_disabled":false,"disable_reason":null,"applied_limit":1250000,"settled":250000}'::jsonb,
    'chat', 'openai/gpt-6-luna'),
  (:'guest_key_a2', :'alice', :'agent_a2', 'guest', :'contact_a2',
    '{"final":false,"provider_disabled":false,"disable_reason":null,"applied_limit":900000,"settled":100000}'::jsonb,
    'chat', 'openai/gpt-6-luna'),
  (:'guest_key_b', :'bob', :'agent_b', 'guest', :'contact_b',
    '{"final":false,"provider_disabled":false,"disable_reason":null,"applied_limit":950000,"settled":50000}'::jsonb,
    'chat', 'openai/gpt-6-luna'),
  (:'pool_key_a1', :'alice', :'agent_a1', 'stranger_pool', :'agent_a1',
    '{"final":false,"provider_disabled":false,"disable_reason":null,"applied_limit":5100000,"settled":100000}'::jsonb,
    'chat', 'openai/gpt-6-luna'),
  (:'pool_key_a1_final', :'alice', :'agent_a1', 'stranger_pool', :'agent_a1',
    '{"final":true,"provider_disabled":true,"disable_reason":"retired","applied_limit":100000,"settled":100000}'::jsonb,
    'chat', 'openai/gpt-6-luna');

insert into atum_private.hermes_cap_outbox(key_hash, payer, audience_type, audience_scope_id, revision, delivered) values
  (:'guest_key_a1', :'alice', 'guest', :'contact_a1', 1, 1),
  (:'guest_key_a2', :'alice', 'guest', :'contact_a2', 1, 1),
  (:'guest_key_b',  :'bob',   'guest', :'contact_b',  1, 1),
  (:'pool_key_a1',  :'alice', 'stranger_pool', :'agent_a1', 1, 1),
  (:'pool_key_a1_final', :'alice', 'stranger_pool', :'agent_a1', 7, 7);

insert into atum_private.guest_key_months(key_hash, month, baseline) values
  (:'guest_key_a1', date_trunc('month', clock_timestamp() at time zone 'UTC')::date, 250000),
  (:'guest_key_a2', date_trunc('month', clock_timestamp() at time zone 'UTC')::date, 100000),
  (:'guest_key_b',  date_trunc('month', clock_timestamp() at time zone 'UTC')::date, 50000);

insert into atum_private.stranger_key_months(key_hash, month, baseline) values
  (:'pool_key_a1', date_trunc('month', clock_timestamp() at time zone 'UTC')::date, 100000);

-- Enable scoped Friends (0612) on Alice / Agent A1.
select atum.audience_owner_edit(:'alice', :'agent_a1', 0, '[
  {"op":"put_intro","target":"public_card","value":"Hello 0639"},
  {"op":"put_share","target":"share:note","title":"Hours","value":"9-5"},
  {"op":"set_enabled","enabled":true}
]'::jsonb);

-- 0654 checks the existing live pool key before enabling stranger admission.
update atum_private.hermes_usage_keys set sealed_key = 'v1.' || repeat('x', 16) || '.' || repeat('x', 22) || '.fixture'
 where key_hash = :'pool_key_a1';
-- Enable public discoverable anyone_requests (stranger-only, contactsReach=false when 0643+ installed)
-- on Alice / Agent A1 + active Sam + pending Pat so W0-4 tests the stranger stop in isolation.
select atum.agent_public_access_write(
  :'alice', :'agent_a1', 0,
  case
    when exists (
      select 1 from pg_catalog.pg_attribute
       where attrelid = 'atum_private.agent_public_access'::regclass
         and attname = 'contacts_reach'
         and not attisdropped
    ) then '{"audienceMode":"anyone_requests","contactsReach":false,"publicDiscoverable":true,"publicBio":"Public bio 0639","publicGreeting":"Hi!","strangerMonthlyMicroUsd":5000000,"strangerDailyTurns":5}'::jsonb
    else '{"audienceMode":"anyone_requests","publicDiscoverable":true,"publicBio":"Public bio 0639","publicGreeting":"Hi!","strangerMonthlyMicroUsd":5000000,"strangerDailyTurns":5}'::jsonb
  end
);
select (atum.public_agent_start_bind(:'sam', :'agent_a1', '!stranger_sam_0639:atumplatform.com', 'Sam intro')->>'sessionId') as sam_session,
       (atum.public_agent_start_bind(:'pat', :'agent_a1', '!stranger_pat_0639:atumplatform.com', 'Pat intro')->>'sessionId') as pat_session \gset
select atum.agent_stranger_approve(:'alice', :'agent_a1', :'sam_session', false, null);

-- ── 4. Baseline positive checks & W0-12 default directory stop ───────────────

select is(
  atum.guest_usage_ceiling(:'alice', :'agent_a1', :'contact_a1', :'guest_key_a1'),
  1250000::bigint,
  'baseline guest_usage_ceiling returns baseline + cap'
);
select is(
  atum.stranger_usage_ceiling(:'alice', :'agent_a1', :'pool_key_a1'),
  5100000::bigint,
  'baseline stranger_usage_ceiling returns baseline + cap while directory stop is set'
);
select is(
  atum.directory_public_agents(),
  '[]'::jsonb,
  'W0-12: default directory stop suppresses directory_public_agents even for public_discoverable agent'
);
select is(
  (atum.invite_guard_agent_policies())->>'@agent-0639aaaa000000000001:atumplatform.com',
  'anyone',
  'directory stop leaves invite_guard_agent_policies unaffected'
);
select ok(
  (atum.invite_guard_stranger_rooms() ? '!stranger_sam_0639:atumplatform.com')
  and (atum.invite_guard_stranger_rooms() ? '!stranger_pat_0639:atumplatform.com'),
  'directory stop leaves invite_guard_stranger_rooms unaffected'
);

-- Clear directory stop -> discoverable agent appears; re-set -> empty again.
select is(
  atum.audience_admission_stop_set('directory', false, 'ga-release')->>'outboxBumped',
  '0',
  'clearing directory stop bumps zero outbox rows'
);
select ok(
  atum.directory_public_agents() @> to_jsonb('@agent-0639aaaa000000000001:atumplatform.com'::text),
  'clearing directory stop exposes public_discoverable agent'
);
select is(
  (atum.audience_admission_stop_set('directory', true, 'canary-hold')->>'stopped')::boolean,
  true,
  're-setting directory stop returns stopped=true'
);
select is(
  atum.directory_public_agents(),
  '[]'::jsonb,
  'W0-12: re-setting directory stop immediately empties directory_public_agents again'
);

-- ── 5. P-1..P-5: Live payer stop at ceilings (billing tick held) ─────────────

-- Start a scoped Friends turn BEFORE payer stop (for P-4 revalidation check).
insert into atum_private.guest_events(agent, room, event, contact, revision)
values (:'agent_a1', '!friend_a1_0639:atumplatform.com', '$ev_p4_running', :'contact_a1', 1);
select atum.audience_scope_compile(
  :'alice', :'agent_a1', '!friend_a1_0639:atumplatform.com', '$ev_p4_running',
  '@fiona0639:atumplatform.com', '@agent-0639aaaa000000000001:atumplatform.com',
  1, :'guest_key_a1', :'input_digest'
)->>'turn' as p4_turn \gset
select atum.audience_turn_running(:'alice', :'agent_a1', :'p4_turn', 1, :'input_digest');
select is(
  atum.audience_turn_check(:'alice', :'agent_a1', :'p4_turn', 1, :'input_digest'),
  true,
  'P-4 precondition: running scoped Friends turn validates before payer stop'
);

-- Commit loss stop on Alice (sibling key trigger; friend and pool keys STILL read funded!).
insert into atum_private.hermes_payer_stops(payer, reason)
values (:'alice', 'tick_loss_over_2_usd');

select is(
  atum.guest_usage_ceiling(:'alice', :'agent_a1', :'contact_a1', :'guest_key_a1'),
  null::bigint,
  'P-1: live payer stop immediately nulls guest_usage_ceiling while key still reads funded'
);
select is(
  atum.guest_usage_ceiling(:'bob', :'agent_b', :'contact_b', :'guest_key_b'),
  950000::bigint,
  'P-1 isolation: payer stop on Alice does not affect Bob'
);
select is(
  atum.stranger_usage_ceiling(:'alice', :'agent_a1', :'pool_key_a1'),
  null::bigint,
  'P-2: live payer stop immediately nulls stranger_usage_ceiling while pool key still reads funded'
);

insert into atum_private.guest_events(agent, room, event, contact, revision)
values (:'agent_a1', '!friend_a1_0639:atumplatform.com', '$ev_p3_stopped', :'contact_a1', 1);
select is(
  atum_private.audience_contact(
    :'alice', :'agent_a1', '!friend_a1_0639:atumplatform.com', '@fiona0639:atumplatform.com',
    '$ev_p3_stopped', 1, :'guest_key_a1', false
  ),
  null::jsonb,
  'P-3: live payer stop nulls scoped Friends audience_contact'
);
select is(
  atum.audience_scope_compile(
    :'alice', :'agent_a1', '!friend_a1_0639:atumplatform.com', '$ev_p3_stopped',
    '@fiona0639:atumplatform.com', '@agent-0639aaaa000000000001:atumplatform.com',
    1, :'guest_key_a1', :'input_digest'
  ),
  '{"denied":true}'::jsonb,
  'P-3: live payer stop refuses scoped Friends audience_scope_compile'
);
select is(
  atum.audience_turn_check(:'alice', :'agent_a1', :'p4_turn', 1, :'input_digest'),
  false,
  'P-4: payer stop committed mid-turn immediately revokes next revalidation'
);

-- P-5: Completed result with wallet_empty (no stop -> publishes; with stop -> refused).
delete from atum_private.hermes_payer_stops where payer = :'alice';
update atum_private.hermes_usage_keys
   set state = state || '{"provider_disabled":true,"disable_reason":"wallet_empty"}'::jsonb
 where key_hash = :'guest_key_a1';

select is(
  atum.guest_usage_ceiling(:'alice', :'agent_a1', :'contact_a1', :'guest_key_a1'),
  1250000::bigint,
  'P-5a: wallet_empty without payer stop keeps non-null ceiling so paid result can publish'
);
select ok(
  atum_private.audience_contact(
    :'alice', :'agent_a1', '!friend_a1_0639:atumplatform.com', '@fiona0639:atumplatform.com',
    '$ev_p4_running', 1, :'guest_key_a1', true
  ) is not null,
  'P-5a: completed scoped Friends turn allowed to publish when only wallet_empty (no stop)'
);

insert into atum_private.hermes_payer_stops(payer, reason)
values (:'alice', 'counter_decreased');
select is(
  atum.guest_usage_ceiling(:'alice', :'agent_a1', :'contact_a1', :'guest_key_a1'),
  null::bigint,
  'P-5b: payer stop nulls ceiling even for completed wallet_empty turn'
);
select is(
  atum_private.audience_contact(
    :'alice', :'agent_a1', '!friend_a1_0639:atumplatform.com', '@fiona0639:atumplatform.com',
    '$ev_p4_running', 1, :'guest_key_a1', true
  ),
  null::jsonb,
  'P-5b: completed scoped Friends publication refused immediately under payer stop'
);

-- Restore Alice funding & clear payer stop.
delete from atum_private.hermes_payer_stops where payer = :'alice';
update atum_private.hermes_usage_keys
   set state = state || '{"provider_disabled":false,"disable_reason":null}'::jsonb
 where key_hash = :'guest_key_a1';
select is(
  atum.guest_usage_ceiling(:'alice', :'agent_a1', :'contact_a1', :'guest_key_a1'),
  1250000::bigint,
  'clearing payer stop restores guest_usage_ceiling'
);

-- ── 6. P-6: Live block recheck at guest_usage_ceiling ────────────────────────

-- Per-agent block on agent_a1 while Fiona's guest_contacts row stays enabled.
insert into atum_private.agent_stranger_blocks(owner, agent, visitor_principal, visitor_mxid)
values (:'alice', :'agent_a1', :'fiona', '@fiona0639:atumplatform.com');

select is(
  atum.guest_usage_ceiling(:'alice', :'agent_a1', :'contact_a1', :'guest_key_a1'),
  null::bigint,
  'P-6: per-agent block nulls guest_usage_ceiling while guest_contacts row remains enabled'
);
select is(
  atum.audience_turn_check(:'alice', :'agent_a1', :'p4_turn', 1, :'input_digest'),
  false,
  'P-6: per-agent block immediately revokes scoped Friends revalidation'
);
select is(
  atum.guest_usage_ceiling(:'alice', :'agent_a2', :'contact_a2', :'guest_key_a2'),
  900000::bigint,
  'P-6 scope: per-agent block on A1 does not block A2'
);
select is(
  atum.guest_usage_ceiling(:'bob', :'agent_b', :'contact_b', :'guest_key_b'),
  950000::bigint,
  'P-6 scope: Alice block does not affect Bob'
);

-- Principal match survives even if stored visitor_mxid differs from current c.mxid.
update atum_private.agent_stranger_blocks
   set visitor_mxid = '@old-fiona0639:atumplatform.com'
 where owner = :'alice' and agent = :'agent_a1' and visitor_principal = :'fiona';
select is(
  atum.guest_usage_ceiling(:'alice', :'agent_a1', :'contact_a1', :'guest_key_a1'),
  null::bigint,
  'P-6: block still matches via visitor_principal through human_matrix_users when visitor_mxid differs'
);

-- Owner-wide block (agent IS NULL) blocks all of Alice's assistants, never Bob's.
delete from atum_private.agent_stranger_blocks where owner = :'alice';
insert into atum_private.agent_stranger_blocks(owner, agent, visitor_principal, visitor_mxid)
values (:'alice', null, :'fiona', '@fiona0639:atumplatform.com');
select is(
  atum.guest_usage_ceiling(:'alice', :'agent_a1', :'contact_a1', :'guest_key_a1'),
  null::bigint,
  'P-6: owner-wide block (agent IS NULL) nulls guest_usage_ceiling on A1'
);
select is(
  atum.guest_usage_ceiling(:'alice', :'agent_a2', :'contact_a2', :'guest_key_a2'),
  null::bigint,
  'P-6: owner-wide block (agent IS NULL) nulls guest_usage_ceiling on A2'
);
select is(
  atum.guest_usage_ceiling(:'bob', :'agent_b', :'contact_b', :'guest_key_b'),
  950000::bigint,
  'P-6: owner-wide block on Alice never affects Bob'
);

-- Clean up blocks and verify immediate recovery.
delete from atum_private.agent_stranger_blocks where owner = :'alice';
select is(
  atum.guest_usage_ceiling(:'alice', :'agent_a1', :'contact_a1', :'guest_key_a1'),
  1250000::bigint,
  'removing block restores guest_usage_ceiling'
);

-- ── 7. W0-4, W0-5, W0-6: Emergency admission stops ('stranger' & 'contacts') ─

-- Clear 'directory' first so we prove 'stranger' stop alone empties all three exports.
select atum.audience_admission_stop_set('directory', false, 'test-clear-dir');
select ok(
  atum.directory_public_agents() @> to_jsonb('@agent-0639aaaa000000000001:atumplatform.com'::text),
  'precondition: directory_public_agents lists agent before stranger stop'
);

select (select revision from atum_private.hermes_cap_outbox where key_hash = :'pool_key_a1') as pool_rev_before,
       (select revision from atum_private.hermes_cap_outbox where key_hash = :'pool_key_a1_final') as pool_final_rev_before \gset

select atum.audience_admission_stop_set('stranger', true, 'incident-0639') as stop_res \gset
select is(
  (:'stop_res'::jsonb)->>'stopped',
  'true',
  'W0-4: stranger stop reports stopped=true'
);
select is(
  (:'stop_res'::jsonb)->>'outboxBumped',
  '1',
  'W0-4: stranger stop bumps only live non-final stranger_pool outbox rows'
);
select is(
  (select revision from atum_private.hermes_cap_outbox where key_hash = :'pool_key_a1'),
  :'pool_rev_before'::bigint + 1,
  'W0-4: live stranger_pool outbox revision incremented by 1'
);
select is(
  (select revision from atum_private.hermes_cap_outbox where key_hash = :'pool_key_a1_final'),
  :'pool_final_rev_before'::bigint,
  'W0-4: finalized stranger_pool outbox revision untouched'
);
select is(
  atum.stranger_usage_ceiling(:'alice', :'agent_a1', :'pool_key_a1'),
  null::bigint,
  'W0-4: stranger stop immediately nulls stranger_usage_ceiling'
);
select is(
  atum.invite_guard_agent_policies(),
  '{}'::jsonb,
  'W0-4: stranger stop empties invite_guard_agent_policies'
);
select is(
  atum.directory_public_agents(),
  '[]'::jsonb,
  'W0-4: stranger stop empties directory_public_agents even when directory stop is clear'
);
select is(
  atum.invite_guard_stranger_rooms(),
  '{}'::jsonb,
  'W0-4: stranger stop empties invite_guard_stranger_rooms'
);
select is(
  atum.guest_usage_ceiling(:'alice', :'agent_a1', :'contact_a1', :'guest_key_a1'),
  1250000::bigint,
  'W0-4: owner-made friend guest_usage_ceiling untouched by stranger stop'
);
select is(
  (select revision from atum_private.hermes_cap_outbox where key_hash = :'guest_key_a1'),
  1::bigint,
  'W0-4: owner-made friend guest outbox untouched by stranger stop'
);
select is(
  atum.stranger_turn_admit(:'alice', :'agent_a1', '!stranger_pat_0639:atumplatform.com', '@pat0639:atumplatform.com', '$ev_pat_stop')->>'status',
  'pending_approval',
  'W0-4: pending session keeps zero-LLM pending_approval notice while stop is set'
);

-- W0-5: Owner policy write while stranger stop is active leaves zero admission & empty exports.
select is(
  (atum.agent_public_access_write(:'alice', :'agent_a1', 1,
    '{"audienceMode":"anyone_front_desk","publicDiscoverable":true,"strangerMonthlyMicroUsd":6000000}'::jsonb)->>'revision')::bigint,
  2::bigint,
  'W0-5: owner policy write still commits while stranger stop is set'
);
select is(
  atum.stranger_usage_ceiling(:'alice', :'agent_a1', :'pool_key_a1'),
  null::bigint,
  'W0-5: stranger_usage_ceiling stays null after owner policy write during stop'
);
select is(
  atum.invite_guard_agent_policies(),
  '{}'::jsonb,
  'W0-5: invite_guard_agent_policies stays empty after owner policy write during stop'
);

-- W0-6: Owner controls (block) succeed while stranger stop is set.
select is(
  atum.agent_stranger_block(:'alice', :'agent_a1', :'sam_session', false)->'session'->>'state',
  'blocked',
  'W0-6: owner block control succeeds while stranger stop is set'
);

-- Clearing stranger stop bumps live pool outbox and restores ceiling & exports (minus blocked Sam).
select is(
  (atum.audience_admission_stop_set('stranger', false, 'resolved')->>'outboxBumped')::bigint,
  1::bigint,
  'clearing stranger stop wakes live stranger_pool outbox for billing reconciliation'
);
select is(
  atum.stranger_usage_ceiling(:'alice', :'agent_a1', :'pool_key_a1'),
  6100000::bigint,
  'clearing stranger stop restores stranger_usage_ceiling with updated policy cap'
);
select is(
  (atum.invite_guard_agent_policies())->>'@agent-0639aaaa000000000001:atumplatform.com',
  'anyone',
  'clearing stranger stop restores invite_guard_agent_policies'
);
select ok(
  not (atum.invite_guard_stranger_rooms() ? '!stranger_sam_0639:atumplatform.com')
  and (atum.invite_guard_stranger_rooms() ? '!stranger_pat_0639:atumplatform.com'),
  'clearing stranger stop restores non-blocked room while keeping W0-6 blocked session excluded'
);

-- 'contacts' stop scope in Migration P: persists stop without touching owner-made friends or stranger path.
select is(
  (atum.audience_admission_stop_set('contacts', true, 'reach-drill')->>'outboxBumped')::bigint,
  0::bigint,
  'contacts stop in 0639 bumps zero owner-made friend outbox rows'
);
select is(
  atum.guest_usage_ceiling(:'alice', :'agent_a1', :'contact_a1', :'guest_key_a1'),
  1250000::bigint,
  'contacts stop leaves owner-made friend guest_usage_ceiling untouched'
);
select is(
  atum.stranger_usage_ceiling(:'alice', :'agent_a1', :'pool_key_a1'),
  6100000::bigint,
  'contacts stop leaves stranger_usage_ceiling untouched'
);
select is(
  (atum.audience_admission_stop_set('contacts', false, null)->>'stopped')::boolean,
  false,
  'clearing contacts stop removes the stop row'
);
select is(
  (select count(*)::int from atum_private.audience_admission_stops),
  0,
  'all stops cleared cleanly inside test transaction'
);

select * from finish();
rollback;
