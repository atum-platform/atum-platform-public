-- 0271: cloud-controlled roster presentation policy.
--
-- Proves: the policy tables/functions are private and service-only; the audience
-- comes from an explicit operator assignment on an active human (no client field);
-- two accounts receive different effective values; set/replay/conflict/clear and
-- generation are exact; the Founder row gains presentation without moving identity
-- or exposing a principal/email; placeholders gain no app, version, bot, launch
-- eligibility or consent; an unreadable/unknown owner is refused.
--
-- Identities are distinct Matrix principals. The beta allowlist is deliberately not
-- used: 0051/0135 scope it to auth.users/invites, and no principal is auth.users.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select no_plan();

create function pg_temp.err(p_sql text) returns text language plpgsql as $$
declare v_state text; v_msg text;
begin
  execute p_sql; return 'no error';
exception when others then
  get stacked diagnostics v_state = returned_sqlstate, v_msg = message_text;
  return v_state || ':' || v_msg;
end $$;

-- ── Boundary ────────────────────────────────────────────────────────────────────────────
select ok((select relrowsecurity from pg_class where oid = t::regclass), t || ' keeps RLS')
  from unnest(array['atum_private.roster_policy', 'atum_private.roster_audience_assignments',
    'atum_private.roster_policy_events']) t;
select ok(not has_table_privilege(r, t, 'SELECT,INSERT,UPDATE,DELETE,TRUNCATE'), r || ' has no privilege on ' || t)
  from unnest(array['anon', 'authenticated', 'service_role']) r,
    unnest(array['atum_private.roster_policy', 'atum_private.roster_audience_assignments',
      'atum_private.roster_policy_events']) t;
select ok(has_function_privilege('service_role', f, 'EXECUTE')
    and not has_function_privilege('anon', f, 'EXECUTE')
    and not has_function_privilege('authenticated', f, 'EXECUTE')
    and not has_function_privilege('public', f, 'EXECUTE'), f || ' is service-only')
  from unnest(array[
    'atum.roster_policy_set(text,uuid,text,text,text,boolean,integer,text,text)',
    'atum.roster_policy_clear(text,uuid,text,text,text,text)',
    'atum.roster_audience_assign(text,uuid,uuid,text)',
    'atum.roster_audience_clear(text,uuid,uuid,text)',
    'atum.roster_policy_plan(text,text)',
    'atum.roster_audience_plan(uuid)',
    'atum.roster_policy_effective(uuid)']) f;
select ok(prosecdef and proconfig @> array['search_path=pg_catalog, pg_temp'],
    'definer and pinned search_path: ' || p.oid::regprocedure)
  from pg_proc p
  where p.pronamespace = 'atum'::regnamespace
    and p.proname in ('roster_policy_set', 'roster_policy_clear', 'roster_audience_assign',
      'roster_audience_clear', 'roster_policy_plan', 'roster_audience_plan', 'roster_policy_effective');
select ok(not has_function_privilege(r, p.oid, 'EXECUTE'), p.oid::regprocedure || ' is private to ' || r)
  from pg_proc p, unnest(array['service_role', 'authenticated', 'anon']) r
  where p.pronamespace = 'atum_private'::regnamespace and p.proname like 'roster\_%';

-- ── People ─────────────────────────────────────────────────────────────────────────────
select set_config('t.i', atum.matrix_resolve_principal('https://roster-0271.example', 'INTERNAL00000000000000000001')->>'principal', true);
select set_config('t.p', atum.matrix_resolve_principal('https://roster-0271.example', 'PUBLIC0000000000000000000001')->>'principal', true);
select set_config('t.f', atum.matrix_resolve_principal('https://roster-0271.example', 'FOUNDER000000000000000000001')->>'principal', true);
select set_config('t.a', atum.matrix_assign_agent(current_setting('t.i')::uuid, 'https://roster-0271.example',
  'AGENT027100000000000000000001', '@agent-0271:roster.example')::text, true);
select set_config('t.x', gen_random_uuid()::text, true);
select set_config('t.s', atum.matrix_resolve_principal('https://roster-0271.example', 'SUSPEND00000000000000000001')->>'principal', true);
select atum.matrix_human_user_record(current_setting('t.f')::uuid, 'https://roster-0271.example', 'FOUNDER000000000000000000001',
  '@user-ffffffffffffffffffffffffffffffff:roster.example');
update atum.principals set state = 'suspended' where id = current_setting('t.s')::uuid;

select is(atum.roster_audience_plan(current_setting('t.p')::uuid)->>'audience', 'public',
  'an unassigned active human falls back to the public audience');
select is(atum.roster_audience_plan(current_setting('t.p')::uuid)->>'exists', 'true', 'the plan names a real person');

set local role service_role;

-- ── Effective reads are owner-scoped and empty by default ────────────────────────────
select is(atum.roster_policy_effective(current_setting('t.p')::uuid),
  jsonb_build_object('audience', 'public', 'entries', '[]'::jsonb),
  'no policy row is auto-enabled: a missing policy falls through to the reviewed base');
select is(atum.roster_policy_effective(current_setting('t.p')::uuid)->>'audience', 'public',
  'the public owner resolves the public audience');
select throws_ok(format('select atum.roster_policy_effective(%L)', current_setting('t.a')),
  '42501', 'roster_policy_denied', 'an agent has no roster read');
select throws_ok(format('select atum.roster_policy_effective(%L)', current_setting('t.s')),
  '42501', 'roster_policy_denied', 'a suspended person has no roster read');
select throws_ok(format('select atum.roster_policy_effective(%L)', current_setting('t.x')),
  '42501', 'roster_policy_denied', 'an unknown principal has no roster read');

-- ── Explicit narrow audience assignment ───────────────────────────────────────────────
select throws_ok($$select atum.roster_audience_assign('op:minh', '27000000-0000-4000-8000-000000000011', gen_random_uuid(), 'internal test')$$,
  '42501', 'roster_policy_denied', 'an unknown principal cannot be assigned');
select throws_ok(format('select atum.roster_audience_assign(%L, %L, %L, %L)', 'op:minh',
  '27000000-0000-4000-8000-000000000012', current_setting('t.a'), 'internal test'),
  '42501', 'roster_policy_denied', 'an agent cannot be assigned');
select throws_ok(format('select atum.roster_audience_assign(%L, %L, %L, %L)', 'op:minh',
  '27000000-0000-4000-8000-000000000013', current_setting('t.s'), 'internal test'),
  '42501', 'roster_policy_denied', 'a suspended person cannot be assigned');
select is(atum.roster_audience_assign('op:minh', '27000000-0000-4000-8000-000000000014', current_setting('t.i')::uuid,
    'owner-approved internal roster test'),
  jsonb_build_object('principal', current_setting('t.i'), 'audience', 'internal', 'generation', 1, 'replayed', false),
  'an active human is assigned the internal audience');
select is(atum.roster_audience_assign('op:minh', '27000000-0000-4000-8000-000000000014', current_setting('t.i')::uuid,
    'owner-approved internal roster test'),
  jsonb_build_object('principal', current_setting('t.i'), 'audience', 'internal', 'generation', 1, 'replayed', true),
  'the same request replays');
select throws_ok(format('select atum.roster_audience_assign(%L, %L, %L, %L)', 'op:minh',
  '27000000-0000-4000-8000-000000000014', current_setting('t.p'), 'another person'),
  'PT409', 'roster_policy_request_conflict', 'the same request for another person conflicts');
select is(atum.roster_policy_effective(current_setting('t.i')::uuid)->>'audience', 'internal',
  'the assigned owner now resolves internal');
select is(atum.roster_policy_effective(current_setting('t.p')::uuid)->>'audience', 'public',
  'the public owner is unchanged');
select is(atum.roster_audience_clear('op:minh', '27000000-0000-4000-8000-000000000015', current_setting('t.i')::uuid,
    'end the internal preview'),
  jsonb_build_object('principal', current_setting('t.i'), 'cleared', true, 'generation', 1, 'replayed', false),
  'clearing the assignment removes the internal audience');
select is(atum.roster_policy_effective(current_setting('t.i')::uuid)->>'audience', 'public',
  'the cleared principal falls back to public');
select is(atum.roster_audience_plan(current_setting('t.i')::uuid)->>'generation', '1',
  'the plan remembers the last assignment generation');
select is(atum.roster_audience_assign('op:minh', '27000000-0000-4000-8000-000000000016', current_setting('t.i')::uuid,
    'restore the internal preview')->>'generation', '2',
  're-assignment advances the generation instead of replaying the first request');
select is(atum.roster_policy_effective(current_setting('t.i')::uuid)->>'audience', 'internal',
  'the restored assignment resolves internal again');

-- ── Policy validation and writes ──────────────────────────────────────────────────────
select is(pg_temp.err($$select atum.roster_policy_set('op:minh', gen_random_uuid(), 'app', 'not-a-uuid', 'public', true, 0, 'available', 'r')$$),
  '22023:roster_policy_invalid', 'an app entry id is the stable UUID');
select is(pg_temp.err($$select atum.roster_policy_set('op:minh', gen_random_uuid(), 'official_account', 'founder2', 'public', true, 0, 'available', 'r')$$),
  '22023:roster_policy_invalid', 'the only official roster entry is the founder role');
select is(pg_temp.err($$select atum.roster_policy_set('op:minh', gen_random_uuid(), 'app', '6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1001', 'beta', true, 0, 'available', 'r')$$),
  '22023:roster_policy_invalid', 'the audience vocabulary is closed');
select is(pg_temp.err($$select atum.roster_policy_set('op:minh', gen_random_uuid(), 'app', '6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1001', 'public', true, -1, 'available', 'r')$$),
  '22023:roster_policy_invalid', 'order is non-negative');
select is(pg_temp.err($$select atum.roster_policy_set('op:minh', gen_random_uuid(), 'app', '6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1001', 'public', true, 0, 'hidden', 'r')$$),
  '22023:roster_policy_invalid', 'roster state is closed');
select is(pg_temp.err($$select atum.roster_policy_set('migration:0271', gen_random_uuid(), 'app', '6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1001', 'public', true, 0, 'available', 'r')$$),
  '22023:roster_policy_invalid', 'a migration is never an operator');
select is(pg_temp.err($$select atum.roster_policy_set('op:minh', null, 'app', '6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1001', 'public', true, 0, 'available', 'r')$$),
  '22023:roster_policy_invalid', 'a request id is required');
select is(pg_temp.err($$select atum.roster_policy_set('op:minh', gen_random_uuid(), 'app', '6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1001', 'public', true, 0, 'available', '')$$),
  '22023:roster_policy_invalid', 'a reason is required');

select is(atum.roster_policy_set('op:minh', '27000000-0000-4000-8000-000000000021', 'app',
    '6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1001', 'internal', false, 42, 'available', 'internal preview'),
  jsonb_build_object('entry_kind', 'app', 'entry_id', '6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1001', 'audience', 'internal',
    'roster_default', false, 'roster_order', 42, 'roster_state', 'available', 'generation', 1, 'replayed', false),
  'an operator writes one effective presentation row');
select is(atum.roster_policy_effective(current_setting('t.i')::uuid)->'entries'->0,
  jsonb_build_object('entry_kind', 'app', 'entry_id', '6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1001',
    'roster_default', false, 'roster_order', 42, 'roster_state', 'available'),
  'the internal owner receives the changed default/order/state');
select is(atum.roster_policy_effective(current_setting('t.p')::uuid)->'entries', '[]'::jsonb,
  'the public owner gets no internal row: audience isolation');
select is(atum.roster_policy_set('op:minh', '27000000-0000-4000-8000-000000000023', 'app',
    '6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1001', 'public', true, 6, 'coming_soon', 'public placeholder')->>'generation', '1',
  'the public placeholder row is an explicit operator write');
select is(atum.roster_policy_effective(current_setting('t.p')::uuid)->'entries'->0,
  jsonb_build_object('entry_kind', 'app', 'entry_id', '6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1001',
    'roster_default', true, 'roster_order', 6, 'roster_state', 'coming_soon'),
  'the public owner receives its own row: two accounts, different defaults');
select is(atum.roster_policy_set('op:minh', '27000000-0000-4000-8000-000000000021', 'app',
    '6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1001', 'internal', false, 42, 'available', 'internal preview')->>'replayed', 'true',
  'the same request replays instead of applying twice');
select throws_ok($$select atum.roster_policy_set('op:minh', '27000000-0000-4000-8000-000000000021', 'app',
  '6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1001', 'internal', true, 42, 'available', 'different')$$,
  'PT409', 'roster_policy_request_conflict', 'the same request for a different value conflicts');
select is(atum.roster_policy_clear('op:minh', '27000000-0000-4000-8000-000000000022', 'app',
    '6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1001', 'internal', 'remove the internal preview')->>'generation', '1',
  'clearing reports the removed generation');
select is(atum.roster_policy_effective(current_setting('t.i')::uuid)->'entries', '[]'::jsonb,
  'clearing falls through to the reviewed base (no seeded row)');
select is(atum.roster_policy_clear('op:minh', '27000000-0000-4000-8000-000000000022', 'app',
    '6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1001', 'internal', 'remove the internal preview')->>'replayed', 'true',
  'the clear request replays');

-- ── Operator audit is exact and replay does not duplicate it ─────────────────────────
reset role;
select is((select count(*)::int from atum_private.roster_policy_events
    where operator = 'op:minh' and request = '27000000-0000-4000-8000-000000000021'), 1,
  'a replayed set request records exactly one audit row');
select ok(exists (
    select 1 from atum_private.roster_policy_events e
    where e.operator = 'op:minh' and e.request = '27000000-0000-4000-8000-000000000021'
      and e.action = 'policy_set' and e.entry_kind = 'app'
      and e.entry_id = '6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1001' and e.audience = 'internal'
      and e.from_value is null
      and e.to_value = '{"roster_default":false,"roster_order":42,"roster_state":"available"}'::jsonb
      and e.generation = 1 and e.reason = 'internal preview'),
  'the set audit records the exact presentation transition');
select ok(exists (
    select 1 from atum_private.roster_policy_events e
    where e.operator = 'op:minh' and e.request = '27000000-0000-4000-8000-000000000022'
      and e.action = 'policy_cleared'
      and e.entry_id = '6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1001' and e.audience = 'internal'
      and e.from_value = '{"roster_default":false,"roster_order":42,"roster_state":"available"}'::jsonb
      and e.to_value is null and e.generation = 1),
  'the clear audit records what was removed');
select ok(exists (
    select 1 from atum_private.roster_policy_events e
    where e.operator = 'op:minh' and e.request = '27000000-0000-4000-8000-000000000014'
      and e.action = 'audience_assigned' and e.audience = 'internal'
      and e.to_value = jsonb_build_object('principal', current_setting('t.i')::uuid)
      and e.generation = 1),
  'the audience assignment is audited with the exact principal');
select ok(exists (
    select 1 from atum_private.roster_policy_events e
    where e.operator = 'op:minh' and e.request = '27000000-0000-4000-8000-000000000015'
      and e.action = 'audience_cleared' and e.audience = 'internal'
      and e.to_value = jsonb_build_object('principal', current_setting('t.i')::uuid)),
  'the audience clear is audited');
set local role service_role;

-- ── No execution surface from presentation ────────────────────────────────────────────
reset role;
select is((select count(*)::int from atum.apps where id in ('6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1001',
    '6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1002', '6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1003',
    '6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1004')), 0,
  'a presentation row creates no app');
select is((select count(*)::int from atum.app_versions where app_id in ('6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1001',
    '6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1002', '6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1003',
    '6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1004')), 0,
  'nor a version');
select is((select count(*)::int from atum_private.app_bots where app_id in ('6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1001',
    '6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1002', '6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1003',
    '6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1004')), 0,
  'nor a bot');
select is((select count(*)::int from atum.app_launch_eligible_apps where app_id in ('6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1001',
    '6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1002', '6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1003',
    '6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1004')), 0,
  'nor launch eligibility');
select is((select count(*)::int from atum_private.roster_policy
    where entry_id not in ('6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1001', '6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1002',
      '6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1003', '6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1004')), 0,
  'only the explicitly written placeholder row exists');
set local role service_role;

-- ── Founder presentation without moving identity ─────────────────────────────────────
select is(atum.account_verification_set('op:minh', '@user-ffffffffffffffffffffffffffffffff:roster.example', 'official',
    'founder', 'the configured Founder', '27000000-0000-4000-8000-000000000031')#>>'{role}', 'founder',
  'the configured official human holds the founder role');
select is(atum.official_accounts(current_setting('t.p')::uuid),
  jsonb_build_object('founder', jsonb_build_object('user_id', '@user-ffffffffffffffffffffffffffffffff:roster.example'),
    'accounts', jsonb_build_array(jsonb_build_object('user_id', '@user-ffffffffffffffffffffffffffffffff:roster.example',
      'tier', 'official', 'role', 'founder', 'handle', null,
      'roster_default', true, 'roster_order', 0, 'roster_state', 'available'))),
  'without a policy row the Founder keeps the current default/order/state');
select ok(position('principal' in atum.official_accounts(current_setting('t.p')::uuid)::text) = 0
    and position('email' in atum.official_accounts(current_setting('t.p')::uuid)::text) = 0,
  'the answer carries no principal or email');
select is(atum.roster_policy_set('op:minh', '27000000-0000-4000-8000-000000000032', 'official_account', 'founder',
    'public', false, 5, 'coming_soon', 'public founder preview')->>'generation', '1',
  'the Founder presentation is policy-controlled per audience');
select is(atum.official_accounts(current_setting('t.p')::uuid)->'accounts'->0,
  jsonb_build_object('user_id', '@user-ffffffffffffffffffffffffffffffff:roster.example', 'tier', 'official',
    'role', 'founder', 'handle', null, 'roster_default', false, 'roster_order', 5, 'roster_state', 'coming_soon'),
  'the public Founder row takes the effective presentation');
select is(atum.official_accounts(current_setting('t.i')::uuid)->'accounts'->0,
  jsonb_build_object('user_id', '@user-ffffffffffffffffffffffffffffffff:roster.example', 'tier', 'official',
    'role', 'founder', 'handle', null, 'roster_default', true, 'roster_order', 0, 'roster_state', 'available'),
  'the internal Founder row is unaffected by the public row');
select is(atum.official_accounts(current_setting('t.p')::uuid)->'founder',
  jsonb_build_object('user_id', '@user-ffffffffffffffffffffffffffffffff:roster.example'),
  'the Founder wrapper stays exactly its Matrix user ID');
select is(jsonb_array_length(atum.roster_policy_effective(current_setting('t.p')::uuid)->'entries'), 2,
  'the same public owner resolves both the app and official rows');
select is((select array_agg(e->>'entry_kind' order by e->>'entry_kind')
    from jsonb_array_elements(atum.roster_policy_effective(current_setting('t.p')::uuid)->'entries') e),
  array['app', 'official_account'], 'the effective answer carries both entry kinds without moving identity');
reset role;
select ok(exists (
    select 1 from atum_private.roster_policy_events e
    where e.operator = 'op:minh' and e.request = '27000000-0000-4000-8000-000000000032'
      and e.action = 'policy_set' and e.entry_kind = 'official_account'
      and e.entry_id = 'founder' and e.audience = 'public' and e.generation = 1),
  'the Founder presentation change is audited by role, not by Matrix ID');
reset role;
set local role anon;
select throws_ok(format('select atum.roster_policy_effective(%L)', current_setting('t.p')), '42501',
  'permission denied for function roster_policy_effective',
  'an anonymous caller cannot read the effective policy');
reset role;

select * from finish();
rollback;
