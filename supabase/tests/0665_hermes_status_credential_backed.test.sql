-- 0665: Credential-backed liveness gate for S2 Hermes agent_service_status and matrix_execution_status.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select no_plan();

create function pg_temp.keys_sorted(p_obj jsonb) returns text[] language sql as $$
  select coalesce(array_agg(k order by k collate "C"), array[]::text[])
  from jsonb_object_keys(p_obj) k
$$;

-- 1. Catalog, ACL, SECURITY DEFINER, search_path, RLS, and predecessor preservation.
select ok(
  has_function_privilege('service_role', 'atum.agent_service_status(uuid,uuid)', 'EXECUTE')
  and not has_function_privilege('public', 'atum.agent_service_status(uuid,uuid)', 'EXECUTE')
  and not has_function_privilege('anon', 'atum.agent_service_status(uuid,uuid)', 'EXECUTE')
  and not has_function_privilege('authenticated', 'atum.agent_service_status(uuid,uuid)', 'EXECUTE'),
  'atum.agent_service_status remains executable by service_role only');

select ok(
  has_function_privilege('service_role', 'atum.matrix_execution_status(uuid,uuid)', 'EXECUTE')
  and not has_function_privilege('public', 'atum.matrix_execution_status(uuid,uuid)', 'EXECUTE')
  and not has_function_privilege('anon', 'atum.matrix_execution_status(uuid,uuid)', 'EXECUTE')
  and not has_function_privilege('authenticated', 'atum.matrix_execution_status(uuid,uuid)', 'EXECUTE'),
  'atum.matrix_execution_status remains executable by service_role only');

select ok(
  (select prosecdef and proconfig = array['search_path=pg_catalog, pg_temp']
     from pg_proc where oid = 'atum.agent_service_status(uuid,uuid)'::regprocedure),
  'atum.agent_service_status preserves SECURITY DEFINER and search_path=pg_catalog, pg_temp');

select ok(
  (select prosecdef and proconfig = array['search_path=pg_catalog, pg_temp']
     from pg_proc where oid = 'atum.matrix_execution_status(uuid,uuid)'::regprocedure),
  'atum.matrix_execution_status preserves SECURITY DEFINER and search_path=pg_catalog, pg_temp');

select ok(
  not has_function_privilege('public', 'atum_private.hermes_pre_agent_service_status(uuid,uuid)', 'EXECUTE')
  and not has_function_privilege('anon', 'atum_private.hermes_pre_agent_service_status(uuid,uuid)', 'EXECUTE')
  and not has_function_privilege('authenticated', 'atum_private.hermes_pre_agent_service_status(uuid,uuid)', 'EXECUTE')
  and not has_function_privilege('service_role', 'atum_private.hermes_pre_agent_service_status(uuid,uuid)', 'EXECUTE')
  and not has_function_privilege('public', 'atum_private.hermes_pre_execution_status(uuid,uuid)', 'EXECUTE')
  and not has_function_privilege('anon', 'atum_private.hermes_pre_execution_status(uuid,uuid)', 'EXECUTE')
  and not has_function_privilege('authenticated', 'atum_private.hermes_pre_execution_status(uuid,uuid)', 'EXECUTE')
  and not has_function_privilege('service_role', 'atum_private.hermes_pre_execution_status(uuid,uuid)', 'EXECUTE'),
  'private hermes_pre_* helpers stay revoked from public, anon, authenticated, and service_role');

select is(
  (select md5(prosrc) from pg_proc where oid = 'atum_private.hermes_pre_agent_service_status(uuid,uuid)'::regprocedure),
  'c23a6782abf7c3ee223370658b65fd2c',
  'legacy 0219 agent_service_status helper body preserved byte for byte');

select is(
  (select md5(prosrc) from pg_proc where oid = 'atum_private.hermes_pre_execution_status(uuid,uuid)'::regprocedure),
  '86e2d36355366eae62b13d686307148e',
  'legacy 0235 matrix_execution_status helper body preserved byte for byte');

select ok(
  (select relrowsecurity from pg_class where oid = 'atum_private.agent_runtime_credentials'::regclass)
  and not has_table_privilege('public', 'atum_private.agent_runtime_credentials', 'SELECT')
  and not has_table_privilege('anon', 'atum_private.agent_runtime_credentials', 'SELECT')
  and not has_table_privilege('authenticated', 'atum_private.agent_runtime_credentials', 'SELECT')
  and not has_table_privilege('service_role', 'atum_private.agent_runtime_credentials', 'SELECT'),
  'atum_private.agent_runtime_credentials retains RLS and zero client/service_role grants');

-- Fixture: one S2 Hermes owner/agent and one non-Hermes S1 owner/agent.
select set_config('t665.owner',
  atum.matrix_resolve_principal('https://status-665.test/', 'OWNER665')->>'principal', true);
select set_config('t665.s1_owner',
  atum.matrix_resolve_principal('https://status-665.test/', 'S1OWNER665')->>'principal', true);
select set_config('t665.hermes',
  atum.matrix_assign_agent(current_setting('t665.owner')::uuid,
    'https://status-665.test/', 'hermes-665', '@hermes665:status-665.test')::text, true);
select set_config('t665.s1',
  atum.matrix_assign_agent(current_setting('t665.s1_owner')::uuid,
    'https://status-665.test/', 's1-665', '@s1665:status-665.test')::text, true);
select set_config('t665.computer', '66500000-0000-4000-8000-000000000001', true);
select set_config('t665.other_computer', '66500000-0000-4000-8000-000000000009', true);
select set_config('t665.incarnation', '66500000-0000-4000-8000-000000000002', true);
select set_config('t665.other_incarnation', '66500000-0000-4000-8000-000000000003', true);

update atum.matrix_agents set answering_mode = 'cloud'
  where principal in (current_setting('t665.hermes')::uuid, current_setting('t665.s1')::uuid);

insert into atum_private.agent_runtime_hosts(computer, incarnation, digest)
  values (current_setting('t665.computer')::uuid, current_setting('t665.incarnation')::uuid, repeat('a', 64));
insert into atum_private.agent_runtime_placement_hosts(computer, capacity, enabled, image, home_root, credential_binding)
  values (current_setting('t665.computer')::uuid, 4, true, 'image:665', '/owners', 'binding:665');

select set_config('t665.seven_days_ago', (clock_timestamp() - interval '7 days')::text, true);
insert into atum_private.agent_runtime(agent, owner, runtime, generation, state, desired, computer, incarnation, ratelimit_override_receipt, updated_at)
  values (
    current_setting('t665.hermes')::uuid,
    current_setting('t665.owner')::uuid,
    'hermes', 86, 'active', 'running',
    current_setting('t665.computer')::uuid,
    current_setting('t665.incarnation')::uuid,
    jsonb_build_object(
      'matrix_user', '@hermes665:status-665.test',
      'override', '{"messages_per_second":0,"burst_count":0}'::jsonb,
      'cleanup', 'complete'
    ),
    current_setting('t665.seven_days_ago')::timestamptz
  );
insert into atum_private.agent_runtime_placements(agent, owner, computer, disclosure_basis, disclosure_version, state, created_at)
  values (
    current_setting('t665.hermes')::uuid,
    current_setting('t665.owner')::uuid,
    current_setting('t665.computer')::uuid,
    'service_policy', 1, 'active',
    clock_timestamp() - interval '7 days'
  );

create function pg_temp.svc() returns jsonb language sql as $$
  select atum.agent_service_status(current_setting('t665.owner')::uuid, current_setting('t665.hermes')::uuid)
$$;
create function pg_temp.exec() returns jsonb language sql as $$
  select atum.matrix_execution_status(current_setting('t665.owner')::uuid, current_setting('t665.hermes')::uuid)
$$;

-- 2. Reproducing 398f8d56: active/running Hermes agent past 90s grace (7 days) with 0 credentials -> server_down & unavailable/offline.
create temporary table r_398_svc on commit drop as select pg_temp.svc() r;
create temporary table r_398_exec on commit drop as select pg_temp.exec() r;
select is((select r->>'state' from r_398_svc), 'server_down',
  'active Hermes agent past 90s grace (7d) with 0 credentials reports server_down');
select is((select pg_temp.keys_sorted(r) from r_398_svc),
  array['agentPrincipal', 'asOf', 'profile', 'serverDownSince', 'state'],
  '0-credential server_down matches exact closed Shell shape');
select ok((select (r->>'serverDownSince')::bigint = floor(extract(epoch from current_setting('t665.seven_days_ago')::timestamptz) * 1000)::bigint
    and (r->>'serverDownSince')::bigint <= (r->>'asOf')::bigint from r_398_svc),
  '0-credential serverDownSince equals r.updated_at bounded by asOf');
select is((select r->>'state' from r_398_exec), 'unavailable',
  'active Hermes agent past 90s grace (7d) with 0 credentials reports execution state=unavailable');
select is((select r->'current' from r_398_exec), 'null'::jsonb,
  '0-credential unavailable execution status has current=null');
select is((select r->'desired' from r_398_exec), 'null'::jsonb,
  '0-credential unavailable execution status has desired=null');
select is((select r->'destinations'->'cloud'->>'state' from r_398_exec), 'offline',
  '0-credential unavailable execution status reports cloud destination offline');
select is((select r->'destinations'->'cloud'->>'reason' from r_398_exec), 'not_present',
  '0-credential unavailable execution status reports cloud reason not_present');

-- Stray host_runtime_leases without a valid credential past 90s grace still fails closed.
insert into atum_private.host_runtime_leases(agent, lease_id, computer, incarnation, generation, expires_at)
  values (current_setting('t665.hermes')::uuid, gen_random_uuid(),
    current_setting('t665.computer')::uuid, current_setting('t665.incarnation')::uuid,
    86, clock_timestamp() + interval '20 seconds');
select is(pg_temp.exec()->>'state', 'unavailable',
  'host_runtime_leases without valid credential past grace cannot report working');
delete from atum_private.host_runtime_leases where agent = current_setting('t665.hermes')::uuid;

-- Exact 91-second boundary past grace with 0 credentials -> server_down & unavailable/offline.
update atum_private.agent_runtime set updated_at = clock_timestamp() - interval '91 seconds'
  where agent = current_setting('t665.hermes')::uuid;
select is(pg_temp.svc()->>'state', 'server_down',
  '0 credentials at 91s (> 90s grace) reports server_down');
select is(pg_temp.exec()->>'state', 'unavailable',
  '0 credentials at 91s (> 90s grace) reports execution unavailable');
select is(pg_temp.exec()->'destinations'->'cloud'->>'state', 'offline',
  '0 credentials at 91s (> 90s grace) reports cloud offline');

-- 3. Startup grace window (<= 90s) with 0 credentials -> still working & ready (no false alarm).
update atum_private.agent_runtime set updated_at = clock_timestamp() - interval '30 seconds'
  where agent = current_setting('t665.hermes')::uuid;
create temporary table r_grace_svc on commit drop as select pg_temp.svc() r;
create temporary table r_grace_exec on commit drop as select pg_temp.exec() r;
select is((select r->>'state' from r_grace_svc), 'working',
  '0 credentials at 30s within 90s startup grace reports working');
select is((select pg_temp.keys_sorted(r) from r_grace_svc),
  array['agentPrincipal', 'asOf', 'presentSince', 'profile', 'state'],
  'startup-grace working response matches exact closed Shell shape');
select is((select r->>'state' from r_grace_exec), 'idle',
  '0 credentials at 30s within 90s startup grace reports execution state=idle');
select is((select r->'destinations'->'cloud'->>'state' from r_grace_exec), 'ready',
  '0 credentials at 30s within 90s startup grace reports cloud state=ready');

update atum_private.agent_runtime set updated_at = clock_timestamp() - interval '89 seconds'
  where agent = current_setting('t665.hermes')::uuid;
select is(pg_temp.svc()->>'state', 'working',
  '0 credentials at 89s (<= 90s grace boundary) still reports working');
select is(pg_temp.exec()->'destinations'->'cloud'->>'state', 'ready',
  '0 credentials at 89s (<= 90s grace boundary) still reports cloud ready');

-- Active lease inside startup grace still reports working in execution status.
insert into atum_private.host_runtime_leases(agent, lease_id, computer, incarnation, generation, expires_at)
  values (current_setting('t665.hermes')::uuid, gen_random_uuid(),
    current_setting('t665.computer')::uuid, current_setting('t665.incarnation')::uuid,
    86, clock_timestamp() + interval '20 seconds');
select is(pg_temp.exec()->>'state', 'working',
  'active host_runtime_leases inside 90s startup grace reports working');
delete from atum_private.host_runtime_leases where agent = current_setting('t665.hermes')::uuid;

-- 4. Active Hermes agent past grace WITH valid epoch-matched credential -> working & ready (and working with lease).
update atum_private.agent_runtime set updated_at = current_setting('t665.seven_days_ago')::timestamptz
  where agent = current_setting('t665.hermes')::uuid;
insert into atum_private.agent_runtime_credentials(digest, agent, generation, computer, incarnation, audience, expires_at)
  values (
    repeat('1', 64),
    current_setting('t665.hermes')::uuid,
    86,
    current_setting('t665.computer')::uuid,
    current_setting('t665.incarnation')::uuid,
    'owner',
    clock_timestamp() + interval '60 seconds'
  );
create temporary table r_cred_svc on commit drop as select pg_temp.svc() r;
create temporary table r_cred_exec on commit drop as select pg_temp.exec() r;
select is((select r->>'state' from r_cred_svc), 'working',
  'active Hermes agent past grace with valid epoch-matched credential reports working');
select is((select pg_temp.keys_sorted(r) from r_cred_svc),
  array['agentPrincipal', 'asOf', 'presentSince', 'profile', 'state'],
  'credential-backed working response matches exact closed Shell shape');
select is((select r->>'state' from r_cred_exec), 'idle',
  'active Hermes agent past grace with valid credential and no lease reports idle');
select is((select r->'destinations'->'cloud'->>'state' from r_cred_exec), 'ready',
  'active Hermes agent past grace with valid credential reports cloud state=ready');

insert into atum_private.host_runtime_leases(agent, lease_id, computer, incarnation, generation, expires_at)
  values (current_setting('t665.hermes')::uuid, gen_random_uuid(),
    current_setting('t665.computer')::uuid, current_setting('t665.incarnation')::uuid,
    86, clock_timestamp() + interval '20 seconds');
select is(pg_temp.exec()->>'state', 'working',
  'active Hermes agent with valid credential and active lease reports working');
select is(pg_temp.exec()->'destinations'->'cloud'->>'state', 'working',
  'active Hermes agent with valid credential and active lease reports cloud state=working');
delete from atum_private.host_runtime_leases where agent = current_setting('t665.hermes')::uuid;

-- 5. Credential failure modes past grace: stale generation, wrong incarnation, wrong computer, expired, revoked (deleted).
-- 5a. Stale generation
update atum_private.agent_runtime_credentials set generation = 85 where digest = repeat('1', 64);
select is(pg_temp.svc()->>'state', 'server_down',
  'stale-generation credential past grace fails closed to server_down');
select is(pg_temp.exec()->>'state', 'unavailable',
  'stale-generation credential past grace fails closed to execution unavailable');
select is(pg_temp.exec()->'destinations'->'cloud'->>'state', 'offline',
  'stale-generation credential past grace reports cloud offline');
update atum_private.agent_runtime_credentials set generation = 86 where digest = repeat('1', 64);

-- 5b. Wrong incarnation
update atum_private.agent_runtime_credentials set incarnation = current_setting('t665.other_incarnation')::uuid
  where digest = repeat('1', 64);
select is(pg_temp.svc()->>'state', 'server_down',
  'wrong-incarnation credential past grace fails closed to server_down');
select is(pg_temp.exec()->>'state', 'unavailable',
  'wrong-incarnation credential past grace fails closed to execution unavailable');
update atum_private.agent_runtime_credentials set incarnation = current_setting('t665.incarnation')::uuid
  where digest = repeat('1', 64);

-- 5c. Wrong computer
update atum_private.agent_runtime_credentials set computer = current_setting('t665.other_computer')::uuid
  where digest = repeat('1', 64);
select is(pg_temp.svc()->>'state', 'server_down',
  'wrong-computer credential past grace fails closed to server_down');
select is(pg_temp.exec()->>'state', 'unavailable',
  'wrong-computer credential past grace fails closed to execution unavailable');
update atum_private.agent_runtime_credentials set computer = current_setting('t665.computer')::uuid
  where digest = repeat('1', 64);

-- 5d. Expired credential
update atum_private.agent_runtime_credentials set expires_at = clock_timestamp() - interval '1 second'
  where digest = repeat('1', 64);
select is(pg_temp.svc()->>'state', 'server_down',
  'expired epoch-matched credential past grace fails closed to server_down');
select is(pg_temp.exec()->>'state', 'unavailable',
  'expired epoch-matched credential past grace fails closed to execution unavailable');
select is(pg_temp.exec()->'destinations'->'cloud'->>'reason', 'not_present',
  'expired epoch-matched credential reports cloud reason not_present');

-- Restore valid credential, confirm recovery, then revoke via DELETE (canonical 0455/0488/0544/0573 revocation).
update atum_private.agent_runtime_credentials set expires_at = clock_timestamp() + interval '60 seconds'
  where digest = repeat('1', 64);
select is(pg_temp.svc()->>'state', 'working', 'restored valid credential returns working');
select is(pg_temp.exec()->'destinations'->'cloud'->>'state', 'ready', 'restored valid credential returns cloud ready');

-- 5e. Revoked credential (DELETE)
delete from atum_private.agent_runtime_credentials where agent = current_setting('t665.hermes')::uuid;
select is(pg_temp.svc()->>'state', 'server_down',
  'revoked (deleted) credential past grace immediately fails closed to server_down');
select is(pg_temp.exec()->>'state', 'unavailable',
  'revoked (deleted) credential past grace immediately fails closed to execution unavailable');
select is(pg_temp.exec()->'destinations'->'cloud'->>'state', 'offline',
  'revoked (deleted) credential reports cloud offline');

-- Re-insert valid credential for alert and state-precedence tests.
insert into atum_private.agent_runtime_credentials(digest, agent, generation, computer, incarnation, audience, expires_at)
  values (
    repeat('2', 64),
    current_setting('t665.hermes')::uuid,
    86,
    current_setting('t665.computer')::uuid,
    current_setting('t665.incarnation')::uuid,
    'owner',
    clock_timestamp() + interval '60 seconds'
  );

-- 6. Critical host_alerts precedence over valid credential (and over startup grace) vs noise alerts.
select set_config('t665.alert_since', (clock_timestamp() - interval '2 minutes')::text, true);
insert into atum_private.host_alerts(agent, owner, code, since, resolved)
  values (current_setting('t665.hermes')::uuid, current_setting('t665.owner')::uuid,
    'parked_restart_loop', current_setting('t665.alert_since')::timestamptz, false);
create temporary table r_alert_svc on commit drop as select pg_temp.svc() r;
select is((select r->>'state' from r_alert_svc), 'server_down',
  'unresolved critical host alert overrides valid credential in agent_service_status');
select is((select (r->>'serverDownSince')::bigint from r_alert_svc),
  floor(extract(epoch from current_setting('t665.alert_since')::timestamptz) * 1000)::bigint,
  'critical host alert preserves alert since timestamp as serverDownSince');
select is(pg_temp.exec()->>'state', 'unavailable',
  'unresolved critical host alert overrides valid credential in matrix_execution_status');
select is(pg_temp.exec()->'destinations'->'cloud'->>'state', 'offline',
  'unresolved critical host alert reports cloud offline in matrix_execution_status');
select is(pg_temp.exec()->'destinations'->'cloud'->>'reason', 'not_present',
  'unresolved critical host alert reports cloud reason not_present');

-- Resolving critical alert restores working & ready.
update atum_private.host_alerts set resolved = true where agent = current_setting('t665.hermes')::uuid;
select is(pg_temp.svc()->>'state', 'working', 'resolved critical alert restores working');
select is(pg_temp.exec()->'destinations'->'cloud'->>'state', 'ready', 'resolved critical alert restores cloud ready');

-- Verify all remaining classified critical host_alerts fail closed in both RPCs even with valid credential.
do $$ declare v_code text; v_svc text; v_exec text; begin
  foreach v_code in array array[
    'parked_config', 'parked_test_fault', 'runtime_recovery', 'intake_wedged',
    'sync_outage', 'state_db_corrupt', 'deleted_wal_generation'
  ] loop
    insert into atum_private.host_alerts(agent, owner, code, since, resolved)
      values (current_setting('t665.hermes')::uuid, current_setting('t665.owner')::uuid,
        v_code, clock_timestamp() - interval '1 minute', false);
    v_svc := pg_temp.svc()->>'state';
    v_exec := pg_temp.exec()->>'state';
    if v_svc <> 'server_down' or v_exec <> 'unavailable' then
      raise exception 'expected server_down/unavailable for %, got %/%', v_code, v_svc, v_exec;
    end if;
    update atum_private.host_alerts set resolved = true
      where agent = current_setting('t665.hermes')::uuid and code = v_code;
  end loop;
end $$;
select is(pg_temp.svc()->>'state', 'working',
  'all 8 critical host_alerts trigger server_down/unavailable and recover when resolved');

-- Critical host alert also overrides the 90s startup grace window (even with 0 credentials).
delete from atum_private.agent_runtime_credentials where agent = current_setting('t665.hermes')::uuid;
update atum_private.agent_runtime set updated_at = clock_timestamp() - interval '10 seconds'
  where agent = current_setting('t665.hermes')::uuid;
insert into atum_private.host_alerts(agent, owner, code, since, resolved)
  values (current_setting('t665.hermes')::uuid, current_setting('t665.owner')::uuid,
    'parked_config', clock_timestamp() - interval '5 seconds', false);
select is(pg_temp.svc()->>'state', 'server_down',
  'unresolved critical alert overrides 90s startup grace in agent_service_status');
select is(pg_temp.exec()->>'state', 'unavailable',
  'unresolved critical alert overrides 90s startup grace in matrix_execution_status');
delete from atum_private.host_alerts where agent = current_setting('t665.hermes')::uuid;
update atum_private.agent_runtime set updated_at = current_setting('t665.seven_days_ago')::timestamptz
  where agent = current_setting('t665.hermes')::uuid;
insert into atum_private.agent_runtime_credentials(digest, agent, generation, computer, incarnation, audience, expires_at)
  values (
    repeat('3', 64),
    current_setting('t665.hermes')::uuid,
    86,
    current_setting('t665.computer')::uuid,
    current_setting('t665.incarnation')::uuid,
    'owner',
    clock_timestamp() + interval '60 seconds'
  );

-- Non-down noise alerts never block working/ready when credential is valid.
insert into atum_private.host_alerts(agent, owner, code, since, resolved)
  select current_setting('t665.hermes')::uuid, current_setting('t665.owner')::uuid,
    code, clock_timestamp() - interval '1 minute', false
  from unnest(array[
    'diagnostics_unavailable', 'credential_expired', 'disk_pressure',
    'drive_unavailable', 'owner_backup_failed', 'runtime_attention'
  ]) code;
select is(pg_temp.svc()->>'state', 'working',
  'unresolved noise alerts leave credential-backed agent working');
select is(pg_temp.exec()->'destinations'->'cloud'->>'state', 'ready',
  'unresolved noise alerts leave credential-backed execution status ready');
delete from atum_private.host_alerts where agent = current_setting('t665.hermes')::uuid;

-- 7. Preserved stopped, draining, moving, host-incarnation, revoked-enrollment, and preparing states even with valid credential.
update atum_private.agent_runtime set desired = 'stopped' where agent = current_setting('t665.hermes')::uuid;
select is(pg_temp.svc()->>'state', 'server_down', 'desired=stopped still reports server_down even with valid credential');
select is(pg_temp.exec()->>'state', 'unavailable', 'desired=stopped still reports execution unavailable');
select is(pg_temp.exec()->'destinations'->'cloud'->>'reason', 'locked', 'desired=stopped preserves reason=locked');

update atum_private.agent_runtime set desired = 'draining' where agent = current_setting('t665.hermes')::uuid;
select is(pg_temp.svc()->>'state', 'server_down', 'desired=draining still reports server_down even with valid credential');
select is(pg_temp.exec()->'destinations'->'cloud'->>'reason', 'locked', 'desired=draining preserves reason=locked');

update atum_private.agent_runtime set desired = 'running', state = 'moving', handover = gen_random_uuid(), target_runtime = 'hermes'
  where agent = current_setting('t665.hermes')::uuid;
select is(pg_temp.svc()->>'state', 'server_down', 'state=moving still reports server_down');
select is(pg_temp.exec()->'destinations'->'cloud'->>'reason', 'locked', 'state=moving preserves reason=locked');
update atum_private.agent_runtime set state = 'active', handover = null, target_runtime = null
  where agent = current_setting('t665.hermes')::uuid;

update atum_private.agent_runtime_hosts set incarnation = current_setting('t665.other_incarnation')::uuid
  where computer = current_setting('t665.computer')::uuid;
select is(pg_temp.svc()->>'state', 'server_down', 'rotated host incarnation still reports server_down');
select is(pg_temp.exec()->'destinations'->'cloud'->>'reason', 'stale', 'rotated host incarnation preserves reason=stale');
update atum_private.agent_runtime_hosts set incarnation = current_setting('t665.incarnation')::uuid
  where computer = current_setting('t665.computer')::uuid;

update atum_private.agent_runtime_placements set state = 'revoked'
  where agent = current_setting('t665.hermes')::uuid;
select is(pg_temp.svc()->>'state', 'refused', 'revoked enrollment still reports refused');
select is(pg_temp.svc()->>'reason', 'consent_required', 'revoked enrollment preserves reason=consent_required');
select is(pg_temp.exec()->'destinations'->'cloud'->>'reason', 'consent_required',
  'revoked enrollment preserves execution reason=consent_required');

update atum_private.agent_runtime_placements set state = 'preparing'
  where agent = current_setting('t665.hermes')::uuid;
select is(pg_temp.svc()->>'state', 'server_down', 'preparing placement still reports server_down');
select is(pg_temp.exec()->'destinations'->'cloud'->>'reason', 'not_present',
  'preparing placement preserves execution reason=not_present');

-- 8. A slow signup gets the full grace period when it actually starts.
delete from atum_private.agent_runtime_credentials where agent = current_setting('t665.hermes')::uuid;
update atum_private.agent_runtime set desired = 'stopped', updated_at = current_setting('t665.seven_days_ago')::timestamptz
  where agent = current_setting('t665.hermes')::uuid;
insert into atum_private.hermes_usage_keys(key_hash, payer, agent, audience_type, audience_scope_id, state, sealed_key)
  select repeat('6', 64), owner, agent, 'owner', owner, '{"final":false,"desired_rev":0}',
    'v1.AAAAAAAAAAAAAAAA.BBBBBBBBBBBBBBBBBBBBBB.CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC'
  from atum_private.agent_runtime where agent = current_setting('t665.hermes')::uuid;
create function pg_temp.finish_signup() returns text language plpgsql as $$
declare
  o uuid := current_setting('t665.owner')::uuid;
  a uuid := current_setting('t665.hermes')::uuid;
  claim_id uuid := gen_random_uuid();
begin
  perform atum.agent_runtime_signup_claim(o, a, claim_id);
  perform atum.agent_runtime_signup_store(o, a, claim_id, '!room:status-665.test',
    'Sess665', 'v1.aaa.bbb.ccc', clock_timestamp() + interval '1 hour');
  return atum.agent_runtime_signup_finish(o, a, claim_id)->>'state';
end $$;
select is(pg_temp.finish_signup(), 'cloud', 'delayed signup activates the binding');
select is(pg_temp.svc()->>'state', 'working', 'grace starts when signup changes stopped to running');
select is(pg_temp.exec()->>'state', 'idle', 'delayed signup starts ready before host credential issuance');
update atum_private.agent_runtime set updated_at = current_setting('t665.seven_days_ago')::timestamptz
  where agent = current_setting('t665.hermes')::uuid;
-- 0494 short-circuits a fresh session. Exercise a real near-expiry refresh.
update atum_private.agent_runtime_placements set session_expires_at = clock_timestamp() + interval '1 minute'
  where agent = current_setting('t665.hermes')::uuid;
select is(pg_temp.finish_signup(), 'cloud', 'already-running signup can refresh its session');
select is(pg_temp.svc()->>'state', 'server_down', 'signup replay cannot refresh an expired grace period');
select is(pg_temp.exec()->>'state', 'unavailable', 'signup replay cannot restore readiness');

-- 9. Non-Hermes S1 / controller runtime delegates unchanged (0 agent_runtime_credentials rows).
insert into atum_private.cloud_presence(agent, owner, seen_at, present_since, outcome, reason)
  values (current_setting('t665.s1')::uuid, current_setting('t665.s1_owner')::uuid,
    clock_timestamp() - interval '10 seconds', clock_timestamp() - interval '5 minutes', 'granted', null);
select is(
  atum.agent_service_status(current_setting('t665.s1_owner')::uuid, current_setting('t665.s1')::uuid)->>'state',
  'working',
  'non-Hermes S1 agent without agent_runtime_credentials still reports working via legacy cloud_presence');

insert into atum_private.agent_runtime(agent, owner, runtime, generation, state, desired, updated_at)
  values (current_setting('t665.s1')::uuid, current_setting('t665.s1_owner')::uuid,
    'controller', 0, 'active', 'running', clock_timestamp() - interval '7 days');
select is(
  atum.agent_service_status(current_setting('t665.s1_owner')::uuid, current_setting('t665.s1')::uuid)->>'state',
  'working',
  'explicit runtime=controller past 90s with 0 credentials still delegates to legacy S1 cloud_presence');
select is(
  atum.matrix_execution_status(current_setting('t665.s1_owner')::uuid, current_setting('t665.s1')::uuid)-'asOf'-'destinations',
  atum_private.hermes_pre_execution_status(current_setting('t665.s1_owner')::uuid, current_setting('t665.s1')::uuid)-'asOf'-'destinations',
  'non-Hermes runtime=controller delegates matrix_execution_status unchanged');

select * from finish();
rollback;
