-- 0666: State-backed host-alert gating, truthful placement host lookup, burst coalescing,
-- and bounded orphan hygiene for healthy Hermes S2 agents.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select no_plan();

create function pg_temp.keys_sorted(p_obj jsonb) returns text[] language sql as $$
  select coalesce(array_agg(k order by k collate "C"), array[]::text[])
  from jsonb_object_keys(p_obj) k
$$;

create function pg_temp.pending_rows() returns table(item jsonb) language plpgsql as $$
declare
  v_switched boolean := false;
begin
  -- Supabase CI connects as non-superuser `postgres` without SET privilege on `ledger_monitor`
  -- (PG16+ splits ADMIN/SET; see 0236_cloud_health.test.sql). Switch when permitted; explicit
  -- has_function_privilege checks above enforce ledger_monitor-only EXECUTE on all environments.
  begin
    perform set_config('role', 'ledger_monitor', true);
    v_switched := true;
  exception when insufficient_privilege then
    v_switched := false;
  end;
  return query select atum.host_alert_monitor_pending_grouped();
  if v_switched then
    reset role;
  end if;
exception when others then
  if v_switched then
    reset role;
  end if;
  raise;
end $$;

create function pg_temp.sent_grouped(p_code text, p_occurrences jsonb) returns void language plpgsql as $$
declare
  v_switched boolean := false;
begin
  begin
    perform set_config('role', 'ledger_monitor', true);
    v_switched := true;
  exception when insufficient_privilege then
    v_switched := false;
  end;
  perform atum.host_alert_monitor_sent_grouped(p_code, p_occurrences);
  if v_switched then
    reset role;
  end if;
exception when others then
  if v_switched then
    reset role;
  end if;
  raise;
end $$;

create function pg_temp.reset_alert_state() returns void language sql as $$
  delete from atum_private.host_alert_deliveries;
  delete from atum_private.host_alerts;
  update atum_private.host_alert_monitor_config
     set window_seconds = 900,
         batch_size = 3,
         grace_seconds = 900,
         quiet_until = null;
$$;

-- 1. ACLs, SECURITY DEFINER, search_path, RLS, index, and cron registration.
select ok(
  has_function_privilege('ledger_monitor', 'atum.host_alert_monitor_pending_grouped()', 'EXECUTE')
  and not has_function_privilege('public', 'atum.host_alert_monitor_pending_grouped()', 'EXECUTE')
  and not has_function_privilege('anon', 'atum.host_alert_monitor_pending_grouped()', 'EXECUTE')
  and not has_function_privilege('authenticated', 'atum.host_alert_monitor_pending_grouped()', 'EXECUTE')
  and not has_function_privilege('service_role', 'atum.host_alert_monitor_pending_grouped()', 'EXECUTE')
  and not has_function_privilege('ledger_service', 'atum.host_alert_monitor_pending_grouped()', 'EXECUTE')
  and not has_function_privilege('atum_drive_ingress', 'atum.host_alert_monitor_pending_grouped()', 'EXECUTE'),
  'atum.host_alert_monitor_pending_grouped remains executable by ledger_monitor only');

select ok(
  (select prosecdef and proconfig = array['search_path=pg_catalog, pg_temp']
     from pg_proc where oid = 'atum.host_alert_monitor_pending_grouped()'::regprocedure),
  'atum.host_alert_monitor_pending_grouped preserves SECURITY DEFINER and search_path=pg_catalog, pg_temp');

select ok(
  not has_function_privilege('public', 'atum_private.host_alert_agent_service_state(uuid,uuid)', 'EXECUTE')
  and not has_function_privilege('anon', 'atum_private.host_alert_agent_service_state(uuid,uuid)', 'EXECUTE')
  and not has_function_privilege('authenticated', 'atum_private.host_alert_agent_service_state(uuid,uuid)', 'EXECUTE')
  and not has_function_privilege('service_role', 'atum_private.host_alert_agent_service_state(uuid,uuid)', 'EXECUTE')
  and not has_function_privilege('ledger_monitor', 'atum_private.host_alert_agent_service_state(uuid,uuid)', 'EXECUTE')
  and not has_function_privilege('ledger_service', 'atum_private.host_alert_agent_service_state(uuid,uuid)', 'EXECUTE')
  and not has_function_privilege('atum_drive_ingress', 'atum_private.host_alert_agent_service_state(uuid,uuid)', 'EXECUTE'),
  'atum_private.host_alert_agent_service_state is revoked from all non-owner roles');

select ok(
  not has_function_privilege('public', 'atum_private.host_alert_resolve_working_orphans(interval,integer)', 'EXECUTE')
  and not has_function_privilege('anon', 'atum_private.host_alert_resolve_working_orphans(interval,integer)', 'EXECUTE')
  and not has_function_privilege('authenticated', 'atum_private.host_alert_resolve_working_orphans(interval,integer)', 'EXECUTE')
  and not has_function_privilege('service_role', 'atum_private.host_alert_resolve_working_orphans(interval,integer)', 'EXECUTE')
  and not has_function_privilege('ledger_monitor', 'atum_private.host_alert_resolve_working_orphans(interval,integer)', 'EXECUTE')
  and not has_function_privilege('ledger_service', 'atum_private.host_alert_resolve_working_orphans(interval,integer)', 'EXECUTE')
  and not has_function_privilege('atum_drive_ingress', 'atum_private.host_alert_resolve_working_orphans(interval,integer)', 'EXECUTE'),
  'atum_private.host_alert_resolve_working_orphans is revoked from all non-owner roles');

select ok(
  (select prosecdef and proconfig = array['search_path=pg_catalog, pg_temp']
     from pg_proc where oid = 'atum_private.host_alert_agent_service_state(uuid,uuid)'::regprocedure)
  and (select prosecdef and proconfig = array['search_path=pg_catalog, pg_temp']
     from pg_proc where oid = 'atum_private.host_alert_resolve_working_orphans(interval,integer)'::regprocedure),
  'private 0666 helpers use SECURITY DEFINER and search_path=pg_catalog, pg_temp');

select ok(
  (select relrowsecurity from pg_class where oid = 'atum_private.host_alert_code_policy'::regclass)
  and not has_table_privilege('public', 'atum_private.host_alert_code_policy', 'SELECT')
  and not has_table_privilege('anon', 'atum_private.host_alert_code_policy', 'SELECT')
  and not has_table_privilege('authenticated', 'atum_private.host_alert_code_policy', 'SELECT')
  and not has_table_privilege('service_role', 'atum_private.host_alert_code_policy', 'SELECT')
  and not has_table_privilege('ledger_monitor', 'atum_private.host_alert_code_policy', 'SELECT'),
  'atum_private.host_alert_code_policy retains RLS and zero client/service_role/ledger_monitor grants');

select ok(
  to_regclass('atum_private.host_alerts_unresolved_code_since_idx') is not null,
  'partial unresolved host_alerts index exists');

-- A SQL CASE would still parse cron.job on installations without the scheduler.
select to_regclass('cron.job') is not null and to_regprocedure('cron.schedule(text,text,text)') is not null as has_cron \gset
\if :has_cron
select ok(
  exists (
    select 1 from cron.job
     where jobname = 'atum-host-alert-working-orphans'
       and schedule = '17 4 * * *'
       and command = 'select atum_private.host_alert_resolve_working_orphans()'
  ),
  'nightly working-orphan hygiene cron job is scheduled when cron.job exists');
\else
select skip('pg_cron is absent', 1);
\endif

-- 2. Policy state for credential_expired and liveness vs billing/infra codes.
select is(
  (select notify from atum_private.host_alert_code_policy where code = 'credential_expired'),
  false,
  'credential_expired policy has notify = false');

select is(
  (select suppress_when_working from atum_private.host_alert_code_policy where code = 'credential_expired'),
  true,
  'credential_expired policy has suppress_when_working = true');

select is(
  (select reason from atum_private.host_alert_code_policy where code = 'credential_expired'),
  'host recycles runtime routinely and holds episode 30m post-recovery; lasting failure surfaces via server_down',
  'credential_expired policy records exact reason');

select ok(
  (select bool_and(suppress_when_working)
     from atum_private.host_alert_code_policy
     where code in (
       'credential_expired',
       'runtime_recovery',
       'diagnostics_unavailable',
       'supervisor_dependency_unavailable',
       'binding_dependency_unavailable',
       'account_preparation_unavailable',
       'runtime_fenced',
       'runtime_attention'
     )),
  'runtime liveness/recovery codes are marked suppress_when_working = true');

select ok(
  (select bool_and(not suppress_when_working)
     from atum_private.host_alert_code_policy
     where code in ('owner_backup_failed', 'drive_unavailable', 'sync_outage')),
  'owner_backup_failed, drive_unavailable, and sync_outage stay suppress_when_working = false');

-- Fixture: 5 S2 Hermes agents (owners 1..5), 1 non-Hermes controller agent (owner 6),
-- and 1 S2 Hermes agent with a suspended owner (owner 7, fail-open test).
select set_config('t666.computer_a', '66600000-0000-4000-8000-000000000001', true);
select set_config('t666.computer_b', '66600000-0000-4000-8000-000000000002', true);
select set_config('t666.lease_host', '66600000-0000-4000-8000-000000000009', true);
select set_config('t666.incarnation_a', '66600000-0000-4000-8000-000000000011', true);
select set_config('t666.incarnation_b', '66600000-0000-4000-8000-000000000012', true);

insert into atum_private.agent_runtime_hosts(computer, incarnation, digest) values
  (current_setting('t666.computer_a')::uuid, current_setting('t666.incarnation_a')::uuid, repeat('a', 64)),
  (current_setting('t666.computer_b')::uuid, current_setting('t666.incarnation_b')::uuid, repeat('b', 64));
insert into atum_private.agent_runtime_placement_hosts(computer, capacity, enabled, image, home_root, credential_binding) values
  (current_setting('t666.computer_a')::uuid, 8, true, 'image:666', '/owners', 'binding:666a'),
  (current_setting('t666.computer_b')::uuid, 8, true, 'image:666', '/owners', 'binding:666b');

do $$
declare
  i integer;
  v_owner uuid;
  v_agent uuid;
  v_comp uuid;
  v_inc uuid;
begin
  for i in 1..5 loop
    v_owner := (atum.matrix_resolve_principal('https://alerts-666.test/', 'OWNER666_' || i)->>'principal')::uuid;
    v_agent := atum.matrix_assign_agent(v_owner, 'https://alerts-666.test/', 'hermes-666-' || i, '@h666_' || i || ':alerts-666.test');
    update atum.matrix_agents set answering_mode = 'cloud' where principal = v_agent;
    v_comp := case when i <= 3 then current_setting('t666.computer_a')::uuid else current_setting('t666.computer_b')::uuid end;
    v_inc := case when i <= 3 then current_setting('t666.incarnation_a')::uuid else current_setting('t666.incarnation_b')::uuid end;
    insert into atum_private.agent_runtime(agent, owner, runtime, generation, state, desired, computer, incarnation, ratelimit_override_receipt, updated_at)
    values (
      v_agent, v_owner, 'hermes', 1, 'active', 'running', v_comp, v_inc,
      jsonb_build_object('matrix_user', '@h666_' || i || ':alerts-666.test', 'override', '{"messages_per_second":0,"burst_count":0}'::jsonb, 'cleanup', 'complete'),
      clock_timestamp() - interval '10 minutes'
    );
    insert into atum_private.agent_runtime_placements(agent, owner, computer, disclosure_basis, disclosure_version, state, created_at)
    values (v_agent, v_owner, v_comp, 'service_policy', 1, 'active', clock_timestamp() - interval '15 minutes');
    insert into atum_private.agent_runtime_credentials(digest, agent, generation, computer, incarnation, audience, expires_at)
    values (lpad(i::text, 64, '0'), v_agent, 1, v_comp, v_inc, 'owner', clock_timestamp() + interval '60 seconds');
    perform set_config('t666.owner_' || i, v_owner::text, true);
    perform set_config('t666.agent_' || i, v_agent::text, true);
  end loop;

  -- Owner 6: non-Hermes controller runtime (r.computer is null).
  v_owner := (atum.matrix_resolve_principal('https://alerts-666.test/', 'OWNER666_CTRL')->>'principal')::uuid;
  v_agent := atum.matrix_assign_agent(v_owner, 'https://alerts-666.test/', 'ctrl-666', '@ctrl666:alerts-666.test');
  update atum.matrix_agents set answering_mode = 'cloud' where principal = v_agent;
  insert into atum_private.agent_runtime(agent, owner, runtime, generation, state, desired, computer, updated_at)
  values (v_agent, v_owner, 'controller', 0, 'active', 'running', null, clock_timestamp() - interval '10 minutes');
  perform set_config('t666.owner_ctrl', v_owner::text, true);
  perform set_config('t666.agent_ctrl', v_agent::text, true);

  -- Owner 7: Hermes agent whose owner is suspended (causes agent_service_status to raise matrix_denied).
  v_owner := (atum.matrix_resolve_principal('https://alerts-666.test/', 'OWNER666_SUSP')->>'principal')::uuid;
  v_agent := atum.matrix_assign_agent(v_owner, 'https://alerts-666.test/', 'susp-666', '@susp666:alerts-666.test');
  update atum.matrix_agents set answering_mode = 'cloud' where principal = v_agent;
  insert into atum_private.agent_runtime(agent, owner, runtime, generation, state, desired, computer, incarnation, updated_at)
  values (v_agent, v_owner, 'hermes', 1, 'active', 'running',
          current_setting('t666.computer_a')::uuid, current_setting('t666.incarnation_a')::uuid,
          clock_timestamp() - interval '10 minutes');
  update atum.principals set state = 'suspended' where id = v_owner;
  perform set_config('t666.owner_susp', v_owner::text, true);
  perform set_config('t666.agent_susp', v_agent::text, true);
end $$;

-- Confirm agents 1..5 are currently credential-backed 'working'.
select is(
  atum_private.host_alert_agent_service_state(current_setting('t666.owner_1')::uuid, current_setting('t666.agent_1')::uuid),
  'working',
  'healthy credential-backed Hermes agent reports working');

-- 3. Requirement 1: credential_expired never pages (healthy OR down), rows stay in host_alerts.
select pg_temp.reset_alert_state();
insert into atum_private.host_alerts(agent, owner, code, since, resolved) values
  (current_setting('t666.agent_1')::uuid, current_setting('t666.owner_1')::uuid, 'credential_expired', clock_timestamp() - interval '2 hours', false),
  (current_setting('t666.agent_2')::uuid, current_setting('t666.owner_2')::uuid, 'credential_expired', clock_timestamp() - interval '2 hours', false);
delete from atum_private.agent_runtime_credentials where agent = current_setting('t666.agent_2')::uuid;
select is(
  (select count(*)::integer from pg_temp.pending_rows()),
  0,
  'credential_expired produces zero pages even past 3600s grace on both healthy and down agents');
select is(
  (select count(*)::integer from atum_private.host_alerts where code = 'credential_expired' and not resolved),
  2,
  'credential_expired rows remain stored in host_alerts for audit/diagnostics');
-- Restore agent_2 credential.
insert into atum_private.agent_runtime_credentials(digest, agent, generation, computer, incarnation, audience, expires_at)
values (lpad('2', 64, '0'), current_setting('t666.agent_2')::uuid, 1,
        current_setting('t666.computer_a')::uuid, current_setting('t666.incarnation_a')::uuid,
        'owner', clock_timestamp() + interval '60 seconds');

-- 4. Requirement 2: truthful host from agent_runtime.computer (no lease needed), lease fallback, 'unknown' fallback, exact JSONB contract.
select pg_temp.reset_alert_state();
insert into atum_private.host_alerts(agent, owner, code, since, resolved) values
  (current_setting('t666.agent_1')::uuid, current_setting('t666.owner_1')::uuid, 'parked_restart_loop', clock_timestamp() - interval '20 minutes', false),
  (current_setting('t666.agent_4')::uuid, current_setting('t666.owner_4')::uuid, 'parked_restart_loop', clock_timestamp() - interval '19 minutes', false),
  (current_setting('t666.agent_ctrl')::uuid, current_setting('t666.owner_ctrl')::uuid, 'parked_restart_loop', clock_timestamp() - interval '18 minutes', false);

create temporary table r_hosts on commit drop as select item from pg_temp.pending_rows();
select is((select count(*)::integer from r_hosts), 1, 'parked_restart_loop returns one grouped row');
select is(
  (select pg_temp.keys_sorted(item) from r_hosts),
  array['agent_count', 'agents', 'code', 'occurrences', 'since'],
  'grouped JSONB preserves exact 0593 top-level keys for deployed Lambda');
select is(
  (select pg_temp.keys_sorted(item->'agents'->0) from r_hosts),
  array['agent', 'host', 'since'],
  'agents[] entries preserve exact {agent, host, since} keys');
select is(
  (select pg_temp.keys_sorted(item->'occurrences'->0) from r_hosts),
  array['agent', 'since'],
  'occurrences[] entries preserve exact {agent, since} keys');
select is(
  (select elem->>'host' from r_hosts, jsonb_array_elements(item->'agents') elem where elem->>'agent' = current_setting('t666.agent_1')),
  current_setting('t666.computer_a'),
  'Hermes agent without any host_runtime_leases row resolves host from agent_runtime.computer (computer_a)');
select is(
  (select elem->>'host' from r_hosts, jsonb_array_elements(item->'agents') elem where elem->>'agent' = current_setting('t666.agent_4')),
  current_setting('t666.computer_b'),
  'second Hermes agent resolves host from its own agent_runtime.computer (computer_b)');
select is(
  (select elem->>'host' from r_hosts, jsonb_array_elements(item->'agents') elem where elem->>'agent' = current_setting('t666.agent_ctrl')),
  'unknown',
  'controller agent with null computer and no lease falls back to unknown');

-- Lease fallback when agent_runtime.computer is null.
insert into atum_private.host_runtime_leases(agent, lease_id, computer, incarnation, generation, expires_at)
values (current_setting('t666.agent_ctrl')::uuid, gen_random_uuid(),
        current_setting('t666.lease_host')::uuid, gen_random_uuid(), 0, clock_timestamp() + interval '20 seconds');
select is(
  (select elem->>'host' from pg_temp.pending_rows() p, jsonb_array_elements(p.item->'agents') elem
    where elem->>'agent' = current_setting('t666.agent_ctrl')),
  current_setting('t666.lease_host'),
  'controller agent with null computer falls back to host_runtime_leases.computer when present');
delete from atum_private.host_runtime_leases where agent = current_setting('t666.agent_ctrl')::uuid;

-- 5. Requirement 3: 5-agent incident across 5-minute run boundary coalesces into ONE message.
select pg_temp.reset_alert_state();
-- sync_outage policy grace is 1800s. Agent 1 crossed grace by 2s; agents 2..5 are 1..15s shy of grace.
insert into atum_private.host_alerts(agent, owner, code, since, resolved) values
  (current_setting('t666.agent_1')::uuid, current_setting('t666.owner_1')::uuid, 'sync_outage', clock_timestamp() - interval '1802 seconds', false),
  (current_setting('t666.agent_2')::uuid, current_setting('t666.owner_2')::uuid, 'sync_outage', clock_timestamp() - interval '1799 seconds', false),
  (current_setting('t666.agent_3')::uuid, current_setting('t666.owner_3')::uuid, 'sync_outage', clock_timestamp() - interval '1793 seconds', false),
  (current_setting('t666.agent_4')::uuid, current_setting('t666.owner_4')::uuid, 'sync_outage', clock_timestamp() - interval '1788 seconds', false),
  (current_setting('t666.agent_5')::uuid, current_setting('t666.owner_5')::uuid, 'sync_outage', clock_timestamp() - interval '1785 seconds', false);

create temporary table r_burst on commit drop as select item from pg_temp.pending_rows();
select is((select count(*)::integer from r_burst), 1, '5-agent incident across grace boundary emits one grouped message');
select is((select (item->>'agent_count')::integer from r_burst), 5, 'all 5 agents are coalesced into one group instead of splitting 1+4');
select is((select jsonb_array_length(item->'occurrences') from r_burst), 5, 'all 5 occurrences are attached for ack');
select ok(
  (select not exists (
    select 1 from r_burst, jsonb_array_elements(item->'agents') a where a->>'host' = 'unknown'
  )),
  'all 5 Hermes agents carry real placement host UUIDs (zero host=unknown)');

-- Acknowledge grouped delivery and verify zero follow-up split pages.
select pg_temp.sent_grouped('sync_outage', (select item->'occurrences' from r_burst));
select is((select count(*)::integer from pg_temp.pending_rows()), 0,
  'acking the coalesced group records all 5 agents and leaves zero follow-up split pages');

-- 5b. Burst window is bounded to 15 minutes and does NOT chain through non-due alerts.
select pg_temp.reset_alert_state();
-- sync_outage grace 30m:
--   agent_1: 31m ago (strictly due -> due_seed max_due_since = now - 31m)
--   agent_2: 20m ago (11m after agent_1 -> coalesced, NOT strictly due)
--   agent_3: 15m ago (16m after agent_1, 5m after agent_2 -> OUTSIDE 15m burst of due_seed, must NOT chain!)
insert into atum_private.host_alerts(agent, owner, code, since, resolved) values
  (current_setting('t666.agent_1')::uuid, current_setting('t666.owner_1')::uuid, 'sync_outage', clock_timestamp() - interval '31 minutes', false),
  (current_setting('t666.agent_2')::uuid, current_setting('t666.owner_2')::uuid, 'sync_outage', clock_timestamp() - interval '20 minutes', false),
  (current_setting('t666.agent_3')::uuid, current_setting('t666.owner_3')::uuid, 'sync_outage', clock_timestamp() - interval '15 minutes', false);
select is(
  (select array_agg(e->>'agent' order by e->>'agent')
     from pg_temp.pending_rows() p, jsonb_array_elements(p.item->'agents') e),
  (select array_agg(a order by a)
     from unnest(array[current_setting('t666.agent_1'), current_setting('t666.agent_2')]) a),
  '15-minute burst window coalesces agent_2 (11m after due) but excludes agent_3 (16m after due; no chaining)');

-- 5c. Old undelivered alert (e.g. after quiet window) does NOT drag in an unrelated recent blip.
select pg_temp.reset_alert_state();
insert into atum_private.host_alerts(agent, owner, code, since, resolved) values
  (current_setting('t666.agent_1')::uuid, current_setting('t666.owner_1')::uuid, 'sync_outage', clock_timestamp() - interval '2 hours', false),
  (current_setting('t666.agent_2')::uuid, current_setting('t666.owner_2')::uuid, 'sync_outage', clock_timestamp() - interval '5 minutes', false);
select is(
  (select array_agg(e->>'agent') from pg_temp.pending_rows() p, jsonb_array_elements(p.item->'agents') e),
  array[current_setting('t666.agent_1')],
  '2-hour-old due alert does not prematurely pull in an unrelated 5-minute-old blip');

-- 5d. Burst coalescing respects per-(agent, code) cooldown, resolved rows, and quiet window (including >12h fail-open).
select pg_temp.reset_alert_state();
insert into atum_private.host_alerts(agent, owner, code, since, resolved) values
  (current_setting('t666.agent_1')::uuid, current_setting('t666.owner_1')::uuid, 'sync_outage', clock_timestamp() - interval '1802 seconds', false),
  (current_setting('t666.agent_2')::uuid, current_setting('t666.owner_2')::uuid, 'sync_outage', clock_timestamp() - interval '1795 seconds', false),
  (current_setting('t666.agent_3')::uuid, current_setting('t666.owner_3')::uuid, 'sync_outage', clock_timestamp() - interval '1794 seconds', true),
  -- Prior delivered episode for agent_2 inside window_seconds (900s) puts agent_2 in cooldown.
  (current_setting('t666.agent_2')::uuid, current_setting('t666.owner_2')::uuid, 'sync_outage', clock_timestamp() - interval '3 hours', true);
insert into atum_private.host_alert_deliveries(agent, code, since, sent_at)
select agent, code, since, clock_timestamp() - interval '100 seconds'
  from atum_private.host_alerts
 where agent = current_setting('t666.agent_2')::uuid and resolved;
select is(
  (select array_agg(e->>'agent') from pg_temp.pending_rows() p, jsonb_array_elements(p.item->'agents') e),
  array[current_setting('t666.agent_1')],
  'burst coalescing excludes resolved rows and agents inside per-(agent, code) cooldown');

-- Quiet window holds alerts and >12h fails open.
select ok(atum.host_alert_monitor_quiet(60) is not null, 'quiet window accepts 60m');
select is((select count(*)::integer from pg_temp.pending_rows()), 0, 'active quiet window holds pending alerts');
update atum_private.host_alert_monitor_config set quiet_until = clock_timestamp() + interval '2 days';
select is((select count(*)::integer from pg_temp.pending_rows()), 1, 'quiet_until > 12h ahead fails open');
select is(atum.host_alert_monitor_quiet(0), null, 'quiet(0) clears quiet window');

-- 6. Requirement 4: State-backed suppression for liveness/recovery codes vs ALWAYS-page billing/infra/start-block codes.
select pg_temp.reset_alert_state();
-- 6a. Healthy credential-backed S2 agent suppresses all suppress_when_working=true liveness/recovery codes.
insert into atum_private.host_alerts(agent, owner, code, since, resolved)
select current_setting('t666.agent_1')::uuid, current_setting('t666.owner_1')::uuid,
       code, clock_timestamp() - interval '2 hours', false
from unnest(array[
  'diagnostics_unavailable',
  'supervisor_dependency_unavailable',
  'binding_dependency_unavailable',
  'account_preparation_unavailable',
  'runtime_fenced',
  'runtime_attention'
]) code;
select is((select count(*)::integer from pg_temp.pending_rows()), 0,
  'stale liveness/recovery alerts are suppressed when S2 Hermes agent_service_status is working');

-- 6b. Healthy suppressed agent past grace does NOT open a due_seed to pull in a down agent still inside grace.
delete from atum_private.agent_runtime_credentials where agent = current_setting('t666.agent_2')::uuid;
select is(
  atum_private.host_alert_agent_service_state(current_setting('t666.owner_2')::uuid, current_setting('t666.agent_2')::uuid),
  'server_down',
  'agent_2 without credential past 90s grace reports server_down');
insert into atum_private.host_alerts(agent, owner, code, since, resolved) values
  (current_setting('t666.agent_2')::uuid, current_setting('t666.owner_2')::uuid, 'diagnostics_unavailable', clock_timestamp() - interval '25 minutes', false);
select is((select count(*)::integer from pg_temp.pending_rows()), 0,
  'suppressed healthy agent_1 past grace does not trigger due_seed for down agent_2 still inside 30m grace');

-- 6c. Once down agent_2 crosses 30m grace, down agent_2 + down agent_3 (inside burst) page while healthy agent_1 stays excluded!
delete from atum_private.agent_runtime_credentials where agent = current_setting('t666.agent_3')::uuid;
update atum_private.host_alerts
   set since = clock_timestamp() - interval '35 minutes'
 where agent = current_setting('t666.agent_2')::uuid and code = 'diagnostics_unavailable';
insert into atum_private.host_alerts(agent, owner, code, since, resolved) values
  (current_setting('t666.agent_3')::uuid, current_setting('t666.owner_3')::uuid, 'diagnostics_unavailable', clock_timestamp() - interval '28 minutes', false);
select is(
  (select array_agg(e->>'agent' order by e->>'agent') from pg_temp.pending_rows() p, jsonb_array_elements(p.item->'agents') e),
  (select array_agg(a order by a) from unnest(array[current_setting('t666.agent_2'), current_setting('t666.agent_3')]) a),
  'mixed-health burst pages down agent_2 + down agent_3 together while keeping healthy agent_1 suppressed');

-- Restore agent_2 and agent_3 credentials -> diagnostics_unavailable stops paging again.
insert into atum_private.agent_runtime_credentials(digest, agent, generation, computer, incarnation, audience, expires_at) values
  (lpad('2', 64, '0'), current_setting('t666.agent_2')::uuid, 1,
   current_setting('t666.computer_a')::uuid, current_setting('t666.incarnation_a')::uuid,
   'owner', clock_timestamp() + interval '60 seconds'),
  (lpad('3', 64, '0'), current_setting('t666.agent_3')::uuid, 1,
   current_setting('t666.computer_a')::uuid, current_setting('t666.incarnation_a')::uuid,
   'owner', clock_timestamp() + interval '60 seconds');
select is((select count(*)::integer from pg_temp.pending_rows()), 0,
  'restoring agent_2 and agent_3 credentials suppresses diagnostics_unavailable immediately');

-- 6d. Billing / backup / start-block / operator-only infrastructure / unknown alerts ALWAYS page on healthy agents!
select pg_temp.reset_alert_state();
insert into atum_private.host_alerts(agent, owner, code, since, resolved) values
  (current_setting('t666.agent_1')::uuid, current_setting('t666.owner_1')::uuid, 'owner_backup_failed', clock_timestamp() - interval '7 hours', false),
  (current_setting('t666.agent_1')::uuid, current_setting('t666.owner_1')::uuid, 'runtime_image_required', clock_timestamp() - interval '20 minutes', false),
  (current_setting('t666.agent_1')::uuid, current_setting('t666.owner_1')::uuid, 'payment_authority_closure_unconfirmed', clock_timestamp() - interval '20 minutes', false),
  (current_setting('t666.agent_1')::uuid, current_setting('t666.owner_1')::uuid, 'hermes_chat_key_policy_page_required', clock_timestamp() - interval '20 minutes', false),
  (current_setting('t666.agent_1')::uuid, current_setting('t666.owner_1')::uuid, 'chat_key_policy_drift', clock_timestamp() - interval '20 minutes', false),
  (current_setting('t666.agent_1')::uuid, current_setting('t666.owner_1')::uuid, 'wallet_balance_mismatch', clock_timestamp() - interval '20 minutes', false),
  (current_setting('t666.agent_1')::uuid, current_setting('t666.owner_1')::uuid, 'hermes_settlement_failure_page_required', clock_timestamp() - interval '20 minutes', false),
  (current_setting('t666.agent_1')::uuid, current_setting('t666.owner_1')::uuid, 'drive_unavailable', clock_timestamp() - interval '40 minutes', false),
  (current_setting('t666.agent_1')::uuid, current_setting('t666.owner_1')::uuid, 'disk_pressure', clock_timestamp() - interval '20 minutes', false),
  (current_setting('t666.agent_1')::uuid, current_setting('t666.owner_1')::uuid, 'future_unknown_ops_alert', clock_timestamp() - interval '20 minutes', false);

select is(
  atum_private.host_alert_agent_service_state(current_setting('t666.owner_1')::uuid, current_setting('t666.agent_1')::uuid),
  'working',
  'agent_1 remains working while billing/backup/infra alerts are open');

-- Drain across batch_size=3 runs (respecting 0460's batch_size check between 1 and 3) to confirm every code pages.
create temporary table r_always_page(code text) on commit drop;
do $$
declare
  v_row jsonb;
  v_round integer := 0;
  v_batch integer;
begin
  loop
    v_batch := 0;
    for v_row in select item from pg_temp.pending_rows() loop
      insert into r_always_page(code) values (v_row->>'code');
      perform pg_temp.sent_grouped(v_row->>'code', v_row->'occurrences');
      v_batch := v_batch + 1;
    end loop;
    v_round := v_round + 1;
    exit when v_batch = 0 or v_round > 10;
  end loop;
end $$;

select is(
  (select array_agg(code order by code) from r_always_page),
  array[
    'chat_key_policy_drift',
    'disk_pressure',
    'drive_unavailable',
    'future_unknown_ops_alert',
    'hermes_chat_key_policy_page_required',
    'hermes_settlement_failure_page_required',
    'owner_backup_failed',
    'payment_authority_closure_unconfirmed',
    'runtime_image_required',
    'wallet_balance_mismatch'
  ],
  'all billing, backup, start-block, drive, disk, and unknown alerts page past grace even on a working agent');

-- 6e. Fail-open when agent_service_status raises (suspended owner) or for non-Hermes controller agent.
select pg_temp.reset_alert_state();
select is(
  atum_private.host_alert_agent_service_state(current_setting('t666.owner_susp')::uuid, current_setting('t666.agent_susp')::uuid),
  null,
  'suspended owner catches matrix_denied and returns null (fail-open)');
select is(
  atum_private.host_alert_agent_service_state(current_setting('t666.owner_ctrl')::uuid, current_setting('t666.agent_ctrl')::uuid),
  null,
  'non-Hermes controller runtime returns null (fail-open)');

insert into atum_private.host_alerts(agent, owner, code, since, resolved) values
  (current_setting('t666.agent_susp')::uuid, current_setting('t666.owner_susp')::uuid, 'diagnostics_unavailable', clock_timestamp() - interval '40 minutes', false),
  (current_setting('t666.agent_ctrl')::uuid, current_setting('t666.owner_ctrl')::uuid, 'diagnostics_unavailable', clock_timestamp() - interval '39 minutes', false);
select is(
  (select (item->>'agent_count')::integer from pg_temp.pending_rows() where item->>'code' = 'diagnostics_unavailable'),
  2,
  'ineligible/suspended and non-Hermes agents never crash delivery and fail open');

-- 7. Bounded orphan hygiene (atum_private.host_alert_resolve_working_orphans).
select throws_ok(
  $$select atum_private.host_alert_resolve_working_orphans(interval '30 minutes', 10)$$,
  '22023', 'invalid_request', 'min_age below 1 hour rejected');
select throws_ok(
  $$select atum_private.host_alert_resolve_working_orphans(interval '24 hours', 0)$$,
  '22023', 'invalid_request', 'batch 0 rejected');
select throws_ok(
  $$select atum_private.host_alert_resolve_working_orphans(interval '24 hours', 501)$$,
  '22023', 'invalid_request', 'batch above 500 rejected');

select pg_temp.reset_alert_state();
-- Seed:
--   agent_1 (healthy, live credential):
--     - credential_expired 30h ago -> SHOULD resolve
--     - diagnostics_unavailable 26h ago -> SHOULD resolve
--     - diagnostics_unavailable 12h ago -> TOO YOUNG (must stay open)
--     - owner_backup_failed 48h ago -> INFRA/BACKUP (must stay open!)
--     - payment_authority_closure_unconfirmed 48h ago -> START-BLOCK/INFRA (must stay open!)
--   agent_2 (0 credentials, inside 90s startup grace -> agent_service_status='working' ONLY via grace):
--     - diagnostics_unavailable 30h ago -> NO LIVE CREDENTIAL (must stay open!)
delete from atum_private.agent_runtime_credentials where agent = current_setting('t666.agent_2')::uuid;
update atum_private.agent_runtime set updated_at = clock_timestamp() - interval '20 seconds'
 where agent = current_setting('t666.agent_2')::uuid;
select is(
  atum_private.host_alert_agent_service_state(current_setting('t666.owner_2')::uuid, current_setting('t666.agent_2')::uuid),
  'working',
  'agent_2 with 0 credentials inside 90s startup grace reports working via grace');

insert into atum_private.host_alerts(agent, owner, code, since, resolved) values
  (current_setting('t666.agent_1')::uuid, current_setting('t666.owner_1')::uuid, 'credential_expired', clock_timestamp() - interval '30 hours', false),
  (current_setting('t666.agent_1')::uuid, current_setting('t666.owner_1')::uuid, 'diagnostics_unavailable', clock_timestamp() - interval '26 hours', false),
  (current_setting('t666.agent_1')::uuid, current_setting('t666.owner_1')::uuid, 'diagnostics_unavailable', clock_timestamp() - interval '12 hours', false),
  (current_setting('t666.agent_1')::uuid, current_setting('t666.owner_1')::uuid, 'owner_backup_failed', clock_timestamp() - interval '48 hours', false),
  (current_setting('t666.agent_1')::uuid, current_setting('t666.owner_1')::uuid, 'payment_authority_closure_unconfirmed', clock_timestamp() - interval '48 hours', false),
  (current_setting('t666.agent_2')::uuid, current_setting('t666.owner_2')::uuid, 'diagnostics_unavailable', clock_timestamp() - interval '30 hours', false);

-- Bounded batch = 1 resolves only the oldest qualifying orphan (agent_1 credential_expired).
select is(
  atum_private.host_alert_resolve_working_orphans(interval '24 hours', 1),
  1,
  'batch=1 resolves exactly one qualifying orphan');
select is(
  (select count(*)::integer from atum_private.host_alerts where resolved),
  1,
  'resolved row is kept in host_alerts (never deleted)');

-- Next call resolves the remaining qualifying orphan (agent_1 26h diagnostics_unavailable) and nothing else.
select is(
  atum_private.host_alert_resolve_working_orphans(interval '24 hours', 100),
  1,
  'second call resolves only the second qualifying orphan on credential-backed agent_1');
select is(
  atum_private.host_alert_resolve_working_orphans(interval '24 hours', 100),
  0,
  'third call is a no-op (idempotent)');

select is(
  (select array_agg(code order by code, agent)
     from atum_private.host_alerts
     where not resolved),
  array[
    'diagnostics_unavailable',
    'diagnostics_unavailable',
    'owner_backup_failed',
    'payment_authority_closure_unconfirmed'
  ],
  'orphan hygiene preserves young (<24h), infra/backup/start-block, and grace-only (no-credential) alerts');

select is(
  (select count(*)::integer from atum_private.host_alerts
    where agent = current_setting('t666.agent_2')::uuid and not resolved),
  1,
  'agent_2 inside 90s startup grace without live credential is not auto-resolved');

-- Agent with live credential BUT unresolved critical down alert (parked_restart_loop) is NOT auto-resolved.
insert into atum_private.host_alerts(agent, owner, code, since, resolved) values
  (current_setting('t666.agent_4')::uuid, current_setting('t666.owner_4')::uuid, 'credential_expired', clock_timestamp() - interval '30 hours', false),
  (current_setting('t666.agent_4')::uuid, current_setting('t666.owner_4')::uuid, 'parked_restart_loop', clock_timestamp() - interval '5 minutes', false);
select is(
  atum_private.host_alert_resolve_working_orphans(interval '24 hours', 100),
  0,
  'agent_4 with live credential but open parked_restart_loop is not auto-resolved');

-- Grace can still return working while the only credential is stale or expired.
insert into atum_private.agent_runtime_credentials(digest, agent, generation, computer, incarnation, audience, expires_at)
select lpad('2', 64, '0'), agent, generation + 1, computer, incarnation, audience, clock_timestamp() + interval '60 seconds'
  from atum_private.agent_runtime where agent = current_setting('t666.agent_2')::uuid;
select is(atum_private.host_alert_resolve_working_orphans(), 0,
  'a live credential from a different epoch cannot authorize cleanup during startup grace');
update atum_private.agent_runtime_credentials
   set generation = generation - 1, expires_at = clock_timestamp() - interval '1 second'
 where agent = current_setting('t666.agent_2')::uuid;
select is(atum_private.host_alert_resolve_working_orphans(), 0,
  'an expired matching credential cannot authorize cleanup during startup grace');

select * from finish();
rollback;
