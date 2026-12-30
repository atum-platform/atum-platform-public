-- Rollback of 0238_r5_platform_hardening.sql.  Run once, in one transaction:
--   psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -1 -f supabase/rollbacks/0238_r5_platform_hardening.down.sql
-- It restores, verbatim, the six bodies 0238 replaced, as production has them: 0235's inventory and lease gate,
-- 0224's desired and policy write, 0222's cloud invocation body and 0181's occurrence completion,
-- unschedules atum-cloud-watchdog, and drops what 0238 added: the failover policy row, the watchdog's holds, the
-- lease-attempt streak column and its trigger, the outbox index the watchdog reads through, and the helper and public
-- functions (the watchdog, the off switch,
-- the outcome-aware settle and its helpers).  With them comes the old behaviour: a destination that has just become
-- eligible is desired at once, answering_mode is forced to 'cloud' by a policy write, a lapsed cloud-first agent is
-- routed to a Mac, and every completed turn is charged whatever its outcome (a failed or uncertain turn that 0238
-- released stays released; nothing already settled is reopened or recharged).
-- It KEEPS two audit artifacts so no record is lost: atum_private.matrix_watchdog_events and
-- atum.cloud_admission_reservations.settled_outcome (the up migration accepts both already present).
-- No lease, policy, reservation or ledger row is changed.  It refuses unless every one of the six bodies is exactly
-- 0238's (or already the predecessor, so a repeated rollback is a no-op), by md5 of source, so a later change to any of
-- them is never silently overwritten.
begin;
set local lock_timeout = '5s';

do $$
begin
  -- A missing function reads as null; null is in neither list, so it refuses too.
  if coalesce(md5((select prosrc from pg_proc where oid = to_regprocedure('atum_private.matrix_execution_inventory(uuid,uuid)')))
      not in ('ffdff58ae63037d7163a5d34546ffcd0', '6bbd02ebc9172e12562a7906d379fc78') or
    md5((select prosrc from pg_proc where oid = to_regprocedure('atum_private.matrix_execution_desired(uuid,uuid)')))
      not in ('6794e4688d01e702557ac5ea52fb2f4e', '9f4e454a44b4253912597828690a3d38') or
    md5((select prosrc from pg_proc where oid = to_regprocedure('atum_private.matrix_execution_policy_lease_gate(uuid,uuid,uuid,jsonb,jsonb)')))
      not in ('1884b0c9d25e33610ba210d91c592549', 'e893a9678cf2a8ebccad30cc3a6215ed') or
    md5((select prosrc from pg_proc where oid = to_regprocedure('atum.matrix_execution_policy_write(uuid,uuid,jsonb)')))
      not in ('566b441c448ce1e49e128df62385fd6d', 'e5969667f99c343aecc5d23b0cbe1621') or
    md5((select prosrc from pg_proc where oid = to_regprocedure('atum.cloud_controller_invocation_pre_0224(uuid,jsonb)')))
      not in ('1943420434d37931ef12e5dcd995f5a3', 'd3f8b91a14756c07cf68d81507a259fe') or
    md5((select prosrc from pg_proc where oid = to_regprocedure('atum_private.cloud_occurrence_complete(uuid,uuid,text,integer)')))
      not in ('41b50febfb2db75210a2d767238d6b4d', 'b5cebfd1e16465faf5e6e5b1f3eba755'), true) then
    raise exception 'unsafe_0238_rollback: a body 0238 replaced is neither 0238''s nor its predecessor';
  end if;
end $$;

-- atum_private.matrix_execution_inventory(uuid,uuid), verbatim.
create or replace function atum_private.matrix_execution_inventory(p_owner uuid,p_agent uuid)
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
  destination:='cloud'; executor:=c.executor;
  eligible:=c.executor is not null and c.enrollment_state='active' and c.trust='trusted'
    and coalesce(c.controller_active,false) and atum_private.matrix_executor_serving(c.executor_state,c.session_id,c.expires_at,c.executor_updated,v_now)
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
    when not coalesce(c.controller_active,false) or not atum_private.matrix_executor_serving(c.executor_state,c.session_id,c.expires_at,c.executor_updated,v_now)
      or c.attempted_at is null or c.attempted_at<=v_now-interval '60 seconds' then 'server_down'
    when access->>'effective'='none' and access->>'reason' in ('entitlement_required','consent_required')
      then access->>'reason'
    when access->>'effective'='none' then 'entitlement_required'
    when not atum_private.cloud_consent_current(p_owner,'cloud',c.disclosure_version) then 'consent_required'
    else 'upgrade_required' end;
  return next;

  for d in
    select ds.device_service_id,ds.created_at,x.id executor,x.state executor_state,x.session_id,x.expires_at,
      x.updated_at executor_updated,t.attempted_at
    from atum_private.device_services ds
    left join lateral (
      select lx.* from atum.matrix_executors lx
      where lx.owner=p_owner and lx.agent=p_agent and lx.kind='local'
        and lx.host_device=ds.matrix_device_id
      order by atum_private.matrix_executor_serving(lx.state,lx.session_id,lx.expires_at,lx.updated_at,v_now) desc,lx.updated_at desc,lx.id limit 1
    ) x on true
    left join atum_private.matrix_lease_attempts t on t.executor=x.id
    where ds.owner_principal=p_owner and ds.state='active'
    order by ds.created_at,ds.device_service_id
  loop
    destination:='mac:'||d.device_service_id::text; executor:=d.executor;
    eligible:=d.executor is not null and atum_private.matrix_executor_serving(d.executor_state,d.session_id,d.expires_at,d.executor_updated,v_now)
      and d.attempted_at>v_now-interval '60 seconds';
    stable:=coalesce(eligible,false);
    activity:=case when l.executor=d.executor and atum_private.matrix_cloud_holder_busy(p_agent,d.executor,l.token)
      then 'working' when exists(select 1 from atum.matrix_invocations mi
        where mi.agent=p_agent and mi.executor=d.executor and mi.expires_at>v_now
          and (mi.state in ('claimed','dispatched') or mi.state='completed' and mi.published_event is null))
      then 'busy' else 'idle' end;
    observed_at:=least(v_now,coalesce(d.attempted_at,d.created_at,v_now));
    unavailable_state:='offline';
    unavailable_reason:=case when d.executor is not null and (not atum_private.matrix_executor_serving(d.executor_state,d.session_id,d.expires_at,d.executor_updated,v_now)
      or d.attempted_at is not null) then 'stale' else 'not_present' end;
    return next;
  end loop;
end $$;

-- atum_private.matrix_execution_desired(uuid,uuid), verbatim.
create or replace function atum_private.matrix_execution_desired(p_owner uuid,p_agent uuid)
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

-- atum_private.matrix_execution_policy_lease_gate(uuid,uuid,uuid,jsonb,jsonb), verbatim.
create or replace function atum_private.matrix_execution_policy_lease_gate(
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
    -- 0235: a busy holder keeps its term, whatever made its destination go away.  The term ends
    -- at its own expiry, by release, or when the withdrawn executor's trigger (0153) fires.
    select * into l from atum_private.matrix_executor_leases
      where owner=p_owner and agent=p_agent and expires_at>v_now for update;
    if l.executor=p_executor and atum_private.matrix_cloud_holder_busy(p_agent,p_executor,l.token) then
      return jsonb_build_object('held',false,'reason','not_eligible');
    end if;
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
  -- 0235: matrix_execution_status used to delete a lease whose holder had no destination left.
  -- That cleanup lives here, in a write path, and only for a holder that is not busy.
  if l.executor is not null and l.executor<>p_executor
      and atum_private.matrix_execution_destination(p_owner,p_agent,l.executor) is null
      and not atum_private.matrix_cloud_holder_busy(p_agent,l.executor,l.token) then
    delete from atum_private.matrix_executor_leases where agent=p_agent and token=l.token;
    delete from atum_private.cloud_file_lease_attestations where agent=p_agent and lease_token=l.token;
    l:=null;
  end if;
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

-- atum.matrix_execution_policy_write(uuid,uuid,jsonb), verbatim.
create or replace function atum.matrix_execution_policy_write(p_owner uuid,p_agent uuid,p_input jsonb)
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

-- atum.cloud_controller_invocation_pre_0224(uuid,jsonb), verbatim.
create or replace function atum.cloud_controller_invocation_pre_0224(p_controller uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare e atum_private.cloud_enrollments; r jsonb; b jsonb; raw bytea; token text; token_digest text; key text; subject jsonb;
  grant_expiry timestamptz; access jsonb; policy atum_private.cloud_dispatch_policy; receipts jsonb; v_reservation uuid; v_invocation uuid;
  effective_input jsonb:=p_input; existing_task jsonb;
  task_call boolean:=p_input ? 'task'; capability text;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object' or p_input->'protocol'<>'3'::jsonb
    or p_input->>'operation' not in ('claim','dispatch','complete','published')
    or coalesce(p_input->>'executorId','') !~ '^[0-9a-fA-F-]{36}$'
    or exists(select 1 from jsonb_object_keys(p_input) k where k not in
      ('operation','executorId','roomId','eventId','requestHash','senderDevice','protocol','admission','leaseToken','invocationId','publishedEvent','outcome','usage','task'))
  then raise exception 'matrix_invalid'; end if;
  if p_input->>'operation'='complete' and (p_input->>'outcome' not in ('answered','stopped','failed','uncertain')
      or jsonb_typeof(p_input->'usage')<>'object' or coalesce((p_input->'usage'->>'computeSeconds')::integer,-1)<0
      or exists(select 1 from jsonb_object_keys(p_input->'usage') k where k<>'computeSeconds')) then raise exception 'matrix_invalid'; end if;
  if not atum_private.cloud_owner_serial((select owner from atum_private.cloud_enrollments where executor=(p_input->>'executorId')::uuid and controller=p_controller)) then raise exception 'matrix_denied' using detail='not_eligible'; end if;
  select * into e from atum_private.cloud_enrollments where executor=(p_input->>'executorId')::uuid and controller=p_controller for update;
  if not found or e.kind<>'cloud' or e.state<>'active' or e.trust<>'trusted' then raise exception 'matrix_denied' using detail='not_eligible'; end if;
  -- Agent Home commits a previously dispatched item by invocation id and does not
  -- duplicate the task envelope. Recover it only from that exact durable row; new
  -- claims and dispatches must still present the authenticated Matrix binding.
  if not task_call and p_input->>'operation' in ('complete','published') then
    select i.task_binding into existing_task from atum.matrix_invocations i
      where i.owner=e.owner and i.agent=e.agent and i.room=p_input->>'roomId'
        and i.event=p_input->>'eventId' and i.fence=(p_input->>'invocationId')::uuid;
    if existing_task is not null then
      effective_input:=p_input||jsonb_build_object('task',existing_task);
      task_call:=true;
    end if;
  end if;
  access:=atum.cloud_entitlement(e.owner);
  if access->>'effective'='none' then raise exception 'matrix_denied' using detail=coalesce(access->>'reason','entitlement_required'); end if;
  if not atum_private.cloud_consent_current(e.owner,e.kind,e.disclosure_version) then raise exception 'matrix_denied' using detail='consent_required'; end if;
  if p_input->>'operation' in ('claim','dispatch') and exists(select 1 from atum_private.cloud_turn_stops s
    where s.owner=e.owner and s.agent=e.agent and s.room=p_input->>'roomId' and s.event=p_input->>'eventId') then
    raise exception 'matrix_denied' using detail='stopped'; end if;
  if p_input->>'operation'='dispatch' then
    select * into policy from atum_private.cloud_dispatch_policy where singleton and active for share;
    if not found then raise exception 'matrix_denied' using detail='capacity_unavailable'; end if;
  end if;
  if task_call then
    r:=atum_private.matrix_agent_task_invocation(e.owner,(effective_input-'protocol'-'outcome'-'usage')||jsonb_build_object('protocol',2),true);
    capability:='agent-task';
  else
    r:=atum_private.matrix_invocation_selected(e.owner,(p_input-'protocol'-'outcome'-'usage')||jsonb_build_object('protocol',2),true);
    capability:='cloud-hermes-turn';
  end if;
  if r ? '_cloudError' then return r; end if;
  if p_input->>'operation'='complete' then
    v_invocation:=(r->>'invocationId')::uuid;
    select g.reservation into v_reservation from atum_private.cloud_model_grants g where g.invocation=v_invocation for update;
    if v_reservation is null then raise exception 'matrix_denied' using detail='reservation_missing'; end if;
    select coalesce(jsonb_agg(jsonb_build_object('requestKey',request_key,'chargedMicroProtons',charged_micro_protons) order by request_key),'[]'::jsonb)
      into receipts from atum.cloud_admission_model_calls where reservation=v_reservation;
    perform atum.cloud_admission_settle(v_reservation,'complete:'||v_invocation::text,receipts,(p_input->'usage'->>'computeSeconds')::integer);
    insert into atum_private.cloud_invocation_outcomes(invocation,outcome,compute_seconds)
      values(v_invocation,p_input->>'outcome',(p_input->'usage'->>'computeSeconds')::integer)
      on conflict(invocation) do nothing;
    return (r-'capability') || jsonb_build_object('capability',capability,'outcome',p_input->>'outcome');
  end if;
  if p_input->>'operation'<>'dispatch' then return (r-'capability') || jsonb_build_object('capability',capability); end if;
  subject:=case when task_call then jsonb_build_object('kind','agent-task','taskId',effective_input->'task'->>'task_id')
    else jsonb_build_object('kind','turn','roomId',p_input->>'roomId','eventId',p_input->>'eventId') end;
  key:=case when task_call then 'agent-task:'||(effective_input->'task'->>'task_id')||':'||e.agent::text
    else 'turn:'||(p_input->>'roomId')||':'||(p_input->>'eventId')||':'||e.agent::text end;
  b:=atum.cloud_admission_reserve(e.owner,e.agent,subject,key,policy.model_ceiling_micro_protons,policy.compute_seconds);
  if b->>'state'<>'reserved' then raise exception 'matrix_denied' using detail=coalesce(b->>'reason','budget_exhausted'); end if;
  raw:=extensions.gen_random_bytes(32);
  token:=replace(translate(encode(raw,'base64'),'+/','-_'),'=','');
  token_digest:=encode(extensions.digest(token,'sha256'),'hex');
  grant_expiry:=to_timestamp((r->>'expiresAt')::bigint/1000.0);
  insert into atum_private.cloud_model_grants(token_digest,owner,agent,enrollment,executor,controller,invocation,reservation,lease_token,aliases,ceiling_micro_protons,funding,expires_at)
    values(token_digest,e.owner,e.agent,e.id,e.executor,e.controller,(r->>'invocationId')::uuid,(b->>'reservationId')::uuid,(p_input->>'leaseToken')::uuid,
      policy.aliases,(b->>'ceilingMicroProtons')::bigint,b->>'funding',grant_expiry);
  return (r-'capability') || jsonb_build_object('capability',capability,
    'grants',jsonb_build_object('model',jsonb_build_object('token',token,'expiresAt',(r->>'expiresAt')::bigint,'aliases',policy.aliases,
      'ceilingMicroProtons',(b->>'ceilingMicroProtons')::bigint,'funding',b->>'funding')),
    'budget',jsonb_build_object('reservationId',b->>'reservationId','funding',b->>'funding','ceilingMicroProtons',(b->>'ceilingMicroProtons')::bigint,
      'computeSeconds',(b->>'computeSeconds')::integer,'firstAdmission',(b->>'firstAdmission')::boolean));
end $$;

-- atum_private.cloud_occurrence_complete(uuid,uuid,text,integer), verbatim.
create or replace function atum_private.cloud_occurrence_complete(p_agent uuid,p_occurrence uuid,p_outcome text,p_compute integer) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare o atum_private.cloud_occurrences; receipts jsonb; v_transaction uuid;
begin
  if p_outcome is null or p_outcome not in ('answered','stopped','failed','uncertain') or p_compute is null or p_compute not between 0 and 86400
    then raise exception 'matrix_invalid' using detail='invalid'; end if;
  select * into o from atum_private.cloud_occurrences where agent=p_agent and id=p_occurrence for update;
  if not found then raise exception 'matrix_not_found'; end if;
  if o.state='completed' then return atum_private.cloud_occurrence_json(o); end if;
  if o.state<>'dispatched' then raise exception 'matrix_denied' using detail='wrong_state'; end if;
  select coalesce(jsonb_agg(jsonb_build_object('requestKey',request_key,'chargedMicroProtons',charged_micro_protons) order by request_key),'[]'::jsonb)
    into receipts from atum.cloud_admission_model_calls where reservation=o.reservation;
  perform atum.cloud_admission_settle(o.reservation,'complete:'||o.id::text,receipts,p_compute);
  insert into atum_private.cloud_invocation_outcomes(invocation,outcome,compute_seconds) values(o.id,p_outcome,p_compute)
    on conflict(invocation) do nothing;
  update atum.matrix_invocations set state='completed',transaction_id=coalesce(transaction_id,gen_random_uuid())
    where fence=o.id and agent=o.agent returning transaction_id into v_transaction;
  if v_transaction is null then raise exception 'matrix_denied' using detail='wrong_state'; end if;
  update atum_private.cloud_occurrences set state='completed',outcome=p_outcome,transaction_id=v_transaction,updated_at=clock_timestamp()
    where id=o.id returning * into o;
  return atum_private.cloud_occurrence_json(o);
end $$;

-- Drop what 0238 added.  The trigger goes before its column.
do $$
declare v_job bigint;
begin
  if exists(select 1 from pg_extension where extname = 'pg_cron') then
    select jobid into v_job from cron.job where jobname = 'atum-cloud-watchdog' limit 1;
    if v_job is not null then perform cron.unschedule(v_job); end if;
  end if;
end $$;
drop trigger if exists matrix_lease_attempts_streak on atum_private.matrix_lease_attempts;
alter table atum_private.matrix_lease_attempts drop column if exists eligible_since;
drop index if exists atum_private.cloud_agent_outbox_agent_recent;
drop function if exists atum.matrix_execution_policy_off(uuid,uuid,jsonb);
drop function if exists atum.cloud_watchdog_run(boolean);
drop function if exists atum_private.cloud_watchdog_release_turn(uuid,uuid);
drop function if exists atum_private.cloud_holder_idle_since(uuid,uuid,uuid);
drop function if exists atum_private.cloud_admission_settle_outcome(uuid,text,jsonb,integer,text);
drop function if exists atum_private.cloud_answer_published(uuid);
drop function if exists atum_private.matrix_policy_answering_sync(uuid,uuid);
drop function if exists atum_private.matrix_cloud_turn_in_flight(uuid,timestamptz);
drop function if exists atum_private.cloud_outcome_undelivered(text);
drop function if exists atum_private.matrix_execution_lapse(uuid,uuid,jsonb,boolean);
drop function if exists atum_private.matrix_policy_cloud_first(uuid,uuid);
drop function if exists atum_private.matrix_watchdog_held(uuid,text,timestamptz);
drop function if exists atum_private.matrix_execution_dwelled(uuid,timestamptz);
drop function if exists atum_private.matrix_lease_attempts_streak();
drop table if exists atum_private.matrix_watchdog_holds;
drop table if exists atum_private.matrix_failover_policy;

commit;
