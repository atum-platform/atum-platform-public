-- 0615: S2 (runtime = 'hermes') agent_service_status tests and S1 delegation regression checks.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select no_plan();

create function pg_temp.keys_sorted(p_obj jsonb) returns text[] language sql as $$
  select coalesce(array_agg(k order by k collate "C"), array[]::text[])
  from jsonb_object_keys(p_obj) k
$$;

create function pg_temp.err_detail(p_sql text) returns text language plpgsql as $$
declare v_state text; v_msg text; v_detail text;
begin
  execute p_sql;
  return 'no error';
exception when others then
  get stacked diagnostics v_state = returned_sqlstate, v_msg = message_text, v_detail = pg_exception_detail;
  return v_state || ':' || v_msg || ':' || coalesce(v_detail, '');
end $$;

-- 1. ACLs and predecessor preservation.
select ok(
  has_function_privilege('service_role', 'atum.agent_service_status(uuid,uuid)', 'EXECUTE')
  and not has_function_privilege('public', 'atum.agent_service_status(uuid,uuid)', 'EXECUTE')
  and not has_function_privilege('anon', 'atum.agent_service_status(uuid,uuid)', 'EXECUTE')
  and not has_function_privilege('authenticated', 'atum.agent_service_status(uuid,uuid)', 'EXECUTE'),
  'atum.agent_service_status remains executable by service_role only');
select ok(
  not has_function_privilege('public', 'atum_private.hermes_pre_agent_service_status(uuid,uuid)', 'EXECUTE')
  and not has_function_privilege('anon', 'atum_private.hermes_pre_agent_service_status(uuid,uuid)', 'EXECUTE')
  and not has_function_privilege('authenticated', 'atum_private.hermes_pre_agent_service_status(uuid,uuid)', 'EXECUTE')
  and not has_function_privilege('service_role', 'atum_private.hermes_pre_agent_service_status(uuid,uuid)', 'EXECUTE'),
  'legacy helper atum_private.hermes_pre_agent_service_status is revoked from public, anon, authenticated, and service_role');
select is(
  (select md5(prosrc) from pg_proc where oid = 'atum_private.hermes_pre_agent_service_status(uuid,uuid)'::regprocedure),
  'c23a6782abf7c3ee223370658b65fd2c',
  'legacy 0219 agent_service_status body is preserved byte for byte');

-- Fixture: active human owners (separate default-agent owners per matrix_assign_agent), one S2 Hermes agent, one S1 non-Hermes agent.
select set_config('t615.owner',
  atum.matrix_resolve_principal('https://service-status-615.test/', 'OWNER615')->>'principal', true);
select set_config('t615.s1_owner',
  atum.matrix_resolve_principal('https://service-status-615.test/', 'S1OWNER615')->>'principal', true);
select set_config('t615.other_owner',
  atum.matrix_resolve_principal('https://service-status-615.test/', 'OTHER615')->>'principal', true);
select set_config('t615.hermes',
  atum.matrix_assign_agent(current_setting('t615.owner')::uuid,
    'https://service-status-615.test/', 'hermes-615', '@hermes615:service-status-615.test')::text, true);
select set_config('t615.s1',
  atum.matrix_assign_agent(current_setting('t615.s1_owner')::uuid,
    'https://service-status-615.test/', 's1-615', '@s1615:service-status-615.test')::text, true);
select set_config('t615.computer', '61500000-0000-4000-8000-000000000001', true);
select set_config('t615.incarnation', '61500000-0000-4000-8000-000000000002', true);
select set_config('t615.incarnation_rotated', '61500000-0000-4000-8000-000000000003', true);

update atum.matrix_agents set answering_mode = 'cloud'
  where principal in (current_setting('t615.hermes')::uuid, current_setting('t615.s1')::uuid);

insert into atum_private.agent_runtime_hosts(computer, incarnation, digest)
  values (current_setting('t615.computer')::uuid, current_setting('t615.incarnation')::uuid, repeat('a', 64));
insert into atum_private.agent_runtime_placement_hosts(computer, capacity, enabled, image, home_root, credential_binding)
  values (current_setting('t615.computer')::uuid, 4, true, 'image:615', '/owners', 'binding:615');

select set_config('t615.s2_updated_at', (clock_timestamp() - interval '5 minutes')::text, true);
insert into atum_private.agent_runtime(agent, owner, runtime, generation, state, desired, computer, incarnation, ratelimit_override_receipt, updated_at)
  values (
    current_setting('t615.hermes')::uuid,
    current_setting('t615.owner')::uuid,
    'hermes', 1, 'active', 'running',
    current_setting('t615.computer')::uuid,
    current_setting('t615.incarnation')::uuid,
    jsonb_build_object(
      'matrix_user', '@hermes615:service-status-615.test',
      'override', '{"messages_per_second":0,"burst_count":0}'::jsonb,
      'cleanup', 'complete'
    ),
    current_setting('t615.s2_updated_at')::timestamptz
  );
insert into atum_private.agent_runtime_placements(agent, owner, computer, disclosure_basis, disclosure_version, state, created_at)
  values (
    current_setting('t615.hermes')::uuid,
    current_setting('t615.owner')::uuid,
    current_setting('t615.computer')::uuid,
    'service_policy', 1, 'active',
    clock_timestamp() - interval '10 minutes'
  );

-- The healthy S2 binding is five minutes old, beyond 0665's startup grace.
insert into atum_private.agent_runtime_credentials(digest, agent, generation, computer, incarnation, audience, expires_at)
  select repeat('6', 64), agent, generation, computer, incarnation, audience, clock_timestamp() + interval '60 seconds'
  from atum_private.agent_runtime where agent = current_setting('t615.hermes')::uuid;

-- Seed a stale Nov-16 S1 cloud_presence row on the S2 Hermes agent (the exact live prod failure).
insert into atum_private.cloud_presence(agent, owner, seen_at, present_since, outcome, reason)
  values (
    current_setting('t615.hermes')::uuid,
    current_setting('t615.owner')::uuid,
    '2026-11-16T05:41:37.363Z'::timestamptz,
    '2026-11-10T00:00:00.000Z'::timestamptz,
    'granted', null
  );

create function pg_temp.hermes_status() returns jsonb language sql as $$
  select atum.agent_service_status(current_setting('t615.owner')::uuid, current_setting('t615.hermes')::uuid)
$$;
create function pg_temp.s1_status() returns jsonb language sql as $$
  select atum.agent_service_status(current_setting('t615.s1_owner')::uuid, current_setting('t615.s1')::uuid)
$$;

-- 2. Healthy active S2 Hermes agent WITH stale Nov-16 cloud_presence returns working + closed Shell shape.
create temporary table r_working on commit drop as select pg_temp.hermes_status() r;
select is((select r->>'state' from r_working), 'working',
  'healthy S2 hermes agent ignores stale Nov-16 cloud_presence and reports working');
select is((select pg_temp.keys_sorted(r) from r_working),
  array['agentPrincipal', 'asOf', 'presentSince', 'profile', 'state'],
  'working response matches closed Shell agentServiceStatusResult shape (no serverDownSince, no reason)');
select ok((select r->>'profile' = 'atum.agent-service-status/1'
    and r->>'agentPrincipal' = current_setting('t615.hermes')
    and jsonb_typeof(r->'asOf') = 'number'
    and jsonb_typeof(r->'presentSince') = 'number'
    and (r->>'presentSince')::bigint = floor(extract(epoch from current_setting('t615.s2_updated_at')::timestamptz) * 1000)::bigint
    and (r->>'presentSince')::bigint <= (r->>'asOf')::bigint from r_working),
  'working presentSince uses S2 agent_runtime.updated_at bounded by asOf');

-- 3. Priority 1: entitlement none -> refused (with reason and fallback).
select set_config('t615.orig_entitlement',
  pg_get_functiondef('atum.cloud_entitlement(uuid)'::regprocedure), true);
create or replace function atum.cloud_entitlement(p_owner uuid) returns jsonb
language sql security definer set search_path = pg_catalog, pg_temp as $$
  select jsonb_build_object('effective', 'none', 'reason', 'wallet_empty')
$$;
create temporary table r_refused_reason on commit drop as select pg_temp.hermes_status() r;
select is((select r->>'state' from r_refused_reason), 'refused',
  'entitlement effective=none reports refused');
select is((select r->>'reason' from r_refused_reason), 'wallet_empty',
  'entitlement refusal preserves closed reason');
select is((select pg_temp.keys_sorted(r) from r_refused_reason),
  array['agentPrincipal', 'asOf', 'profile', 'reason', 'state'],
  'refused response has exact closed Shell shape');

create or replace function atum.cloud_entitlement(p_owner uuid) returns jsonb
language sql security definer set search_path = pg_catalog, pg_temp as $$
  select jsonb_build_object('effective', 'none')
$$;
select is(pg_temp.hermes_status()->>'reason', 'entitlement_required',
  'entitlement refusal without reason falls back to entitlement_required');
do $$ begin execute current_setting('t615.orig_entitlement'); end $$;

-- 4. Priority 2: preparing placement -> server_down with serverDownSince <= asOf (beats consent_required).
select set_config('t615.preparing_at', (clock_timestamp() - interval '2 minutes')::text, true);
update atum_private.agent_runtime_placements
  set state = 'preparing', created_at = current_setting('t615.preparing_at')::timestamptz
  where agent = current_setting('t615.hermes')::uuid;
create temporary table r_preparing on commit drop as select pg_temp.hermes_status() r;
select is((select r->>'state' from r_preparing), 'server_down',
  'preparing placement reports server_down rather than consent_required');
select is((select pg_temp.keys_sorted(r) from r_preparing),
  array['agentPrincipal', 'asOf', 'profile', 'serverDownSince', 'state'],
  'preparing server_down response has exact closed Shell shape');
select ok((select (r->>'serverDownSince')::bigint = floor(extract(epoch from current_setting('t615.preparing_at')::timestamptz) * 1000)::bigint
    and (r->>'serverDownSince')::bigint <= (r->>'asOf')::bigint from r_preparing),
  'preparing serverDownSince uses placement created_at <= asOf');

update atum_private.agent_runtime_placements set created_at = clock_timestamp() + interval '5 minutes'
  where agent = current_setting('t615.hermes')::uuid;
create temporary table r_preparing_future on commit drop as select pg_temp.hermes_status() r;
select ok((select (r->>'serverDownSince')::bigint <= (r->>'asOf')::bigint from r_preparing_future),
  'future preparing created_at is clamped to <= asOf');

-- 5. Priority 3: unenrolled S2 agent -> refused / consent_required.
update atum_private.agent_runtime_placements set state = 'revoked'
  where agent = current_setting('t615.hermes')::uuid;
create temporary table r_revoked on commit drop as select pg_temp.hermes_status() r;
select is((select r->>'state' from r_revoked), 'refused', 'revoked placement reports refused');
select is((select r->>'reason' from r_revoked), 'consent_required', 'revoked placement reason is consent_required');
select is((select pg_temp.keys_sorted(r) from r_revoked),
  array['agentPrincipal', 'asOf', 'profile', 'reason', 'state'],
  'consent_required refusal has exact closed Shell shape');

delete from atum_private.agent_runtime_placements where agent = current_setting('t615.hermes')::uuid;
select is(pg_temp.hermes_status()->>'reason', 'consent_required', 'missing enrollment reports consent_required');

insert into atum_private.agent_runtime_placements(agent, owner, computer, disclosure_basis, disclosure_version, state)
  values (current_setting('t615.hermes')::uuid, current_setting('t615.owner')::uuid,
    current_setting('t615.computer')::uuid, 'service_policy', 1, 'active');

-- 6. Priority 4: rotated host incarnation, state <> active, desired <> running -> server_down with S2 timestamp.
update atum_private.agent_runtime_hosts set incarnation = current_setting('t615.incarnation_rotated')::uuid
  where computer = current_setting('t615.computer')::uuid;
create temporary table r_rotated on commit drop as select pg_temp.hermes_status() r;
select is((select r->>'state' from r_rotated), 'server_down',
  'rotated host incarnation reports server_down');
select is((select (r->>'serverDownSince')::bigint from r_rotated),
  floor(extract(epoch from current_setting('t615.s2_updated_at')::timestamptz) * 1000)::bigint,
  'rotated host serverDownSince uses S2 updated_at, not stale Nov-16 cloud_presence');
select ok((select (r->>'serverDownSince')::bigint <= (r->>'asOf')::bigint from r_rotated),
  'rotated host serverDownSince <= asOf');
update atum_private.agent_runtime_hosts set incarnation = current_setting('t615.incarnation')::uuid
  where computer = current_setting('t615.computer')::uuid;

update atum_private.agent_runtime
  set state = 'moving', handover = gen_random_uuid(), target_runtime = 'hermes'
  where agent = current_setting('t615.hermes')::uuid;
select is(pg_temp.hermes_status()->>'state', 'server_down', 'moving state reports server_down');
update atum_private.agent_runtime set state = 'active', handover = null, target_runtime = null
  where agent = current_setting('t615.hermes')::uuid;

update atum_private.agent_runtime set desired = 'stopped' where agent = current_setting('t615.hermes')::uuid;
select is(pg_temp.hermes_status()->>'state', 'server_down', 'stopped desired reports server_down');
update atum_private.agent_runtime set desired = 'draining' where agent = current_setting('t615.hermes')::uuid;
select is(pg_temp.hermes_status()->>'state', 'server_down', 'draining desired reports server_down');
update atum_private.agent_runtime set desired = 'running' where agent = current_setting('t615.hermes')::uuid;

-- 7. Priority 5: host_alerts classification (down codes vs resolved vs non-down noise).
select set_config('t615.alert_since', (clock_timestamp() - interval '3 minutes')::text, true);
insert into atum_private.host_alerts(agent, owner, code, since, resolved)
  values (
    current_setting('t615.hermes')::uuid, current_setting('t615.owner')::uuid,
    'parked_restart_loop', current_setting('t615.alert_since')::timestamptz, false
  );
create temporary table r_alert_down on commit drop as select pg_temp.hermes_status() r;
select is((select r->>'state' from r_alert_down), 'server_down',
  'unresolved parked_restart_loop host alert reports server_down');
select is((select (r->>'serverDownSince')::bigint from r_alert_down),
  floor(extract(epoch from current_setting('t615.alert_since')::timestamptz) * 1000)::bigint,
  'host alert serverDownSince uses earliest unresolved down alert since');
select is((select pg_temp.keys_sorted(r) from r_alert_down),
  array['agentPrincipal', 'asOf', 'profile', 'serverDownSince', 'state'],
  'host alert server_down has exact closed Shell shape');

-- Verify every remaining classified down alert code triggers server_down, and resolving returns working.
update atum_private.host_alerts set resolved = true where agent = current_setting('t615.hermes')::uuid;
select is(pg_temp.hermes_status()->>'state', 'working', 'resolved down alert restores working');

do $$ declare v_code text; v_state text; begin
  foreach v_code in array array[
    'parked_config', 'parked_test_fault', 'runtime_recovery', 'intake_wedged', 'sync_outage',
    'state_db_corrupt', 'deleted_wal_generation'
  ] loop
    insert into atum_private.host_alerts(agent, owner, code, since, resolved)
      values (current_setting('t615.hermes')::uuid, current_setting('t615.owner')::uuid,
        v_code, clock_timestamp() - interval '1 minute', false);
    v_state := pg_temp.hermes_status()->>'state';
    if v_state <> 'server_down' then
      raise exception 'expected server_down for %, got %', v_code, v_state;
    end if;
    update atum_private.host_alerts set resolved = true
      where agent = current_setting('t615.hermes')::uuid and code = v_code;
  end loop;
end $$;
select is(pg_temp.hermes_status()->>'state', 'working',
  'all classified down host_alerts trigger server_down and clear back to working when resolved');

-- Non-down / noise alerts from 0593 and health_sink never report server_down.
insert into atum_private.host_alerts(agent, owner, code, since, resolved)
  select current_setting('t615.hermes')::uuid, current_setting('t615.owner')::uuid,
    code, clock_timestamp() - interval '1 minute', false
  from unnest(array[
    'diagnostics_unavailable', 'credential_expired',
    'supervisor_dependency_unavailable', 'binding_dependency_unavailable',
    'account_preparation_unavailable', 'drive_unavailable', 'owner_backup_failed',
    'disk_pressure', 'restart_loop', 'restore_requires_ask', 'runtime_attention',
    'hermes_settlement_failure_page_required'
  ]) code;
select is(pg_temp.hermes_status()->>'state', 'working',
  'unresolved transient/informational noise alerts leave healthy S2 agent working');

-- Future down alert since is clamped <= asOf.
insert into atum_private.host_alerts(agent, owner, code, since, resolved)
  values (current_setting('t615.hermes')::uuid, current_setting('t615.owner')::uuid,
    'intake_wedged', clock_timestamp() + interval '5 minutes', false);
create temporary table r_future_alert on commit drop as select pg_temp.hermes_status() r;
select ok((select r->>'state' = 'server_down' and (r->>'serverDownSince')::bigint <= (r->>'asOf')::bigint from r_future_alert),
  'future host alert since is clamped to <= asOf');
delete from atum_private.host_alerts where agent = current_setting('t615.hermes')::uuid;

-- 8. Non-Hermes S1 agent delegates to exact legacy cloud_presence behavior.
insert into atum_private.cloud_presence(agent, owner, seen_at, present_since, outcome, reason)
  values (current_setting('t615.s1')::uuid, current_setting('t615.s1_owner')::uuid,
    clock_timestamp() - interval '10 seconds', clock_timestamp() - interval '1 minute', 'granted', null);
select is(pg_temp.s1_status()->>'state', 'working',
  'non-Hermes S1 agent within 150s cloud_presence grace reports working');

update atum_private.cloud_presence set seen_at = clock_timestamp() - interval '151 seconds'
  where agent = current_setting('t615.s1')::uuid;
create temporary table r_s1_down on commit drop as select pg_temp.s1_status() r;
select ok((select r->>'state' = 'server_down' and (r->>'serverDownSince')::bigint <= (r->>'asOf')::bigint from r_s1_down),
  'non-Hermes S1 agent past 150s cloud_presence deadline reports server_down');

-- Explicit controller row in agent_runtime also delegates to S1 legacy path.
insert into atum_private.agent_runtime(agent, owner, runtime, generation, state, desired)
  values (current_setting('t615.s1')::uuid, current_setting('t615.s1_owner')::uuid, 'controller', 0, 'active', 'running');
update atum_private.cloud_presence set seen_at = clock_timestamp() - interval '5 seconds'
  where agent = current_setting('t615.s1')::uuid;
select is(pg_temp.s1_status()->>'state', 'working',
  'agent_runtime row with runtime=controller still delegates to S1 cloud_presence');

-- 9. Input validation and authorization denials.
select throws_ok(
  format('select atum.agent_service_status(null, %L)', current_setting('t615.hermes')),
  'P0001', 'matrix_invalid', 'null owner raises matrix_invalid');
select throws_ok(
  format('select atum.agent_service_status(%L, null)', current_setting('t615.owner')),
  'P0001', 'matrix_invalid', 'null agent raises matrix_invalid');
select throws_ok(
  format('select atum.agent_service_status(%L, %L)', gen_random_uuid(), current_setting('t615.hermes')),
  'P0001', 'matrix_denied', 'unknown owner raises matrix_denied');
select is(
  pg_temp.err_detail(format('select atum.agent_service_status(%L, %L)',
    current_setting('t615.other_owner'), current_setting('t615.hermes'))),
  'P0001:matrix_denied:not_eligible', 'foreign owner raises matrix_denied with detail not_eligible');

do $$ begin
  if exists (select 1 from pg_trigger where tgname = 'cloud_only_answering') then
    alter table atum.matrix_agents disable trigger cloud_only_answering;
  end if;
  if exists (select 1 from pg_trigger where tgname = 'agent_runtime_answering_guard') then
    alter table atum.matrix_agents disable trigger agent_runtime_answering_guard;
  end if;
  update atum.matrix_agents set answering_mode = 'local' where principal = current_setting('t615.hermes')::uuid;
  if exists (select 1 from pg_trigger where tgname = 'agent_runtime_answering_guard') then
    alter table atum.matrix_agents enable trigger agent_runtime_answering_guard;
  end if;
  if exists (select 1 from pg_trigger where tgname = 'cloud_only_answering') then
    alter table atum.matrix_agents enable trigger cloud_only_answering;
  end if;
end $$;
select is(
  pg_temp.err_detail(format('select atum.agent_service_status(%L, %L)',
    current_setting('t615.owner'), current_setting('t615.hermes'))),
  'P0001:matrix_denied:not_eligible', 'local answering_mode on Hermes agent raises matrix_denied with detail not_eligible');

select * from finish();
rollback;
