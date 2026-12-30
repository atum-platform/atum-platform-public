-- H-F provider for the frozen atum.execution-policy/1 contract.
--
-- This migration follows the separately owned 0223 Moon history-consent
-- migration. It replaces neither the lease nor invocation ledgers: one existing
-- term remains the only execution authority. A saved policy orders the logical
-- cloud destination and the owner's stable device-service IDs. Existing agents
-- without a saved policy keep the exact 0222 behavior.
--
-- Rollback: supabase/rollbacks/0224_execution_policy_provider.down.sql.
begin;

-- Refuse to wrap a body that differs from the live/source baseline inspected on
-- 2026-10-13. In particular, 0222's named-task extension must not be replaced by
-- an older cloud invocation body.
do $$
begin
  if md5((select prosrc from pg_proc where oid=to_regprocedure('atum.matrix_executor_lease(uuid,jsonb)')))
      is distinct from '2bc4765a904208c0338d4ab6ff492b80'
    or md5((select prosrc from pg_proc where oid=to_regprocedure('atum.cloud_controller_lease(uuid,jsonb)')))
      is distinct from '2a4337fb4210267fa15b8a09078354fe'
    or md5((select prosrc from pg_proc where oid=to_regprocedure('atum.matrix_invocation(uuid,jsonb)')))
      is distinct from '61a1b6d8c9bb17f159daf942b5b4c909'
    or md5((select prosrc from pg_proc where oid=to_regprocedure('atum.cloud_controller_invocation(uuid,jsonb)')))
      is distinct from 'd3f8b91a14756c07cf68d81507a259fe'
    or md5((select prosrc from pg_proc where oid=to_regprocedure('atum.matrix_agent_set_answering_mode(uuid,uuid,text,text)')))
      is distinct from '46be11c0e02f8a88f033dc101576094d'
    or md5((select prosrc from pg_proc where oid=to_regprocedure('atum_private.matrix_answering_fenced(uuid)')))
      is distinct from 'edc40cdd58148ab803324f9d98f97b51'
  then raise exception '0224 refused: execution authority bodies differ from the reviewed 0222 baseline'; end if;
  if exists(select 1 from atum_private.matrix_lease_selection_policy where enabled) then
    raise exception '0224 refused: legacy global lease selection is enabled';
  end if;
end $$;

create table atum_private.matrix_execution_policies (
  agent uuid primary key references atum.principals(id) on delete restrict,
  owner uuid not null references atum.principals(id) on delete restrict,
  revision bigint not null check (revision between 1 and 9007199254740991),
  destination_order text[] not null check (cardinality(destination_order) between 1 and 65),
  disabled text[] not null check (cardinality(disabled) between 0 and 65),
  legacy_answering_mode text not null check (legacy_answering_mode in ('local','cloud')),
  updated_at timestamptz not null
);
create index matrix_execution_policies_owner on atum_private.matrix_execution_policies(owner,agent);

create table atum_private.matrix_execution_policy_requests (
  owner uuid not null references atum.principals(id) on delete restrict,
  request_id uuid not null,
  agent uuid not null references atum.principals(id) on delete restrict,
  request_hash text not null check (request_hash ~ '^[a-f0-9]{64}$'),
  result jsonb not null,
  created_at timestamptz not null,
  primary key (owner,request_id)
);
create index matrix_execution_policy_requests_agent
  on atum_private.matrix_execution_policy_requests(agent,created_at);

alter table atum_private.matrix_execution_policies enable row level security;
alter table atum_private.matrix_execution_policy_requests enable row level security;
revoke all on atum_private.matrix_execution_policies,atum_private.matrix_execution_policy_requests
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

-- One logical destination per executor. Cloud is stable across controller or
-- executor replacement; Macs use the owner's stable device-service UUID.
create function atum_private.matrix_execution_destination(
  p_owner uuid,p_agent uuid,p_executor uuid
) returns text
language sql security definer set search_path=pg_catalog,pg_temp as $$
  select case
    when x.kind='cloud' and exists(
      select 1 from atum_private.cloud_enrollments e
      where e.owner=p_owner and e.agent=p_agent and e.executor=x.id and e.kind='cloud'
        and e.state not in ('revoking','revoked')
    ) then 'cloud'
    when x.kind='local' then (
      select 'mac:'||d.device_service_id::text
      from atum_private.device_services d
      where d.owner_principal=p_owner and d.state='active'
        and d.matrix_device_id=x.host_device
      order by d.created_at,d.device_service_id limit 1
    )
  end
  from atum.matrix_executors x
  where x.id=p_executor and x.owner=p_owner and x.agent=p_agent
    and x.state='active' and x.expires_at>clock_timestamp();
$$;

-- Current provider inventory. It contains exactly one logical cloud row plus
-- every active owner device service. No executor ID, term, credential, account
-- identifier or content leaves this private helper.
create function atum_private.matrix_execution_inventory(p_owner uuid,p_agent uuid)
returns table(
  destination text,executor uuid,eligible boolean,stable boolean,activity text,
  observed_at timestamptz,unavailable_state text,unavailable_reason text
)
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_now timestamptz:=clock_timestamp(); c record; d record;
  l atum_private.matrix_executor_leases; access jsonb;
begin
  select * into l from atum_private.matrix_executor_leases
    where agent=p_agent and owner=p_owner and expires_at>v_now;
  access:=atum.cloud_entitlement(p_owner);

  select e.executor,e.state enrollment_state,e.trust,e.disclosure_version,e.updated_at,
      x.state executor_state,x.expires_at,c0.active controller_active,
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
  destination:='cloud'; executor:=c.executor;
  eligible:=c.executor is not null and c.enrollment_state='active' and c.trust='trusted'
    and coalesce(c.controller_active,false) and c.executor_state='active' and c.expires_at>v_now
    and c.attempted_at>v_now-interval '60 seconds'
    and access->>'effective'<>'none'
    and atum_private.cloud_consent_current(p_owner,'cloud',c.disclosure_version)
    and exists(select 1 from atum_private.cloud_runtime_revisions r
      where r.active and r.revision=c.readiness->>'runtimeRevision'
        and r.capabilities=c.readiness->'capabilities'
        and r.definition_revision=(c.readiness->>'definitionRevision')::integer);
  stable:=coalesce(eligible,false);
  activity:=case when l.executor=c.executor and atum_private.matrix_cloud_holder_busy(p_agent,c.executor,l.token)
    then 'working' when exists(select 1 from atum.matrix_invocations mi
      where mi.agent=p_agent and mi.executor=c.executor and mi.expires_at>v_now
        and (mi.state in ('claimed','dispatched') or mi.state='completed' and mi.published_event is null))
    then 'busy' else 'idle' end;
  observed_at:=least(v_now,coalesce(c.attempted_at,c.seen_at,c.updated_at,v_now));
  unavailable_state:=case when c.executor is null then 'offline' else 'degraded' end;
  unavailable_reason:=case
    when c.executor is null then 'not_present'
    when c.enrollment_state<>'active' or c.trust<>'trusted' then 'consent_required'
    when not coalesce(c.controller_active,false) or c.executor_state<>'active' or c.expires_at<=v_now
      or c.attempted_at is null or c.attempted_at<=v_now-interval '60 seconds' then 'server_down'
    when access->>'effective'='none' and access->>'reason' in ('entitlement_required','consent_required')
      then access->>'reason'
    when access->>'effective'='none' then 'entitlement_required'
    when not atum_private.cloud_consent_current(p_owner,'cloud',c.disclosure_version) then 'consent_required'
    else 'upgrade_required' end;
  return next;

  for d in
    select ds.device_service_id,ds.created_at,x.id executor,x.state executor_state,x.expires_at,
      t.attempted_at
    from atum_private.device_services ds
    left join lateral (
      select lx.* from atum.matrix_executors lx
      where lx.owner=p_owner and lx.agent=p_agent and lx.kind='local'
        and lx.host_device=ds.matrix_device_id
      order by (lx.state='active' and lx.expires_at>v_now) desc,lx.updated_at desc,lx.id limit 1
    ) x on true
    left join atum_private.matrix_lease_attempts t on t.executor=x.id
    where ds.owner_principal=p_owner and ds.state='active'
    order by ds.created_at,ds.device_service_id
  loop
    destination:='mac:'||d.device_service_id::text; executor:=d.executor;
    eligible:=d.executor is not null and d.executor_state='active' and d.expires_at>v_now
      and d.attempted_at>v_now-interval '60 seconds';
    stable:=coalesce(eligible,false);
    activity:=case when l.executor=d.executor and atum_private.matrix_cloud_holder_busy(p_agent,d.executor,l.token)
      then 'working' when exists(select 1 from atum.matrix_invocations mi
        where mi.agent=p_agent and mi.executor=d.executor and mi.expires_at>v_now
          and (mi.state in ('claimed','dispatched') or mi.state='completed' and mi.published_event is null))
      then 'busy' else 'idle' end;
    observed_at:=least(v_now,coalesce(d.attempted_at,d.created_at,v_now));
    unavailable_state:='offline';
    unavailable_reason:=case when d.executor is not null and (d.executor_state<>'active'
      or d.expires_at<=v_now or d.attempted_at is not null) then 'stale' else 'not_present' end;
    return next;
  end loop;
end $$;

create function atum_private.matrix_execution_policy_snapshot(p_owner uuid,p_agent uuid)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare p atum_private.matrix_execution_policies; v_inventory text[]; v_order text[]; v_disabled text[];
begin
  perform 1 from atum.principals where id=p_owner and kind='human' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  perform 1 from atum.matrix_agents m join atum.assistants s
    on s.principal=m.principal and s.owner_principal=m.owner and s.status='active'
    join atum.principals a on a.id=m.principal and a.kind='agent' and a.state='active'
    where m.owner=p_owner and m.principal=p_agent and m.app_id is null for share of m;
  if not found then raise exception 'matrix_not_found'; end if;
  select coalesce(array_agg(i.destination order by case when i.destination='cloud' then 0 else 1 end,
      i.destination),array['cloud']::text[]) into v_inventory
    from atum_private.matrix_execution_inventory(p_owner,p_agent) i;
  select * into p from atum_private.matrix_execution_policies
    where owner=p_owner and agent=p_agent;
  if not found then
    return jsonb_build_object('profile','atum.execution-policy/1','agentPrincipal',p_agent,
      'revision',0,'source','default','order',to_jsonb(v_inventory),'disabled','[]'::jsonb);
  end if;
  select coalesce(array_agg(x.destination order by x.bucket,x.ordinality),array[]::text[]) into v_order
  from (
    select u.destination,0 bucket,u.ordinality from unnest(p.destination_order) with ordinality u(destination,ordinality)
      where u.destination=any(v_inventory)
    union all
    select u.destination,1 bucket,u.ordinality from unnest(v_inventory) with ordinality u(destination,ordinality)
      where not u.destination=any(p.destination_order)
  ) x;
  select coalesce(array_agg(u.destination order by u.ordinality),array[]::text[]) into v_disabled
    from unnest(p.disabled) with ordinality u(destination,ordinality)
    where u.destination=any(v_inventory);
  return jsonb_build_object('profile','atum.execution-policy/1','agentPrincipal',p_agent,
    'revision',p.revision,'source','saved','order',to_jsonb(v_order),'disabled',to_jsonb(v_disabled));
end $$;

create function atum.matrix_execution_policy_read(p_owner uuid,p_agent uuid) returns jsonb
language sql security definer set search_path=pg_catalog,pg_temp as $$
  select atum_private.matrix_execution_policy_snapshot(p_owner,p_agent);
$$;

-- The first eligible/stable/idle destination in the projected saved order.
create function atum_private.matrix_execution_desired(p_owner uuid,p_agent uuid)
returns table(destination text,executor uuid)
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare s jsonb; item text; disabled text[];
begin
  s:=atum_private.matrix_execution_policy_snapshot(p_owner,p_agent);
  select coalesce(array_agg(value),array[]::text[]) into disabled
    from jsonb_array_elements_text(s->'disabled');
  for item in select value from jsonb_array_elements_text(s->'order') loop
    if item=any(disabled) then continue; end if;
    return query select i.destination,i.executor
      from atum_private.matrix_execution_inventory(p_owner,p_agent) i
      where i.destination=item and i.eligible and i.stable and i.activity='idle'
        and i.executor is not null limit 1;
    if found then return; end if;
  end loop;
end $$;

create function atum.matrix_execution_policy_write(p_owner uuid,p_agent uuid,p_input jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare a atum.matrix_agents; p atum_private.matrix_execution_policies;
  replay atum_private.matrix_execution_policy_requests; l atum_private.matrix_executor_leases;
  v_request_id uuid; expected_revision bigint; current_revision bigint:=0; next_revision bigint;
  request_hash text; v_order text[]; v_disabled text[]; v_inventory text[]; result jsonb;
  current_busy boolean:=false; v_now timestamptz:=clock_timestamp();
begin
  if p_input is null or jsonb_typeof(p_input)<>'object'
    or exists(select 1 from jsonb_object_keys(p_input) k where k not in ('requestId','expectedRevision','order','disabled'))
    or not (p_input ?& array['requestId','expectedRevision','order','disabled'])
    or coalesce(p_input->>'requestId','') !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
    or jsonb_typeof(p_input->'expectedRevision')<>'number'
    or coalesce(p_input->>'expectedRevision','') !~ '^(0|[1-9][0-9]{0,15})$'
    or (p_input->>'expectedRevision')::numeric>9007199254740991
    or jsonb_typeof(p_input->'order')<>'array' or jsonb_typeof(p_input->'disabled')<>'array'
    or jsonb_array_length(p_input->'order') not between 1 and 65
    or jsonb_array_length(p_input->'disabled')>65
  then raise exception 'matrix_invalid' using detail='invalid'; end if;
  begin
    select array_agg(value order by ordinality) into v_order
      from jsonb_array_elements_text(p_input->'order') with ordinality;
    select coalesce(array_agg(value order by ordinality),array[]::text[]) into v_disabled
      from jsonb_array_elements_text(p_input->'disabled') with ordinality;
  exception when others then raise exception 'matrix_invalid' using detail='invalid'; end;
  if v_order is null or (select count(*)<>count(distinct x) from unnest(v_order) x)
    or (select count(*)<>count(distinct x) from unnest(v_disabled) x)
    or (select count(*) from unnest(v_order) x where x='cloud')<>1
    or exists(select 1 from unnest(v_order) x where x !~ '^(cloud|mac:[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})$')
    or exists(select 1 from unnest(v_disabled) x where not x=any(v_order))
  then raise exception 'matrix_invalid' using detail='invalid'; end if;
  v_request_id:=(p_input->>'requestId')::uuid;
  expected_revision:=(p_input->>'expectedRevision')::bigint;
  request_hash:=encode(extensions.digest(convert_to(p_input::text,'utf8'),'sha256'),'hex');

  perform 1 from atum.principals where id=p_owner and kind='human' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  perform pg_advisory_xact_lock(hashtextextended(
    'atum.execution-policy-request:'||p_owner::text||':'||v_request_id::text,0));
  if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
  perform pg_advisory_xact_lock(hashtextextended('atum.answering:'||p_agent::text,0));
  perform pg_advisory_xact_lock_shared(hashtextextended('atum.device-services:'||p_owner::text,0));
  select m.* into a from atum.matrix_agents m join atum.assistants s
    on s.principal=m.principal and s.owner_principal=m.owner and s.status='active'
    join atum.principals ap on ap.id=m.principal and ap.kind='agent' and ap.state='active'
    where m.owner=p_owner and m.principal=p_agent and m.app_id is null for update of m;
  if not found then raise exception 'matrix_not_found'; end if;
  select * into replay from atum_private.matrix_execution_policy_requests
    where owner=p_owner and request_id=v_request_id for update;
  if found then
    if replay.agent<>p_agent or replay.request_hash<>request_hash then
      return '{"_executionPolicyError":{"reason":"request_conflict"}}'::jsonb;
    end if;
    return replay.result;
  end if;
  select * into p from atum_private.matrix_execution_policies
    where owner=p_owner and agent=p_agent for update;
  if found then current_revision:=p.revision; end if;
  if expected_revision<>current_revision then
    return jsonb_build_object('_executionPolicyError',jsonb_build_object(
      'reason','revision_conflict','revision',current_revision));
  end if;
  select coalesce(array_agg(i.destination order by case when i.destination='cloud' then 0 else 1 end,
      i.destination),array['cloud']::text[]) into v_inventory
    from atum_private.matrix_execution_inventory(p_owner,p_agent) i;
  if cardinality(v_order)<>cardinality(v_inventory)
    or not v_order<@v_inventory or not v_inventory<@v_order then
    return jsonb_build_object('_executionPolicyError',jsonb_build_object(
      'reason','inventory_changed','revision',current_revision));
  end if;
  next_revision:=current_revision+1;
  insert into atum_private.matrix_execution_policies(agent,owner,revision,destination_order,disabled,
      legacy_answering_mode,updated_at)
    values(p_agent,p_owner,next_revision,v_order,v_disabled,a.answering_mode,v_now)
    on conflict(agent) do update set revision=excluded.revision,destination_order=excluded.destination_order,
      disabled=excluded.disabled,updated_at=excluded.updated_at
    returning * into p;
  -- Saved policy becomes the single writer. Cloud mode keeps the legacy cloud
  -- entry point open; matrix_answering_fenced below keeps local entry points
  -- open only for policy-backed agents. No executor is revoked here.
  update atum.matrix_agents set answering_mode='cloud',answering_mode_changed_at=v_now
    where principal=p_agent and answering_mode<>'cloud';
  result:=jsonb_build_object('profile','atum.execution-policy/1','agentPrincipal',p_agent,
    'revision',next_revision,'source','saved','order',to_jsonb(v_order),'disabled',to_jsonb(v_disabled));
  insert into atum_private.matrix_execution_policy_requests(owner,request_id,agent,request_hash,result,created_at)
    values(p_owner,v_request_id,p_agent,request_hash,result,v_now);

  -- An all-disabled policy may drop only an idle term. A taken/dispatched turn
  -- keeps its exact term until completion, Stop or authority loss.
  select * into l from atum_private.matrix_executor_leases
    where owner=p_owner and agent=p_agent and expires_at>v_now for update;
  if found then
    current_busy:=atum_private.matrix_cloud_holder_busy(p_agent,l.executor,l.token);
    if not current_busy and cardinality(v_disabled)=cardinality(v_inventory) then
      delete from atum_private.matrix_executor_leases where agent=p_agent and token=l.token;
      delete from atum_private.cloud_file_lease_attestations where agent=p_agent and lease_token=l.token;
    end if;
  end if;
  return result;
end $$;

-- Null means the reviewed pre-0224 function should run. A JSON value is a
-- complete lease response and must be returned without extending the term.
create function atum_private.matrix_execution_policy_lease_gate(
  p_owner uuid,p_agent uuid,p_executor uuid,p_input jsonb,p_readiness jsonb
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare p atum_private.matrix_execution_policies; l atum_private.matrix_executor_leases;
  desired record; destination text; v_now timestamptz:=clock_timestamp(); generation bigint;
  snapshot jsonb; projected_disabled text[]; all_disabled boolean;
begin
  select * into p from atum_private.matrix_execution_policies
    where owner=p_owner and agent=p_agent;
  if not found then return null; end if;
  if p_input->>'operation'='release' then return null; end if;
  destination:=atum_private.matrix_execution_destination(p_owner,p_agent,p_executor);
  if destination is null then
    delete from atum_private.matrix_executor_leases
      where owner=p_owner and agent=p_agent and executor=p_executor;
    delete from atum_private.cloud_file_lease_attestations
      where agent=p_agent and executor=p_executor;
    return jsonb_build_object('held',false,'reason','not_eligible');
  end if;
  insert into atum_private.matrix_lease_attempts(executor,owner,agent,attempted_at,readiness)
    values(p_executor,p_owner,p_agent,v_now,p_readiness)
    on conflict(executor) do update set attempted_at=excluded.attempted_at,readiness=excluded.readiness;
  select * into l from atum_private.matrix_executor_leases
    where owner=p_owner and agent=p_agent and expires_at>v_now for update;
  snapshot:=atum_private.matrix_execution_policy_snapshot(p_owner,p_agent);
  select coalesce(array_agg(value),array[]::text[]) into projected_disabled
    from jsonb_array_elements_text(snapshot->'disabled');
  all_disabled:=cardinality(projected_disabled)=jsonb_array_length(snapshot->'order');
  select * into desired from atum_private.matrix_execution_desired(p_owner,p_agent);
  if l.executor=p_executor and atum_private.matrix_cloud_holder_busy(p_agent,p_executor,l.token) then
    return null;
  end if;
  if l.executor=p_executor and desired.executor is null
      and (all_disabled or destination=any(projected_disabled)) then
    delete from atum_private.matrix_executor_leases where agent=p_agent and token=l.token;
    delete from atum_private.cloud_file_lease_attestations where agent=p_agent and lease_token=l.token;
    return jsonb_build_object('held',false,'reason','owner_disabled');
  end if;
  if l.executor=p_executor and desired.executor is distinct from p_executor then
    select g.generation into generation from atum_private.cloud_lease_generations g where g.agent=p_agent;
    return jsonb_build_object('held',true,'executorId',p_executor,
      'acquiredAt',floor(extract(epoch from l.acquired_at)*1000),
      'expiresAt',floor(extract(epoch from l.expires_at)*1000),'leaseToken',l.token,
      'selection',jsonb_build_object('generation',coalesce(generation,1),'reason','higher_priority','yield',true));
  end if;
  if l.executor is not null and l.executor<>p_executor then
    return jsonb_build_object('held',false,'until',floor(extract(epoch from l.expires_at)*1000));
  end if;
  if destination is null or desired.executor is distinct from p_executor then
    return jsonb_build_object('held',false,'reason',case when destination=any(projected_disabled)
      then 'owner_disabled' else 'not_preferred' end);
  end if;
  return null;
end $$;

create function atum_private.matrix_execution_policy_invocation_guard(
  p_owner uuid,p_input jsonb,p_cloud boolean
) returns void language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare ex uuid; a atum.matrix_agents; p atum_private.matrix_execution_policies;
  desired record; destination text; op text:=p_input->>'operation'; v_agent uuid;
begin
  if op not in ('claim','dispatch') or coalesce(p_input->>'executorId','')
      !~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
    then return; end if;
  ex:=(p_input->>'executorId')::uuid;
  select m.principal into v_agent from atum.matrix_executors x join atum.matrix_agents m
    on m.principal=x.agent and m.owner=x.owner
    where x.id=ex and x.owner=p_owner and m.app_id is null;
  if not found then return; end if;
  select * into p from atum_private.matrix_execution_policies
    where owner=p_owner and agent=v_agent;
  if not found then return; end if;
  perform pg_advisory_xact_lock_shared(hashtextextended('atum.answering:'||v_agent::text,0));
  select m.* into a from atum.matrix_executors x join atum.matrix_agents m
    on m.principal=x.agent and m.owner=x.owner
    where x.id=ex and x.owner=p_owner and m.principal=v_agent and m.app_id is null for update of m;
  if not found then return; end if;
  select * into p from atum_private.matrix_execution_policies
    where owner=p_owner and agent=v_agent;
  if not found then return; end if;
  destination:=atum_private.matrix_execution_destination(p_owner,a.principal,ex);
  if destination is null then raise exception 'matrix_denied' using detail='not_eligible'; end if;
  -- A claimed/dispatched event remains on its original executor and term after
  -- a policy edit; it is never replayed onto the new desired destination.
  if exists(select 1 from atum.matrix_invocations i where i.owner=p_owner and i.agent=a.principal
      and i.executor=ex and i.room=p_input->>'roomId' and i.event=p_input->>'eventId'
      and i.state in ('claimed','dispatched','completed')) then return; end if;
  select * into desired from atum_private.matrix_execution_desired(p_owner,a.principal);
  if destination is null or destination=any(p.disabled) or desired.executor is distinct from ex then
    raise exception 'matrix_denied' using detail='not_preferred';
  end if;
end $$;

-- Retain the exact reviewed entry points for compatibility and rollback, but
-- remove them from the exposed atum schema. Public wrappers below are the only
-- service-role callable names after this migration.
alter function atum.matrix_executor_lease(uuid,jsonb) set schema atum_private;
alter function atum_private.matrix_executor_lease(uuid,jsonb) rename to matrix_executor_lease_pre_0224;
alter function atum.cloud_controller_lease(uuid,jsonb) set schema atum_private;
alter function atum_private.cloud_controller_lease(uuid,jsonb) rename to cloud_controller_lease_pre_0224;
alter function atum.cloud_controller_invocation(uuid,jsonb)
  rename to cloud_controller_invocation_pre_0224;
alter function atum_private.matrix_invocation_selected(uuid,jsonb,boolean)
  rename to matrix_invocation_selected_pre_0224;
alter function atum.matrix_agent_set_answering_mode(uuid,uuid,text,text) set schema atum_private;
alter function atum_private.matrix_agent_set_answering_mode(uuid,uuid,text,text) rename to matrix_agent_set_answering_mode_pre_0224;

-- A policy-backed agent is not fenced by the legacy two-mode partition; the
-- new lease/invocation wrappers perform per-destination selection instead.
create or replace function atum_private.matrix_answering_fenced(p_agent uuid) returns boolean
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if p_agent is null then return false; end if;
  perform pg_advisory_xact_lock_shared(hashtextextended('atum.answering:'||p_agent::text,0));
  return exists(select 1 from atum.matrix_agents m where m.principal=p_agent and m.answering_mode='cloud'
    and not exists(select 1 from atum_private.matrix_execution_policies p where p.agent=m.principal and p.owner=m.owner));
end $$;

-- Every local, cloud, group and named-task path already converges on this
-- private selector. Wrapping it preserves the exact 0222 public invocation
-- bodies (including model-grant hashing and task recovery) while applying the
-- saved policy immediately before every new claim or dispatch.
create function atum_private.matrix_invocation_selected(
  p_owner uuid,p_input jsonb,p_cloud boolean
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  perform atum_private.matrix_execution_policy_invocation_guard(p_owner,p_input,p_cloud);
  return atum_private.matrix_invocation_selected_pre_0224(p_owner,p_input,p_cloud);
end $$;

create function atum.matrix_executor_lease(p_owner uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare ex uuid; v_agent uuid; gated jsonb; r jsonb; generation bigint; policy_saved boolean:=false;
begin
  if p_input is not null and jsonb_typeof(p_input)='object'
      and coalesce(p_input->>'executorId','') ~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$' then
    ex:=(p_input->>'executorId')::uuid;
    select x.agent into v_agent from atum.matrix_executors x where x.id=ex and x.owner=p_owner;
    if v_agent is not null then
      perform pg_advisory_xact_lock_shared(hashtextextended('atum.answering:'||v_agent::text,0));
      select exists(select 1 from atum_private.matrix_execution_policies p
        where p.owner=p_owner and p.agent=v_agent) into policy_saved;
      if policy_saved and p_input->>'operation'='acquire' and not (p_input ? 'protocol')
          and not (p_input ? 'leaseToken')
          and not exists(select 1 from jsonb_object_keys(p_input) k where k not in ('operation','executorId')) then
        return jsonb_build_object('held',false,'reason','upgrade_required');
      end if;
      if policy_saved and p_input->>'operation'='acquire' and p_input->'protocol'='2'::jsonb
          and (not (p_input ? 'leaseToken') or coalesce(p_input->>'leaseToken','') ~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$')
          and not exists(select 1 from jsonb_object_keys(p_input) k where k not in ('operation','executorId','protocol','leaseToken')) then
        gated:=atum_private.matrix_execution_policy_lease_gate(p_owner,v_agent,ex,p_input,null);
        if gated is not null then return gated; end if;
      end if;
    end if;
  end if;
  r:=atum_private.matrix_executor_lease_pre_0224(p_owner,p_input);
  if r->>'held'='true' and v_agent is not null
      and exists(select 1 from atum_private.matrix_execution_policies p where p.owner=p_owner and p.agent=v_agent) then
    select g.generation into generation from atum_private.cloud_lease_generations g where g.agent=v_agent;
    r:=r||jsonb_build_object('selection',jsonb_build_object(
      'generation',coalesce(generation,1),'reason','owner_policy','yield',false));
  end if;
  return r;
end $$;

create function atum.cloud_controller_lease(p_controller uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare e atum_private.cloud_enrollments; ex uuid; gated jsonb; policy_saved boolean:=false;
begin
  if p_input is not null and jsonb_typeof(p_input)='object'
      and coalesce(p_input->>'executorId','') ~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$' then
    ex:=(p_input->>'executorId')::uuid;
    select * into e from atum_private.cloud_enrollments
      where executor=ex and controller=p_controller and kind='cloud';
    if found and atum_private.cloud_owner_serial(e.owner) then
      select exists(select 1 from atum_private.matrix_execution_policies p
        where p.owner=e.owner and p.agent=e.agent) into policy_saved;
      if policy_saved then
        perform pg_advisory_xact_lock_shared(hashtextextended('atum.answering:'||e.agent::text,0));
      end if;
    end if;
    if found and e.state='active' and e.trust='trusted'
        and exists(select 1 from atum.matrix_executors x where x.id=e.executor and x.owner=e.owner
          and x.agent=e.agent and x.kind='cloud' and x.state='active' and x.expires_at>clock_timestamp())
        and policy_saved
        and p_input->>'operation'='acquire' and p_input->'protocol'='3'::jsonb
        and jsonb_typeof(p_input->'readiness')='object'
        and coalesce(p_input->'readiness'->>'runtimeRevision','') ~ '^[a-f0-9]{10,64}$'
        and jsonb_typeof(p_input->'readiness'->'capabilities')='array'
        and coalesce(p_input->'readiness'->>'definitionRevision','') ~ '^[1-9][0-9]*$'
        and (not (p_input->'readiness' ? 'agentConversation') or p_input->'readiness'->'agentConversation'='true'::jsonb)
        and not exists(select 1 from jsonb_object_keys(p_input->'readiness') k
          where k not in ('runtimeRevision','capabilities','definitionRevision','agentConversation'))
        and (not (p_input ? 'leaseToken') or coalesce(p_input->>'leaseToken','') ~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$')
        and not exists(select 1 from jsonb_object_keys(p_input) k
          where k not in ('operation','executorId','protocol','readiness','leaseToken')) then
      gated:=atum_private.matrix_execution_policy_lease_gate(e.owner,e.agent,e.executor,p_input,p_input->'readiness');
      if gated is not null then return gated; end if;
    end if;
  end if;
  return atum_private.cloud_controller_lease_pre_0224(p_controller,p_input);
end $$;

create function atum.cloud_controller_invocation(p_controller uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare e atum_private.cloud_enrollments; ex uuid; policy_saved boolean:=false;
begin
  if p_input is not null and jsonb_typeof(p_input)='object'
      and coalesce(p_input->>'executorId','') ~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$' then
    ex:=(p_input->>'executorId')::uuid;
    select * into e from atum_private.cloud_enrollments
      where executor=ex and controller=p_controller and kind='cloud';
    if found and atum_private.cloud_owner_serial(e.owner) then
      select exists(select 1 from atum_private.matrix_execution_policies p
        where p.owner=e.owner and p.agent=e.agent) into policy_saved;
      if policy_saved then
        perform pg_advisory_xact_lock_shared(hashtextextended('atum.answering:'||e.agent::text,0));
      end if;
    end if;
  end if;
  return atum.cloud_controller_invocation_pre_0224(p_controller,p_input);
end $$;

create function atum.matrix_agent_set_answering_mode(p_owner uuid,p_agent uuid,p_mode text,p_expected text)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
  perform pg_advisory_xact_lock(hashtextextended('atum.answering:'||p_agent::text,0));
  if exists(select 1 from atum_private.matrix_execution_policies p where p.owner=p_owner and p.agent=p_agent) then
    raise exception 'matrix_denied' using detail='upgrade_required';
  end if;
  return atum_private.matrix_agent_set_answering_mode_pre_0224(p_owner,p_agent,p_mode,p_expected);
end $$;

create function atum.matrix_execution_status(p_owner uuid,p_agent uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare policy jsonb; l atum_private.matrix_executor_leases; desired record; i record;
  v_now timestamptz:=clock_timestamp(); current_destination text; desired_destination text;
  state text; destinations jsonb:='{}'::jsonb; disabled text[]; busy boolean:=false;
  entry jsonb;
begin
  policy:=atum_private.matrix_execution_policy_snapshot(p_owner,p_agent);
  select coalesce(array_agg(value),array[]::text[]) into disabled
    from jsonb_array_elements_text(policy->'disabled');
  select * into l from atum_private.matrix_executor_leases
    where owner=p_owner and agent=p_agent and expires_at>v_now;
  if found then
    current_destination:=atum_private.matrix_execution_destination(p_owner,p_agent,l.executor);
    if current_destination is null then
      delete from atum_private.matrix_executor_leases where agent=p_agent and token=l.token;
      delete from atum_private.cloud_file_lease_attestations where agent=p_agent and lease_token=l.token;
    else
      busy:=atum_private.matrix_cloud_holder_busy(p_agent,l.executor,l.token);
    end if;
  end if;
  if current_destination is not null and busy then desired_destination:=current_destination;
  else select d.destination into desired_destination from atum_private.matrix_execution_desired(p_owner,p_agent) d; end if;
  if current_destination is not null and desired_destination is null and not busy then
    if cardinality(disabled)=jsonb_array_length(policy->'order') or current_destination=any(disabled) then
      delete from atum_private.matrix_executor_leases where agent=p_agent and token=l.token;
      delete from atum_private.cloud_file_lease_attestations where agent=p_agent and lease_token=l.token;
      current_destination:=null;
    else
      -- An enabled holder whose eligibility just went stale keeps its finite
      -- existing term; it is still the only authority until renewal/expiry.
      desired_destination:=current_destination;
    end if;
  end if;
  if current_destination is not null then
    state:=case when desired_destination is not null and desired_destination<>current_destination then 'yielding' else 'working' end;
  elsif cardinality(disabled)=jsonb_array_length(policy->'order') then state:='paused';
  elsif desired_destination is not null then state:='idle';
  else state:='unavailable'; end if;

  for i in select * from atum_private.matrix_execution_inventory(p_owner,p_agent) loop
    if i.destination=current_destination then
      entry:=case when state='yielding'
        then jsonb_build_object('state','yielding','reason','higher_priority','observedAt',floor(extract(epoch from i.observed_at)*1000))
        else jsonb_build_object('state','working','observedAt',floor(extract(epoch from i.observed_at)*1000)) end;
    elsif i.destination=any(disabled) then
      entry:=jsonb_build_object('state','disabled','reason','owner_disabled','observedAt',floor(extract(epoch from i.observed_at)*1000));
    elsif i.eligible and i.stable then
      entry:=jsonb_build_object('state',case when i.activity='busy' then 'busy' else 'ready' end,
        'observedAt',floor(extract(epoch from i.observed_at)*1000))
        || case when i.activity='busy' then '{"reason":"busy"}'::jsonb else '{}'::jsonb end;
    else
      entry:=jsonb_build_object('state',i.unavailable_state,'reason',i.unavailable_reason,
        'observedAt',floor(extract(epoch from i.observed_at)*1000));
    end if;
    destinations:=destinations||jsonb_build_object(i.destination,entry);
  end loop;
  return jsonb_build_object('profile','atum.execution-status/1','agentPrincipal',p_agent,
    'policyRevision',(policy->>'revision')::bigint,'asOf',floor(extract(epoch from v_now)*1000),
    'state',state,'current',current_destination,'desired',desired_destination,
    'order',policy->'order','disabled',policy->'disabled','destinations',destinations);
end $$;

revoke all on function
  atum_private.matrix_execution_destination(uuid,uuid,uuid),
  atum_private.matrix_execution_inventory(uuid,uuid),
  atum_private.matrix_execution_policy_snapshot(uuid,uuid),
  atum_private.matrix_execution_desired(uuid,uuid),
  atum_private.matrix_execution_policy_lease_gate(uuid,uuid,uuid,jsonb,jsonb),
  atum_private.matrix_execution_policy_invocation_guard(uuid,jsonb,boolean),
  atum_private.matrix_invocation_selected(uuid,jsonb,boolean),
  atum_private.matrix_invocation_selected_pre_0224(uuid,jsonb,boolean),
  atum_private.matrix_executor_lease_pre_0224(uuid,jsonb),
  atum_private.cloud_controller_lease_pre_0224(uuid,jsonb),
  atum.cloud_controller_invocation_pre_0224(uuid,jsonb),
  atum_private.matrix_agent_set_answering_mode_pre_0224(uuid,uuid,text,text)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
revoke all on function
  atum.matrix_execution_policy_read(uuid,uuid),atum.matrix_execution_policy_write(uuid,uuid,jsonb),
  atum.matrix_execution_status(uuid,uuid),atum.matrix_executor_lease(uuid,jsonb),
  atum.cloud_controller_lease(uuid,jsonb),atum.matrix_invocation(uuid,jsonb),
  atum.cloud_controller_invocation(uuid,jsonb),atum.matrix_agent_set_answering_mode(uuid,uuid,text,text)
  from public,anon,authenticated,ledger_service,atum_drive_ingress;
grant execute on function
  atum.matrix_execution_policy_read(uuid,uuid),atum.matrix_execution_policy_write(uuid,uuid,jsonb),
  atum.matrix_execution_status(uuid,uuid),atum.matrix_executor_lease(uuid,jsonb),
  atum.cloud_controller_lease(uuid,jsonb),atum.matrix_invocation(uuid,jsonb),
  atum.cloud_controller_invocation(uuid,jsonb),atum.matrix_agent_set_answering_mode(uuid,uuid,text,text)
  to service_role;

commit;
