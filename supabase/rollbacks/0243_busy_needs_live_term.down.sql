-- Rollback of 0243_busy_needs_live_term.sql.  Run once, in one transaction:
--   psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -1 -f supabase/rollbacks/0243_busy_needs_live_term.down.sql
-- It restores, byte for byte, the one body 0243 replaced: atum_private.matrix_execution_inventory(uuid,uuid) as 0238 installed it (md5
-- ffdff58ae63037d7163a5d34546ffcd0).  The old behaviour returns with it: an executor with an unexpired invocation reads as busy
-- whether or not it holds a live term, so after a controller restart or a lost term the executor's next acquire is answered
-- `not_preferred` until that invocation expires (600 s on H2, 1,800 s in production).  Nothing else is changed or dropped: 0243 added no
-- object, and no lease, policy, reservation, invocation or queue row is touched.
-- It refuses (unsafe_0243_rollback) unless the body is exactly 0243's or already 0238's (a repeated rollback is a no-op), so a later
-- change to the inventory is never silently overwritten; roll that one back first.
-- Order: this goes BEFORE the rollback of 0238, which refuses while the inventory is not its own body.
begin;
set local lock_timeout = '5s';

do $guard$
begin
  -- A missing function reads as null; null is in neither list, so it refuses too.
  if coalesce(md5((select prosrc from pg_proc where oid = to_regprocedure('atum_private.matrix_execution_inventory(uuid,uuid)')))
      not in ('b5f2ee758c78649ad7c5a7744fc882ee', 'ffdff58ae63037d7163a5d34546ffcd0'), true) then
    raise exception 'unsafe_0243_rollback: atum_private.matrix_execution_inventory is neither 0243''s body nor 0238''s';
  end if;
end $guard$;

-- atum_private.matrix_execution_inventory(uuid,uuid), verbatim (0238).
create or replace function atum_private.matrix_execution_inventory(p_owner uuid,p_agent uuid)
returns table(
  destination text,executor uuid,eligible boolean,stable boolean,activity text,
  observed_at timestamptz,unavailable_state text,unavailable_reason text
)
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare v_now timestamptz:=clock_timestamp(); c record; d record;
  l atum_private.matrix_executor_leases; access jsonb;
  v_lapse text; v_held boolean; v_dheld boolean; v_base boolean;
  v_disabled text[]; v_cloud_base boolean; v_cloud_ok boolean; v_macs_ok integer:=0; v_macs jsonb;
begin
  select * into l from atum_private.matrix_executor_leases
    where agent=p_agent and owner=p_owner and expires_at>v_now;
  access:=atum.cloud_entitlement(p_owner);
  v_disabled:=coalesce((select pl.disabled from atum_private.matrix_execution_policies pl
    where pl.owner=p_owner and pl.agent=p_agent),array[]::text[]);

  select e.executor,e.state enrollment_state,e.trust,e.disclosure_version,e.updated_at,
      x.state executor_state,x.session_id,x.expires_at,x.updated_at executor_updated,c0.active controller_active,
      t.attempted_at,t.readiness,p.seen_at
    into c
    from atum_private.cloud_enrollments e
    left join atum.matrix_executors x on x.id=e.executor and x.owner=e.owner and x.agent=e.agent
    left join atum_private.cloud_controllers c0 on c0.id=e.controller
    left join atum_private.matrix_lease_attempts t on t.executor=e.executor
    left join atum_private.cloud_presence p on p.agent=e.agent and p.owner=e.owner
    where e.owner=p_owner and e.agent=p_agent and e.kind='cloud'
      and e.state not in ('revoking','revoked')
    order by e.updated_at desc,e.id limit 1;
  -- 0238 (R5 c): the owner's cloud access lapsed while cloud is this agent's first enabled destination.
  v_lapse:=atum_private.matrix_execution_lapse(p_owner,p_agent,access,c.executor is not null);
  -- 0238 (R5 e): the owner's active Macs, read once.
  select coalesce(jsonb_agg(to_jsonb(m) order by m.ord),'[]'::jsonb) into v_macs from (
    select ds.device_service_id,ds.created_at,x.id executor,x.state executor_state,x.session_id,x.expires_at,
      x.updated_at executor_updated,t.attempted_at,
      row_number() over (order by ds.created_at,ds.device_service_id) ord
    from atum_private.device_services ds
    left join lateral (
      select lx.* from atum.matrix_executors lx
      where lx.owner=p_owner and lx.agent=p_agent and lx.kind='local'
        and lx.host_device=ds.matrix_device_id
      order by atum_private.matrix_executor_serving(lx.state,lx.session_id,lx.expires_at,lx.updated_at,v_now) desc,lx.updated_at desc,lx.id limit 1
    ) x on true
    left join atum_private.matrix_lease_attempts t on t.executor=x.id
    where ds.owner_principal=p_owner and ds.state='active') m;
  -- 0238 (R5 e): how many Macs are eligible right now, enabled and not themselves held out.  A hold is only a
  -- hold while there is such an alternative.
  for d in select r.* from jsonb_to_recordset(v_macs) as r(device_service_id uuid,created_at timestamptz,executor uuid,executor_state text,
      session_id text,expires_at timestamptz,executor_updated timestamptz,attempted_at timestamptz,ord bigint) order by r.ord loop
    if d.executor is not null and atum_private.matrix_executor_serving(d.executor_state,d.session_id,d.expires_at,d.executor_updated,v_now)
        and d.attempted_at>v_now-interval '60 seconds' and v_lapse is null
        and not ('mac:'||d.device_service_id::text=any(v_disabled))
        and not atum_private.matrix_watchdog_held(p_agent,'mac:'||d.device_service_id::text,v_now) then
      v_macs_ok:=v_macs_ok+1;
    end if;
  end loop;

  destination:='cloud'; executor:=c.executor;
  v_cloud_base:=coalesce(c.executor is not null and c.enrollment_state='active' and c.trust='trusted'
    and coalesce(c.controller_active,false) and atum_private.matrix_executor_serving(c.executor_state,c.session_id,c.expires_at,c.executor_updated,v_now)
    and c.attempted_at>v_now-interval '60 seconds'
    and access->>'effective'<>'none'
    and atum_private.cloud_consent_current(p_owner,'cloud',c.disclosure_version)
    and exists(select 1 from atum_private.cloud_runtime_revisions r
      where r.active and r.revision=c.readiness->>'runtimeRevision'
        and r.capabilities=c.readiness->'capabilities'
        and r.definition_revision=(c.readiness->>'definitionRevision')::integer),false);
  v_held:=atum_private.matrix_watchdog_held(p_agent,'cloud',v_now);
  -- The cloud is another Mac's alternative only if it is eligible, enabled and not itself held out.
  v_cloud_ok:=v_cloud_base and not v_held and not ('cloud'=any(v_disabled));
  v_held:=v_held and v_macs_ok>0;
  eligible:=v_cloud_base and not v_held;
  stable:=coalesce(eligible,false);
  activity:=case when l.executor=c.executor and atum_private.matrix_cloud_holder_busy(p_agent,c.executor,l.token)
    then 'working' when exists(select 1 from atum.matrix_invocations mi
      where mi.agent=p_agent and mi.executor=c.executor and mi.expires_at>v_now
        and (mi.state in ('claimed','dispatched') or mi.state='completed' and mi.published_event is null
          and not exists(select 1 from atum_private.cloud_invocation_outcomes o where o.invocation=mi.fence and o.outcome<>'answered')))
    then 'busy' else 'idle' end;
  observed_at:=least(v_now,coalesce(c.attempted_at,c.seen_at,c.updated_at,v_now));
  unavailable_state:=case when c.executor is null then 'offline' else 'degraded' end;
  unavailable_reason:=case
    when c.executor is null then 'not_present'
    when c.enrollment_state<>'active' or c.trust<>'trusted' then 'consent_required'
    when not coalesce(c.controller_active,false) or not atum_private.matrix_executor_serving(c.executor_state,c.session_id,c.expires_at,c.executor_updated,v_now)
      or c.attempted_at is null or c.attempted_at<=v_now-interval '60 seconds' then 'server_down'
    when access->>'effective'='none' and access->>'reason' in ('entitlement_required','consent_required')
      then access->>'reason'
    when access->>'effective'='none' then 'entitlement_required'
    when not atum_private.cloud_consent_current(p_owner,'cloud',c.disclosure_version) then 'consent_required'
    when v_held then 'execution_failed'
    else 'upgrade_required' end;
  return next;

  for d in select r.* from jsonb_to_recordset(v_macs) as r(device_service_id uuid,created_at timestamptz,executor uuid,executor_state text,
      session_id text,expires_at timestamptz,executor_updated timestamptz,attempted_at timestamptz,ord bigint) order by r.ord loop
    destination:='mac:'||d.device_service_id::text; executor:=d.executor;
    v_base:=d.executor is not null and atum_private.matrix_executor_serving(d.executor_state,d.session_id,d.expires_at,d.executor_updated,v_now)
      and d.attempted_at>v_now-interval '60 seconds';
    -- A Mac the watchdog held (the watchdog holds only the cloud today) stands only while some other destination is eligible.
    v_dheld:=atum_private.matrix_watchdog_held(p_agent,destination,v_now) and (v_cloud_ok or v_macs_ok>0);
    -- 0238 (R5 c, e): a lapsed cloud-first agent is held for its remedy; a destination the watchdog held is out.
    eligible:=v_base and not v_dheld and v_lapse is null;
    stable:=coalesce(eligible,false);
    activity:=case when l.executor=d.executor and atum_private.matrix_cloud_holder_busy(p_agent,d.executor,l.token)
      then 'working' when exists(select 1 from atum.matrix_invocations mi
        where mi.agent=p_agent and mi.executor=d.executor and mi.expires_at>v_now
          and (mi.state in ('claimed','dispatched') or mi.state='completed' and mi.published_event is null
          and not exists(select 1 from atum_private.cloud_invocation_outcomes o where o.invocation=mi.fence and o.outcome<>'answered')))
      then 'busy' else 'idle' end;
    observed_at:=least(v_now,coalesce(d.attempted_at,d.created_at,v_now));
    unavailable_state:=case when coalesce(v_base,false) and (v_dheld or v_lapse is not null) then 'degraded' else 'offline' end;
    unavailable_reason:=case when coalesce(v_base,false) and v_lapse is not null then 'entitlement_required'
      when coalesce(v_base,false) and v_dheld then 'execution_failed'
      when d.executor is not null and (not atum_private.matrix_executor_serving(d.executor_state,d.session_id,d.expires_at,d.executor_updated,v_now)
      or d.attempted_at is not null) then 'stale' else 'not_present' end;
    return next;
  end loop;
end $fn$;

do $post$
begin
  if md5((select prosrc from pg_proc where oid = to_regprocedure('atum_private.matrix_execution_inventory(uuid,uuid)')))
      is distinct from 'ffdff58ae63037d7163a5d34546ffcd0' then
    raise exception '0243 rollback internal: atum_private.matrix_execution_inventory is not 0238''s body';
  end if;
end $post$;

commit;
