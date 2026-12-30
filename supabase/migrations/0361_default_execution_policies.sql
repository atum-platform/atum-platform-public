-- Every active first-party Matrix agent gets a saved execution policy without an
-- owner setup step as soon as its current answering destination can be represented.
-- A default/backfill must not move an agent: the current cloud or Mac destination
-- stays first, every other active owner Mac follows enabled, and cloud is appended
-- only when the agent already has cloud authority. Agent, executor and Mac lifecycle
-- changes maintain the invariant; the final call backfills existing rows idempotently.
begin;
set local lock_timeout='10s';

do $preflight$
begin
  if to_regprocedure('atum_private.matrix_execution_policy_ensure(uuid,uuid)') is not null
    or exists(select 1 from pg_trigger where tgname in (
      'matrix_execution_policy_default_assistant',
      'matrix_execution_policy_default_agent',
      'matrix_execution_policy_default_device',
      'matrix_execution_policy_default_executor')) then
    raise exception '0361 apply refused: already applied or partial state';
  end if;
  if to_regclass('atum_private.matrix_execution_policies') is null
    or to_regclass('atum_private.device_services') is null
    or to_regprocedure('atum_private.matrix_execution_policy_snapshot(uuid,uuid)') is null then
    raise exception '0361 refused: execution-policy and device-service authorities must be applied first';
  end if;
end
$preflight$;

-- A saved policy adds a selection gate in front of the existing cloud lease
-- authority. Admission failures are not selection attempts: let the underlying
-- lease function retain its established entitlement, consent and runtime
-- refusals, and do not replace the executor's last admissible readiness with a
-- failed probe. This matters as soon as the default below creates the first policy.
create or replace function atum_private.matrix_execution_policy_lease_gate(
  p_owner uuid,p_agent uuid,p_executor uuid,p_input jsonb,p_readiness jsonb
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare home_destination text; destination text; l atum_private.matrix_executor_leases;
  v_now timestamptz:=clock_timestamp();
begin
  if p_input->>'operation'='acquire' and p_readiness is not null then
    if not exists(select 1 from atum_private.cloud_runtime_revisions v
        where v.active and v.revision=p_readiness->>'runtimeRevision'
          and v.capabilities=p_readiness->'capabilities'
          and v.definition_revision::text=p_readiness->>'definitionRevision') then
      return null;
    end if;
    if (atum.cloud_entitlement(p_owner)->>'effective')='none'
        or not exists(select 1 from atum_private.cloud_enrollments e
          where e.owner=p_owner and e.agent=p_agent and e.executor=p_executor and e.kind='cloud'
            and atum_private.cloud_consent_current(e.owner,e.kind,e.disclosure_version)) then
      insert into atum_private.matrix_lease_attempts(executor,owner,agent,attempted_at,readiness)
        values(p_executor,p_owner,p_agent,v_now,p_readiness)
        on conflict(executor) do update
          set attempted_at=excluded.attempted_at,readiness=excluded.readiness;
      return null;
    end if;
  end if;
  home_destination:=atum_private.agent_home_execution_destination(p_owner,p_agent);
  if home_destination is null then
    return atum_private.matrix_execution_policy_lease_gate_pre_0302(
      p_owner,p_agent,p_executor,p_input,p_readiness);
  end if;
  if p_input->>'operation'='release' then return null; end if;
  destination:=atum_private.matrix_execution_destination(p_owner,p_agent,p_executor);
  if not atum_private.agent_home_executor_matches(p_owner,p_agent,p_executor) then
    select * into l from atum_private.matrix_executor_leases
      where owner=p_owner and agent=p_agent and executor=p_executor for update;
    if found then
      delete from atum_private.matrix_executor_leases where agent=p_agent and token=l.token;
    end if;
    return jsonb_build_object('held',false,'reason','not_preferred');
  end if;
  return null;
end $$;

-- The policy row is the server-owned invariant. Existing owner choices keep
-- their exact relative order and disabled set; a newly enrolled Mac is appended
-- and starts enabled. A missing policy starts at the destination that already
-- answers. If a legacy-local row cannot yet be tied to an enrolled Mac, defer:
-- creating an unrepresentative policy would disable its still-live legacy path.
create function atum_private.matrix_execution_policy_ensure(p_owner uuid,p_agent uuid)
returns text language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare
  v_agent atum.matrix_agents;
  v_policy atum_private.matrix_execution_policies;
  v_macs text[];
  v_missing text[];
  v_order text[];
  v_current text;
  v_mode text;
  v_cloud_eligible boolean;
  v_unmapped_local boolean:=false;
  v_now timestamptz:=clock_timestamp();
begin
  if p_owner is null or p_agent is null then return 'ineligible';end if;
  select m.* into v_agent
  from atum.matrix_agents m
  join atum.assistants a on a.owner_principal=m.owner and a.principal=m.principal
  join atum.principals o on o.id=m.owner and o.kind='human' and o.state='active'
  join atum.principals g on g.id=m.principal and g.kind='agent' and g.state='active'
  where m.owner=p_owner and m.principal=p_agent and m.app_id is null and a.status='active'
  for share of m;
  if not found then return 'ineligible';end if;

  select coalesce(array_agg('mac:'||d.device_service_id::text order by d.created_at,d.device_service_id),array[]::text[])
  into v_macs
  from atum_private.device_services d
  where d.owner_principal=p_owner and d.state='active';

  select * into v_policy from atum_private.matrix_execution_policies
  where owner=p_owner and agent=p_agent for update;
  if found then
    select coalesce(array_agg(m.destination order by m.ordinality),array[]::text[])
    into v_missing
    from unnest(v_macs) with ordinality m(destination,ordinality)
    where not m.destination=any(v_policy.destination_order);

    if cardinality(v_missing)=0 then return 'unchanged';end if;
    update atum_private.matrix_execution_policies
    set revision=revision+1,
        destination_order=destination_order||v_missing,
        updated_at=v_now
    where owner=p_owner and agent=p_agent;
    return 'updated';
  end if;

  v_mode:=v_agent.answering_mode;

  -- Once portable placement exists it is the sole execution authority (0302),
  -- even if the compatibility roster field has not yet caught up.
  select case when h.location_kind='cloud' then 'cloud'
      else 'mac:'||h.location_device_service_id::text end
  into v_current
  from atum_private.agent_home_placements h
  where h.owner_principal=p_owner and h.agent_principal=p_agent and h.state='active'
    and not exists(select 1 from atum_private.agent_home_tombstones t where t.home_id=h.home_id);

  -- Before placement, retain the live/last-known local Mac. Prefer the current
  -- term, then the newest still-enrolled executor-to-device binding. 0224's
  -- policy authority identifies a local destination only through host_device;
  -- a legacy executor whose generated Matrix device happens to match an
  -- enrolled service is still unrepresentable and must keep the legacy path.
  if v_current is null and v_mode='local' then
    select exists(
      select 1 from atum.matrix_executors x
      where x.owner=p_owner and x.agent=p_agent and x.kind='local'
        and x.state in ('active','rotating')
        and not exists(select 1 from atum_private.device_services d
          where d.owner_principal=p_owner and d.state='active'
            and d.matrix_device_id=x.host_device)
    ) into v_unmapped_local;
    if v_unmapped_local then return 'deferred';end if;
    select 'mac:'||d.device_service_id::text into v_current
    from atum.matrix_executors x
    join atum_private.device_services d on d.owner_principal=p_owner and d.state='active'
      and d.matrix_device_id=x.host_device
    left join atum_private.matrix_executor_leases l on l.owner=p_owner and l.agent=p_agent
      and l.executor=x.id and l.expires_at>v_now
    where x.owner=p_owner and x.agent=p_agent and x.kind='local'
      and x.state in ('active','rotating')
    order by (l.executor is not null) desc,
      (x.expires_at>v_now) desc,x.updated_at desc,x.id
    limit 1;
  end if;

  if v_current is null and v_mode='cloud' then
    v_current:='cloud';
  elsif v_current is null and v_mode='local' and cardinality(v_macs)=1 then
    -- With exactly one enrolled Mac there is no ambiguous local destination.
    v_current:=v_macs[1];
  end if;

  if v_current is null
      or v_current like 'mac:%' and not v_current=any(v_macs) then
    return 'deferred';
  end if;

  v_cloud_eligible:=v_current='cloud' or v_mode='cloud' or exists(
    select 1 from atum_private.cloud_enrollments e
    where e.owner=p_owner and e.agent=p_agent and e.kind='cloud'
      and e.state not in ('revoking','revoked')
  );

  select array[v_current]||coalesce(array_agg(m.destination order by m.ordinality)
      filter(where m.destination<>v_current),array[]::text[])
  into v_order
  from unnest(v_macs) with ordinality m(destination,ordinality);
  if v_cloud_eligible and not 'cloud'=any(v_order) then
    v_order:=array_append(v_order,'cloud');
  end if;

  insert into atum_private.matrix_execution_policies(
    agent,owner,revision,destination_order,disabled,legacy_answering_mode,updated_at)
  values(p_agent,p_owner,1,v_order,array[]::text[],v_agent.answering_mode,v_now)
  on conflict(agent) do nothing;
  return case when found then 'created' else 'unchanged' end;
end $$;

create function atum_private.matrix_execution_policy_assistant_default()
returns trigger language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if new.status='active' and new.owner_principal is not null and new.principal is not null then
    perform atum_private.matrix_execution_policy_ensure(new.owner_principal,new.principal);
  end if;
  return new;
end $$;

create function atum_private.matrix_execution_policy_agent_default()
returns trigger language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if new.app_id is null then
    perform atum_private.matrix_execution_policy_ensure(new.owner,new.principal);
  end if;
  return new;
end $$;

create function atum_private.matrix_execution_policy_device_default()
returns trigger language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_agent record;
begin
  if new.state<>'active' then return new;end if;
  if tg_op='UPDATE' and old.state='active' then return new;end if;
  for v_agent in
    select a.owner_principal owner,a.principal agent
    from atum.assistants a
    join atum.matrix_agents m on m.owner=a.owner_principal and m.principal=a.principal and m.app_id is null
    where a.owner_principal=new.owner_principal and a.status='active'
    order by a.created_at,a.principal
  loop
    perform atum_private.matrix_execution_policy_ensure(v_agent.owner,v_agent.agent);
  end loop;
  return new;
end $$;

create trigger matrix_execution_policy_default_assistant
after insert or update of status on atum.assistants
for each row execute function atum_private.matrix_execution_policy_assistant_default();
create trigger matrix_execution_policy_default_agent
after insert or update of answering_mode on atum.matrix_agents
for each row execute function atum_private.matrix_execution_policy_agent_default();
create trigger matrix_execution_policy_default_device
after insert or update of state on atum_private.device_services
for each row execute function atum_private.matrix_execution_policy_device_default();

create function atum_private.matrix_execution_policy_executor_default()
returns trigger language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if new.kind='local' and new.agent is not null and new.state in ('active','rotating') then
    perform atum_private.matrix_execution_policy_ensure(new.owner,new.agent);
  end if;
  return new;
end $$;
create trigger matrix_execution_policy_default_executor
after insert or update of state,host_device on atum.matrix_executors
for each row execute function atum_private.matrix_execution_policy_executor_default();

create function atum_private.matrix_execution_policy_backfill()
returns bigint language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_agent record;v_outcome text;v_changed bigint:=0;
begin
  for v_agent in
    select a.owner_principal owner,a.principal agent
    from atum.assistants a
    join atum.matrix_agents m on m.owner=a.owner_principal and m.principal=a.principal and m.app_id is null
    where a.status='active' and a.owner_principal is not null and a.principal is not null
    order by a.owner_principal,a.created_at,a.principal
  loop
    v_outcome:=atum_private.matrix_execution_policy_ensure(v_agent.owner,v_agent.agent);
    if v_outcome in ('created','updated') then v_changed:=v_changed+1;end if;
  end loop;
  return v_changed;
end $$;

revoke all on function atum_private.matrix_execution_policy_ensure(uuid,uuid),
  atum_private.matrix_execution_policy_assistant_default(),
  atum_private.matrix_execution_policy_agent_default(),
  atum_private.matrix_execution_policy_device_default(),
  atum_private.matrix_execution_policy_executor_default(),
  atum_private.matrix_execution_policy_backfill()
  from public,anon,authenticated,service_role,ledger_service;

-- One-time idempotent repair for active canonical agents. Legacy assistant rows
-- without a principal/Matrix binding are not executable agents and are skipped.
select atum_private.matrix_execution_policy_backfill();

commit;
