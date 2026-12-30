-- 0665: Credential-backed liveness gate for S2 (runtime = 'hermes') status projections.
--
-- Root cause (2026-12-20, agent 398f8d56):
--   When an S2 Hermes container is stopped/exited and withheld from restart (e.g.
--   pre-C1 image or Payment Authority v1 denial), `agent_runtime` remains
--   `state = 'active', desired = 'running'` with 0 rows in
--   `atum_private.agent_runtime_credentials` and 0 unresolved `host_alerts`.
--   Previously both `atum.agent_service_status` (0615) and
--   `atum.matrix_execution_status` (0497) fell through to `working` / `idle`+`ready`.
--
-- Fix (zero schema changes, zero new enum values, zero Shell TS changes):
--   1. md5-guarded in-place transform of `atum.agent_service_status(uuid, uuid)`
--      (0615 predecessor md5 `84f4defe7669fe28575b2c0e7f1c6a56`):
--      After Priority 5 (unresolved critical `host_alerts`), require an active,
--      unexpired, epoch-matched `(agent, computer, incarnation, generation, audience)`
--      row in `atum_private.agent_runtime_credentials` past a 90-second startup
--      grace window on `r.updated_at`; otherwise return `server_down` with
--      `serverDownSince = coalesce(r.updated_at, v_now)`.
--   2. md5-guarded in-place transform of `atum.matrix_execution_status(uuid, uuid)`
--      (0497 predecessor md5 `61b3f297d298b0c93451b87f573697a3`):
--      After the existing enrollment/host/`state`/`desired` checks, fail closed to
--      `state = 'unavailable'`, `destinations.cloud = {state: 'offline', reason: 'not_present'}`
--      when an unresolved critical `host_alerts` row is open OR when no active,
--      unexpired, epoch-matched `atum_private.agent_runtime_credentials` row exists
--      past the 90-second startup grace window on `r.updated_at`.
--
-- Security & client-trust invariant:
--   - Zero client-facing grants or policies; `atum_private.agent_runtime_credentials`
--     remains private with RLS enabled and no privileges for public/anon/authenticated/service_role.
--   - Both public RPCs preserve `SECURITY DEFINER`, `SET search_path = pg_catalog, pg_temp`,
--     and `service_role`-only EXECUTE ACLs.
--   - All non-`hermes` runtimes continue delegating unchanged to `hermes_pre_*`.

begin;
set local lock_timeout = '5s';

-- 0479 inserts the binding stopped. External preparation can take longer than
-- the whole grace window. Start it at activation, preserving the timestamp
-- on retries for an already running agent so they cannot mask an outage.
do $patch_signup_finish$
declare
  v_rpc constant regprocedure := 'atum.agent_runtime_signup_finish(uuid,uuid,uuid)'::regprocedure;
  v_old constant text := $old$update atum_private.agent_runtime set desired='running' where$old$;
  v_new constant text := $new$update atum_private.agent_runtime set desired='running',
 updated_at=case when desired='running' then updated_at else clock_timestamp() end where$new$;
  v_body text;
begin
  select prosrc into strict v_body from pg_proc where oid = v_rpc;
  if md5(v_body) is distinct from '8d35caf1f22e0353249ddb6524153ba4'
     or cardinality(string_to_array(v_body, v_old)) <> 2 then
    raise exception '0665 predecessor drift: %', v_rpc;
  end if;
  execute replace(pg_get_functiondef(v_rpc), v_old, v_new);
  if (select prosrc from pg_proc where oid = v_rpc) is distinct from replace(v_body, v_old, v_new) then
    raise exception '0665 install verification failed: %', v_rpc;
  end if;
end $patch_signup_finish$;

do $patch_service_status$
declare
  v_body text;
  v_installed text;
  v_expected text;
  v_old constant text := $old$      if v_alert_since is not null then
        v_state := 'server_down';
        v_down_since := v_alert_since;
      else
        -- Priority 6: healthy active S2 Hermes agent.
        v_state := 'working';
        v_present_since := coalesce(r.updated_at, v_now);
      end if;$old$;
  v_new constant text := $new$      if v_alert_since is not null then
        v_state := 'server_down';
        v_down_since := v_alert_since;
      elsif not exists (
        select 1
          from atum_private.agent_runtime_credentials c
          where c.agent = r.agent
            and c.computer = r.computer
            and c.incarnation = r.incarnation
            and c.generation = r.generation
            and c.audience = r.audience
            and c.expires_at > v_now
      ) and r.updated_at < v_now - interval '90 seconds' then
        -- Priority 6: missing, expired, revoked, or stale-epoch runtime credential past 90s startup grace.
        v_state := 'server_down';
        v_down_since := coalesce(r.updated_at, v_now);
      else
        -- Priority 7: healthy active S2 Hermes agent (credential-backed or within 90s startup grace).
        v_state := 'working';
        v_present_since := coalesce(r.updated_at, v_now);
      end if;$new$;
begin
  select prosrc into v_body
    from pg_proc
    where oid = 'atum.agent_service_status(uuid,uuid)'::regprocedure;
  if v_body is null or md5(v_body) is distinct from '84f4defe7669fe28575b2c0e7f1c6a56' then
    raise exception '0665 predecessor drift: atum.agent_service_status(uuid,uuid)';
  end if;
  if (length(v_body) - length(replace(v_body, v_old, ''))) / length(v_old) <> 1 then
    raise exception '0665 anchor drift: atum.agent_service_status(uuid,uuid)';
  end if;

  v_body := replace(v_body, v_old, v_new);
  v_expected := md5(v_body);

  execute format(
    $sql$create or replace function atum.agent_service_status(p_owner uuid, p_agent uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as %L$sql$,
    v_body
  );

  select prosrc into v_installed
    from pg_proc
    where oid = 'atum.agent_service_status(uuid,uuid)'::regprocedure;
  if v_installed is distinct from v_body or md5(v_installed) is distinct from v_expected then
    raise exception '0665 install verification failed: atum.agent_service_status(uuid,uuid)';
  end if;
end $patch_service_status$;

revoke all on function atum.agent_service_status(uuid,uuid) from public,anon,authenticated;
grant execute on function atum.agent_service_status(uuid,uuid) to service_role;

do $patch_execution_status$
declare
  v_body text;
  v_installed text;
  v_expected text;
  v_old constant text := $old$ elsif exists(select 1 from atum_private.host_runtime_leases l where l.agent=r.agent
   and l.computer=r.computer and l.incarnation=r.incarnation and l.generation=r.generation and l.expires_at>v_now) then
  state:='working'; current_destination:='cloud'; desired_destination:='cloud';
  entry:=jsonb_build_object('state','working');
 else
  state:='idle'; desired_destination:='cloud'; entry:=jsonb_build_object('state','ready');
 end if;$old$;
  v_new constant text := $new$ elsif exists(select 1 from atum_private.host_alerts ha
   where ha.agent=p_agent and ha.owner=p_owner and not ha.resolved
     and ha.code in (
       'parked_restart_loop',
       'parked_config',
       'parked_test_fault',
       'runtime_recovery',
       'intake_wedged',
       'sync_outage',
       'state_db_corrupt',
       'deleted_wal_generation'
     )) then
  state:='unavailable'; entry:=jsonb_build_object('state','offline','reason','not_present');
 elsif not exists(select 1 from atum_private.agent_runtime_credentials c
   where c.agent=r.agent and c.computer=r.computer
     and c.incarnation=r.incarnation and c.generation=r.generation
     and c.audience=r.audience and c.expires_at>v_now)
   and r.updated_at < v_now - interval '90 seconds' then
  state:='unavailable'; entry:=jsonb_build_object('state','offline','reason','not_present');
 elsif exists(select 1 from atum_private.host_runtime_leases l where l.agent=r.agent
   and l.computer=r.computer and l.incarnation=r.incarnation and l.generation=r.generation and l.expires_at>v_now) then
  state:='working'; current_destination:='cloud'; desired_destination:='cloud';
  entry:=jsonb_build_object('state','working');
 else
  state:='idle'; desired_destination:='cloud'; entry:=jsonb_build_object('state','ready');
 end if;$new$;
begin
  select prosrc into v_body
    from pg_proc
    where oid = 'atum.matrix_execution_status(uuid,uuid)'::regprocedure;
  if v_body is null or md5(v_body) is distinct from '61b3f297d298b0c93451b87f573697a3' then
    raise exception '0665 predecessor drift: atum.matrix_execution_status(uuid,uuid)';
  end if;
  if (length(v_body) - length(replace(v_body, v_old, ''))) / length(v_old) <> 1 then
    raise exception '0665 anchor drift: atum.matrix_execution_status(uuid,uuid)';
  end if;

  v_body := replace(v_body, v_old, v_new);
  v_expected := md5(v_body);

  execute format(
    $sql$create or replace function atum.matrix_execution_status(p_owner uuid,p_agent uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as %L$sql$,
    v_body
  );

  select prosrc into v_installed
    from pg_proc
    where oid = 'atum.matrix_execution_status(uuid,uuid)'::regprocedure;
  if v_installed is distinct from v_body or md5(v_installed) is distinct from v_expected then
    raise exception '0665 install verification failed: atum.matrix_execution_status(uuid,uuid)';
  end if;
end $patch_execution_status$;

revoke all on function atum.matrix_execution_status(uuid,uuid) from public,anon,authenticated;
grant execute on function atum.matrix_execution_status(uuid,uuid) to service_role;

commit;
