-- 0615: S2 (runtime = 'hermes') support for atum.agent_service_status(uuid, uuid).
--
-- 0497 updated atum.matrix_execution_status(uuid, uuid) to read S2 runtime tables,
-- but atum.agent_service_status(uuid, uuid) (0219) still read only legacy S1
-- atum_private.cloud_presence, causing every healthy S2 Hermes agent to report
-- state = 'server_down' with a frozen pre-migration S1 timestamp.
--
-- Preserves 0219's exact body as atum_private.hermes_pre_agent_service_status(uuid, uuid)
-- and delegates all non-Hermes agents to it unchanged.
--
-- Rollback: supabase/rollbacks/0615_hermes_agent_service_status.down.sql.
begin;
set local lock_timeout = '5s';

do $$ begin
  if (select md5(prosrc) from pg_proc where oid = 'atum.agent_service_status(uuid,uuid)'::regprocedure)
      is distinct from 'c23a6782abf7c3ee223370658b65fd2c' then
    raise exception '0615 predecessor drift: atum.agent_service_status(uuid,uuid)';
  end if;
end $$;

do $$ declare definition text; moved text; begin
  definition := pg_get_functiondef('atum.agent_service_status(uuid,uuid)'::regprocedure);
  moved := replace(definition,
    'FUNCTION atum.agent_service_status(',
    'FUNCTION atum_private.hermes_pre_agent_service_status(');
  if moved = definition then
    raise exception '0615 predecessor move failed: atum.agent_service_status(uuid,uuid)';
  end if;
  execute moved;
end $$;

revoke all on function atum_private.hermes_pre_agent_service_status(uuid,uuid)
  from public,anon,authenticated,service_role;

create or replace function atum.agent_service_status(p_owner uuid, p_agent uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  a atum.matrix_agents;
  r atum_private.agent_runtime;
  access jsonb;
  v_now timestamptz;
  v_as_of bigint;
  v_preparing_since timestamptz;
  v_alert_since timestamptz;
  v_present_since timestamptz;
  v_down_since timestamptz;
  v_state text;
  v_reason text;
begin
  -- Preserve exact 0219 input validation and owner/agent authorization before runtime branching.
  if p_owner is null or p_agent is null then raise exception 'matrix_invalid'; end if;
  perform 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  select * into a from atum.matrix_agents
    where owner = p_owner and principal = p_agent and app_id is null for share;
  if not found or a.answering_mode <> 'cloud' then
    raise exception 'matrix_denied' using detail = 'not_eligible';
  end if;

  -- Legacy S1 / non-Hermes agents delegate byte-for-byte to 0219's cloud_presence implementation.
  select * into r from atum_private.agent_runtime
    where owner = p_owner and agent = p_agent and runtime = 'hermes';
  if not found then
    return atum_private.hermes_pre_agent_service_status(p_owner, p_agent);
  end if;

  access := atum.cloud_entitlement(p_owner);
  v_now := clock_timestamp();
  v_as_of := floor(extract(epoch from v_now) * 1000)::bigint;

  -- Priority 1: entitlement refusal.
  if access->>'effective' = 'none' then
    v_state := 'refused';
    v_reason := case when coalesce(access->>'reason', '') ~ '^[a-z][a-z0-9_]{0,63}$'
      then access->>'reason' else 'entitlement_required' end;
  else
    -- Priority 2: preparing placement is provisioning, not missing consent (matches 0497).
    select e.created_at into v_preparing_since
      from atum_private.agent_runtime_placements e
      where e.owner = p_owner and e.agent = p_agent and e.computer = r.computer
        and e.state = 'preparing' and e.disclosure_basis = 'service_policy';
    if found then
      v_state := 'server_down';
      v_down_since := coalesce(v_preparing_since, r.updated_at, v_now);
    -- Priority 3: active enrollment required (company-aware helper from 0495).
    elsif not atum_private.agent_runtime_enrolled(p_owner, p_agent) then
      v_state := 'refused';
      v_reason := 'consent_required';
    -- Priority 4: missing/mismatched host incarnation, moving/non-active state, or non-running intent.
    elsif not exists (
      select 1 from atum_private.agent_runtime_hosts h
      where h.computer = r.computer and h.incarnation = r.incarnation
    ) or r.state <> 'active' or r.desired <> 'running' then
      v_state := 'server_down';
      v_down_since := coalesce(r.updated_at, v_now);
    else
      -- Priority 5: unresolved critical/down host_alerts only.
      -- Explicit allowlist cross-checked against 0593_host_alert_noise.sql, health_sink.py,
      -- hermes_provisioner.py, healthcheck.py, and matrix/adapter.py:
      --   DOWN codes (agent container stopped/parked or unable to receive/process messages):
      --     parked_restart_loop    - supervisor stopped & parked container after crash/health limit
      --     parked_config          - supervisor stopped & parked container on fatal config exit 78
      --     parked_test_fault      - supervisor stopped & parked container on fault exit 86
      --     runtime_recovery       - hermes_provisioner.py:590-594 publishes runtime_recovery while an
      --                              exited container is in restart backoff AND when exit 86/137 parks
      --                              into parked_restart_loop; resolved after 60s continuous healthy run
      --     intake_wedged          - Matrix intake journal/gap wedge; cannot read new messages
      --     sync_outage            - Matrix sync lost past reconnect threshold; clears on clean sample
      --     state_db_corrupt       - Hermes SQLite state DB corrupt; cannot process turns
      --     deleted_wal_generation - gateway holding unlinked WAL/SHM inode (process_healthy=false)
      --   NON-DOWN / NOISE codes (excluded so transient/informational alerts do not falsely show server_down):
      --     diagnostics_unavailable           - 0593: unreadable readiness sample, self-heals in ~2 min
      --     credential_expired                - 0593/health_sink: held open 30 min post-recovery by design
      --     supervisor_dependency_unavailable - 0593: transient supervisor poll dependency blip
      --     binding_dependency_unavailable    - 0593: transient binding read blip
      --     account_preparation_unavailable   - 0593: preparation retry (preparing placement caught in P2)
      --     drive_unavailable                 - 0593: Drive mount unavailable; Matrix chat unaffected
      --     owner_backup_failed               - 0593: tier-2 backup retry; runtime unaffected
      --     disk_pressure                     - >=90% storage warning; container still running
      --     restart_loop                      - single conversation paused by restart_loop_guard
      --     restore_requires_ask              - post-restore ask notice; container running
      --     runtime_attention                 - generic non-fatal attention item
      --     hermes_*_page_required / hermes_provision_failure / operator-only inventory & drain alerts
      select min(ha.since) into v_alert_since
        from atum_private.host_alerts ha
        where ha.agent = p_agent and ha.owner = p_owner and not ha.resolved
          and ha.code in (
            'parked_restart_loop',
            'parked_config',
            'parked_test_fault',
            'runtime_recovery',
            'intake_wedged',
            'sync_outage',
            'state_db_corrupt',
            'deleted_wal_generation'
          );
      if v_alert_since is not null then
        v_state := 'server_down';
        v_down_since := v_alert_since;
      else
        -- Priority 6: healthy active S2 Hermes agent.
        v_state := 'working';
        v_present_since := coalesce(r.updated_at, v_now);
      end if;
    end if;
  end if;

  return jsonb_strip_nulls(jsonb_build_object(
    'profile', 'atum.agent-service-status/1',
    'agentPrincipal', p_agent,
    'state', v_state,
    'asOf', v_as_of,
    'presentSince', case when v_present_since is not null
      then greatest(0::bigint, least(v_as_of, floor(extract(epoch from v_present_since) * 1000)::bigint)) end,
    'serverDownSince', case when v_state = 'server_down'
      then greatest(0::bigint, least(v_as_of, floor(extract(epoch from coalesce(v_down_since, v_now)) * 1000)::bigint)) end,
    'reason', case when v_state = 'refused' then v_reason end
  ));
end $$;

revoke all on function atum.agent_service_status(uuid,uuid) from public,anon,authenticated;
grant execute on function atum.agent_service_status(uuid,uuid) to service_role;

commit;
