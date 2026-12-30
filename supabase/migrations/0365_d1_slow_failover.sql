-- D1 slow failover, owner fallback order and observe-first scheduling.
--
-- pg_cron is the established platform recovery worker. It invokes one private,
-- platform-time sweep every minute. Each agent defaults to observe, so eligible
-- decisions are durable facts but do not create moves until explicitly enabled.
begin;
set local lock_timeout='10s';

do $guard$
begin
  if to_regprocedure('atum.agent_home_failover_sweep(integer)') is not null
    or to_regclass('atum_private.agent_home_failover_observations') is not null then
    raise exception '0365 apply refused: already applied or partial state';
  end if;
  if to_regclass('atum_private.agent_home_policies') is null
    or to_regclass('atum_private.matrix_execution_policies') is null
    or to_regclass('atum_private.agent_sweep_state') is null
    or to_regprocedure('atum.agent_home_archive_import_prepare(uuid,uuid,uuid)') is null
    or to_regprocedure('atum.agent_home_owner_move_request(uuid,uuid,jsonb)') is null
    or to_regprocedure('atum.agent_home_cloud_standing(uuid,text,uuid)') is null then
    raise exception '0365 refused: apply execution policy, D1 home and 0364 first';
  end if;
end
$guard$;

alter table atum_private.agent_home_policies
  add column failover_mode text not null default 'observe'
    check(failover_mode in ('observe','on'));

alter table atum_private.agent_home_owner_requests
  drop constraint agent_home_owner_requests_operation_check;
alter table atum_private.agent_home_owner_requests
  add constraint agent_home_owner_requests_operation_check
    check(operation in ('request','cancel','model_choice','fallback_order'));

create table atum_private.agent_home_failover_observations(
  id bigint generated always as identity primary key,
  home_id uuid not null references atum_private.agent_home_placements(home_id) on delete restrict,
  owner_principal uuid not null references atum.principals(id) on delete restrict,
  agent_principal uuid not null references atum.principals(id) on delete restrict,
  home_epoch bigint not null check(home_epoch between 1 and 9007199254740991),
  placement_revision bigint not null check(placement_revision between 1 and 9007199254740991),
  source_kind text not null check(source_kind in ('cloud','mac')),
  source_device_service_id uuid references atum_private.device_services(device_service_id) on delete restrict,
  target_kind text not null check(target_kind in ('cloud','mac')),
  target_device_service_id uuid references atum_private.device_services(device_service_id) on delete restrict,
  mode text not null check(mode in ('observe','on')),
  action text not null check(action in ('would_move','move_created','idempotent_replay')),
  pending_basis text not null check(pending_basis in ('queue','occurrence','sweep_due')),
  archive_generation bigint not null check(archive_generation between 1 and 9007199254740991),
  source_stale_since timestamptz not null,
  move_id uuid references atum_private.agent_home_moves(move_id) on delete restrict,
  first_observed_at timestamptz not null default clock_timestamp(),
  last_observed_at timestamptz not null default clock_timestamp(),
  observation_count bigint not null default 1 check(observation_count between 1 and 9007199254740991),
  check((source_kind='cloud')=(source_device_service_id is null)),
  check((target_kind='cloud')=(target_device_service_id is null))
);
create unique index agent_home_failover_observation_cas
  on atum_private.agent_home_failover_observations(home_id,home_epoch,placement_revision,
    target_kind,coalesce(target_device_service_id,'00000000-0000-0000-0000-000000000000'::uuid));
alter table atum_private.agent_home_failover_observations enable row level security;
revoke all on atum_private.agent_home_failover_observations
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

create function atum_private.agent_home_fallback_order_from_execution(
  p_owner uuid,p_agent uuid,p_never_cloud boolean
) returns jsonb language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $fn$
declare
  policy atum_private.matrix_execution_policies;
  result jsonb;
begin
  select * into policy from atum_private.matrix_execution_policies
    where owner=p_owner and agent=p_agent;
  if not found then return null; end if;
  select coalesce(jsonb_agg(case
      when item.destination='cloud' then jsonb_build_object('kind','cloud','enabled',
        not p_never_cloud and not item.destination=any(policy.disabled))
      else jsonb_build_object('kind','mac','deviceServiceId',substr(item.destination,5)::uuid,
        'enabled',not item.destination=any(policy.disabled)) end order by item.ordinality),'[]'::jsonb)
    into result
  from unnest(policy.destination_order) with ordinality item(destination,ordinality)
  where item.destination='cloud' or item.destination ~ '^mac:[0-9a-f-]{36}$'
    and exists(select 1 from atum_private.device_services device
      where device.device_service_id=substr(item.destination,5)::uuid
        and device.owner_principal=p_owner and device.state='active');
  if not exists(select 1 from jsonb_array_elements(result) entry where entry->>'kind'='cloud') then
    result:=result||jsonb_build_array(jsonb_build_object('kind','cloud','enabled',not p_never_cloud));
  end if;
  return result;
end
$fn$;

create function atum_private.agent_home_fallback_order_backfill() returns bigint
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare
  row record;
  desired jsonb;
  v_revision bigint;
  changed bigint:=0;
begin
  for row in
    select policy.* from atum_private.agent_home_policies policy
    join atum_private.matrix_execution_policies execution
      on execution.owner=policy.owner_principal and execution.agent=policy.agent_principal
    order by policy.owner_principal,policy.agent_principal
    for update of policy
  loop
    desired:=atum_private.agent_home_fallback_order_from_execution(
      row.owner_principal,row.agent_principal,row.never_run_in_cloud);
    if desired is not null and row.fallback_order is distinct from desired then
      select greatest(row.revision,placement.policy_revision)+1 into v_revision
      from atum_private.agent_home_placements placement
      where placement.owner_principal=row.owner_principal
        and placement.agent_principal=row.agent_principal for update;
      if v_revision is null then v_revision:=row.revision+1; end if;
      update atum_private.agent_home_policies set fallback_order=desired,
        revision=v_revision,updated_at=clock_timestamp()
        where owner_principal=row.owner_principal and agent_principal=row.agent_principal;
      update atum_private.agent_home_placements set policy_revision=v_revision,
        updated_at=clock_timestamp()
        where owner_principal=row.owner_principal and agent_principal=row.agent_principal;
      changed:=changed+1;
    end if;
  end loop;
  return changed;
end
$fn$;

select atum_private.agent_home_fallback_order_backfill();

create function atum.agent_home_owner_fallback_order(
  p_owner uuid,p_agent uuid,p_input jsonb
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare
  p atum_private.agent_home_placements;
  policy atum_private.agent_home_policies;
  prior jsonb;
  result jsonb;
  item jsonb;
  normalized jsonb;
  seen text[]:=array[]::text[];
  destination text;
  v_key uuid;
  v_hash text;
  v_expected bigint;
  v_revision bigint;
begin
  if p_input is null or not atum_private.json_keys_exact(p_input,
      array['operation','requestId','idempotencyKey','expectedPolicyRevision','fallbackOrder'])
    or p_input->>'operation'<>'fallback_order'
    or not atum_private.json_uuid(p_input->'requestId')
    or not atum_private.json_uuid(p_input->'idempotencyKey')
    or atum_private.json_int(p_input->'expectedPolicyRevision',1,9007199254740991) is null
    or jsonb_typeof(p_input->'fallbackOrder')<>'array'
    or jsonb_array_length(p_input->'fallbackOrder') not between 1 and 65 then
    raise exception 'agent_home_invalid' using errcode='22023';
  end if;
  v_key:=(p_input->>'idempotencyKey')::uuid;
  v_hash:=atum_private.agent_home_owner_effect_hash(p_input);
  v_expected:=(p_input->>'expectedPolicyRevision')::bigint;
  prior:=atum_private.agent_home_owner_request_replay(
    p_owner,p_agent,'fallback_order',v_key,v_hash);
  if prior is not null then
    if prior ? '_conflict' then
      return jsonb_build_object('outcome','refused','reason','idempotency_conflict');
    end if;
    return case when prior->>'outcome'='applied'
      then jsonb_set(prior,'{outcome}','"replay"'::jsonb) else prior end;
  end if;
  normalized:='[]'::jsonb;
  for item in select value from jsonb_array_elements(p_input->'fallbackOrder')
  loop
    if jsonb_typeof(item)<>'object' or jsonb_typeof(item->'enabled')<>'boolean' then
      return jsonb_build_object('outcome','refused','reason','unknown_destination');
    end if;
    if item->>'kind'='cloud' then
      if not atum_private.json_keys_exact(item,array['kind','enabled']) then
        return jsonb_build_object('outcome','refused','reason','unknown_destination');
      end if;
      destination:='cloud';
    elsif item->>'kind'='mac' then
      if not atum_private.json_keys_exact(item,array['kind','deviceServiceId','enabled'])
        or not atum_private.json_uuid(item->'deviceServiceId')
        or not exists(select 1 from atum_private.device_services device
          where device.device_service_id=(item->>'deviceServiceId')::uuid
            and device.owner_principal=p_owner and device.state='active') then
        return jsonb_build_object('outcome','refused','reason','unknown_destination');
      end if;
      destination:='mac:'||(item->>'deviceServiceId');
    else
      return jsonb_build_object('outcome','refused','reason','unknown_destination');
    end if;
    if destination=any(seen) then
      return jsonb_build_object('outcome','refused','reason','unknown_destination');
    end if;
    seen:=array_append(seen,destination);
    normalized:=normalized||jsonb_build_array(item);
  end loop;
  select * into p from atum_private.agent_home_placements
    where owner_principal=p_owner and agent_principal=p_agent for update;
  if not found then p:=atum_private.agent_home_ensure(p_owner,p_agent); end if;
  select * into policy from atum_private.agent_home_policies
    where owner_principal=p_owner and agent_principal=p_agent for update;
  if policy.revision<>v_expected or p.policy_revision<>v_expected then
    result:=jsonb_build_object('outcome','refused','reason','stale_policy');
  else
    v_revision:=v_expected+1;
    update atum_private.agent_home_policies set fallback_order=normalized,
      revision=v_revision,updated_at=clock_timestamp()
      where agent_principal=p_agent returning * into policy;
    update atum_private.agent_home_placements set policy_revision=v_revision,
      updated_at=clock_timestamp() where home_id=p.home_id;
    result:=jsonb_build_object('outcome','applied','policyRevision',v_revision,
      'fallbackOrder',policy.fallback_order);
  end if;
  insert into atum_private.agent_home_owner_requests(owner_principal,agent_principal,
    operation,idempotency_key,request_hash,result)
  values(p_owner,p_agent,'fallback_order',v_key,v_hash,result);
  return result;
end
$fn$;

create function atum_private.agent_home_failover_pending_basis(p_agent uuid)
returns text language sql stable security definer set search_path=pg_catalog,pg_temp as $fn$
  select case
    when exists(select 1 from atum_private.cloud_agent_queue queue
      where queue.agent_principal=p_agent and queue.state in ('queued','taken')) then 'queue'
    when exists(select 1 from atum_private.cloud_occurrences occurrence
      where occurrence.agent=p_agent and occurrence.state in ('claimed','dispatched')
        and occurrence.occurrence_at_ms<=floor(extract(epoch from clock_timestamp())*1000)::bigint) then 'occurrence'
    when exists(select 1 from atum_private.agent_sweep_state sweep
      where sweep.agent=p_agent and sweep.enabled and sweep.next_due_at<=clock_timestamp()) then 'sweep_due'
  end
$fn$;

create function atum_private.agent_home_failover_destination_eligible(
  p atum_private.agent_home_placements,
  policy atum_private.agent_home_policies,
  destination jsonb
) returns boolean language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $fn$
declare v_device uuid;
begin
  if destination->>'kind'='cloud' then
    if p.location_kind='cloud' or policy.never_run_in_cloud then return false; end if;
    return exists(select 1 from atum_private.cloud_enrollments enrollment
      join atum.matrix_executors executor on executor.id=enrollment.executor
        and executor.owner=enrollment.owner and executor.agent=enrollment.agent
      join atum_private.cloud_controllers controller on controller.id=enrollment.controller
      where enrollment.owner=p.owner_principal and enrollment.agent=p.agent_principal
        and enrollment.kind='cloud' and enrollment.state='active' and enrollment.trust='trusted'
        and executor.state='active' and executor.expires_at>clock_timestamp()
        and controller.active);
  end if;
  if destination->>'kind'<>'mac' or not atum_private.json_uuid(destination->'deviceServiceId') then
    return false;
  end if;
  v_device:=(destination->>'deviceServiceId')::uuid;
  if p.location_kind='mac' and p.location_device_service_id=v_device then return false; end if;
  if not exists(select 1 from atum_private.device_services device
      where device.device_service_id=v_device and device.owner_principal=p.owner_principal
        and device.state='active') then return false; end if;
  return exists(select 1 from atum_private.agent_home_connection_catalogs catalog
      where catalog.owner_principal=p.owner_principal and catalog.agent_principal=p.agent_principal
        and catalog.device_service_id=v_device and catalog.home_id=p.home_id
        and catalog.effective_fresh_until_platform>clock_timestamp()
        and jsonb_array_length(catalog.connections)>0
        and exists(select 1 from atum.matrix_executors executor
          join atum_private.device_services device on device.device_service_id=v_device
            and device.matrix_device_id in (executor.host_device,executor.device)
          where executor.owner=p.owner_principal and executor.agent=p.agent_principal
            and executor.kind='local' and executor.state in ('active','rotating')
            and executor.expires_at>clock_timestamp()))
    or exists(select 1 from atum_private.agent_home_readiness readiness
      where readiness.home_id=p.home_id and readiness.location_kind='mac'
        and readiness.location_device_service_id=v_device and readiness.reachable
        and readiness.received_at_platform>clock_timestamp()-interval '5 minutes');
end
$fn$;

create function atum_private.agent_home_failover_next(
  p atum_private.agent_home_placements,
  policy atum_private.agent_home_policies
) returns jsonb language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $fn$
declare
  current_ordinal bigint;
  candidate record;
begin
  select entry.ordinality into current_ordinal
  from jsonb_array_elements(policy.fallback_order) with ordinality entry(value,ordinality)
  where entry.value->>'kind'=p.location_kind
    and (p.location_kind='cloud' or entry.value->>'deviceServiceId'=p.location_device_service_id::text)
  order by entry.ordinality limit 1;
  current_ordinal:=coalesce(current_ordinal,0);
  for candidate in
    select entry.value from jsonb_array_elements(policy.fallback_order) with ordinality entry(value,ordinality)
    where entry.ordinality>current_ordinal and entry.value->>'enabled'='true'
    order by entry.ordinality
  loop
    if atum_private.agent_home_failover_destination_eligible(p,policy,candidate.value) then
      return candidate.value;
    end if;
  end loop;
  return null;
end
$fn$;

create function atum.agent_home_failover_sweep(p_limit integer default 32)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare
  candidate record;
  p atum_private.agent_home_placements;
  policy atum_private.agent_home_policies;
  readiness atum_private.agent_home_readiness;
  checkpoint atum_private.agent_home_checkpoints;
  archive atum_private.agent_home_checkpoint_archives;
  target jsonb;
  pending text;
  stale_since timestamptz;
  v_move uuid;
  v_key uuid;
  v_inserted boolean;
  considered integer:=0;
  eligible integer:=0;
  observed integer:=0;
  created integer:=0;
begin
  if p_limit not between 1 and 256 then raise exception 'agent_home_invalid' using errcode='22023'; end if;
  for candidate in
    select placement.home_id from atum_private.agent_home_placements placement
    join atum_private.agent_home_policies home_policy
      on home_policy.owner_principal=placement.owner_principal
        and home_policy.agent_principal=placement.agent_principal
    where placement.state='active'
    order by placement.updated_at,placement.home_id
    limit p_limit for update of placement skip locked
  loop
    considered:=considered+1;
    select * into p from atum_private.agent_home_placements
      where home_id=candidate.home_id for update;
    select * into policy from atum_private.agent_home_policies
      where owner_principal=p.owner_principal and agent_principal=p.agent_principal for share;
    if p.active_move_id is not null then continue; end if;
    pending:=atum_private.agent_home_failover_pending_basis(p.agent_principal);
    if pending is null then continue; end if;
    select * into readiness from atum_private.agent_home_readiness current_readiness
      where current_readiness.home_id=p.home_id
        and current_readiness.location_kind=p.location_kind
        and current_readiness.location_device_service_id is not distinct from p.location_device_service_id;
    stale_since:=case when found and readiness.home_epoch=p.home_epoch
      then greatest(coalesce(readiness.last_ready_at_platform,p.epoch_committed_at),p.epoch_committed_at)
      else p.epoch_committed_at end;
    if stale_since>clock_timestamp()-policy.failover_delay_ms*interval '1 millisecond' then continue; end if;
    select committed.* into checkpoint
    from atum_private.agent_home_checkpoints committed
    join atum_private.agent_home_checkpoint_archives stored
      on stored.checkpoint_id=committed.checkpoint_id and stored.home_id=committed.home_id
    where committed.home_id=p.home_id and committed.generation=p.selected_generation
      and committed.state='committed' and committed.upload_verified
      and stored.state='ready' and stored.generation=committed.generation
      and stored.manifest_sha256=committed.manifest_sha256
    limit 1;
    if checkpoint.checkpoint_id is null then continue; end if;
    select * into archive from atum_private.agent_home_checkpoint_archives
      where checkpoint_id=checkpoint.checkpoint_id;
    target:=atum_private.agent_home_failover_next(p,policy);
    if target is null then continue; end if;
    eligible:=eligible+1;
    v_key:=md5('atum.agent-home-failover/1:key:'||p.home_id::text||':'||p.home_epoch::text||':'
      ||p.placement_revision::text||':'||target::text)::uuid;
    v_move:=md5('atum.agent-home-failover/1:move:'||p.home_id::text||':'||p.home_epoch::text||':'
      ||p.placement_revision::text||':'||target::text)::uuid;
    v_inserted:=false;
    if policy.failover_mode='on' then
      insert into atum_private.agent_home_moves(move_id,home_id,owner_principal,agent_principal,
        idempotency_key,intent,status,source_kind,source_device_service_id,target_kind,
        target_device_service_id,expected_home_epoch,expected_placement_revision,drain_result,
        drain_acked_at,checkpoint_generation,owner_feature_losses,owner_accept_checkpoint_loss,
        owner_conversation_overrides_cleared,owner_forced_unreachable)
      values(v_move,p.home_id,p.owner_principal,p.agent_principal,v_key,'automatic_failover',
        'ready_to_commit',p.location_kind,p.location_device_service_id,target->>'kind',
        case when target->>'kind'='mac' then (target->>'deviceServiceId')::uuid else null end,
        p.home_epoch,p.placement_revision,'unreachable',clock_timestamp(),p.selected_generation,
        array['changes_since_last_checkpoint_lost'],true,true,true)
      on conflict(home_id,idempotency_key) do nothing returning true into v_inserted;
      if coalesce(v_inserted,false) then
        update atum_private.agent_home_placements set active_move_id=v_move,
          updated_at=clock_timestamp() where home_id=p.home_id and active_move_id is null;
        created:=created+1;
      end if;
    else
      observed:=observed+1;
    end if;
    insert into atum_private.agent_home_failover_observations(home_id,owner_principal,
      agent_principal,home_epoch,placement_revision,source_kind,source_device_service_id,
      target_kind,target_device_service_id,mode,action,pending_basis,archive_generation,
      source_stale_since,move_id)
    values(p.home_id,p.owner_principal,p.agent_principal,p.home_epoch,p.placement_revision,
      p.location_kind,p.location_device_service_id,target->>'kind',
      case when target->>'kind'='mac' then (target->>'deviceServiceId')::uuid else null end,
      policy.failover_mode,case when policy.failover_mode='observe' then 'would_move'
        when coalesce(v_inserted,false) then 'move_created' else 'idempotent_replay' end,
      pending,checkpoint.generation,stale_since,
      case when policy.failover_mode='on' then v_move else null end)
    on conflict(home_id,home_epoch,placement_revision,target_kind,
      (coalesce(target_device_service_id,'00000000-0000-0000-0000-000000000000'::uuid)))
    do update set mode=excluded.mode,action=excluded.action,move_id=excluded.move_id,
      last_observed_at=clock_timestamp(),observation_count=agent_home_failover_observations.observation_count+1;
  end loop;
  return jsonb_build_object('considered',considered,'eligible',eligible,
    'observed',observed,'created',created);
end
$fn$;

-- A verified periodic archive is already portable. Automatic failover therefore
-- prepares the destination import directly, regardless of source kind, and never
-- asks an unreachable source for export/conversion/drain work.
alter function atum.agent_home_archive_import_prepare(uuid,uuid,uuid) set schema atum_private;
alter function atum_private.agent_home_archive_import_prepare(uuid,uuid,uuid)
  rename to agent_home_archive_import_prepare_pre_0365;

create function atum.agent_home_archive_import_prepare(
  p_owner uuid,p_agent uuid,p_move uuid
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare
  p atum_private.agent_home_placements;
  m atum_private.agent_home_moves;
  c atum_private.agent_home_checkpoints;
  a atum_private.agent_home_checkpoint_archives;
  prior atum_private.agent_home_archive_pipeline_messages;
  payload jsonb;
  seed jsonb;
  v_hash text;
  automatic boolean;
begin
  select * into prior from atum_private.agent_home_archive_pipeline_messages
    where move_id=p_move and kind='import';
  if found and prior.message ? 'meta' then return jsonb_build_object('message',prior.message); end if;
  select * into p from atum_private.agent_home_placements
    where owner_principal=p_owner and agent_principal=p_agent for update;
  select * into m from atum_private.agent_home_moves
    where move_id=p_move and home_id=p.home_id for update;
  select * into c from atum_private.agent_home_checkpoints
    where home_id=p.home_id and generation=p.selected_generation
      and state='committed' and upload_verified for share;
  select * into a from atum_private.agent_home_checkpoint_archives
    where checkpoint_id=c.checkpoint_id and state='ready'
      and manifest_sha256=c.manifest_sha256 for share;
  automatic:=m.intent='automatic_failover' and m.drain_result='unreachable';
  if not found or p.active_move_id is distinct from p_move or m.status<>'ready_to_commit'
    or c.checkpoint_id is null or a.checkpoint_id is null
    or not (automatic or m.source_kind='mac' and m.target_kind='cloud') then
    raise exception 'agent_home_archive_not_found' using errcode='PT404';
  end if;
  payload:=jsonb_build_object('moveId',m.move_id,'lineage',jsonb_build_object(
    'ownerUserId',(select matrix_user from atum_private.human_matrix_users where principal=p_owner),
    'agentPrincipal',p_agent,'homeId',p.home_id,
    'source',atum_private.agent_home_location(m.source_kind,m.source_device_service_id),
    'homeEpoch',p.home_epoch,'placementRevision',p.placement_revision,
    'generation',p.selected_generation,'parentGeneration',c.parent_generation,
    'manifestSha256',c.manifest_sha256),
    'target',atum_private.agent_home_location(m.target_kind,m.target_device_service_id),
    'importAdapter','portable_home_import_v1','portableArchiveSha256',a.archive_sha256,
    'portableManifestSha256',a.manifest_sha256,
    'outputSealing',case when m.target_kind='cloud' then 'cloud_home_store_controller_workload'
      else 'owner_agent_home' end,'credentialMaterialIncluded',false);
  seed:=atum_private.agent_home_response_signing_seed(p_owner,p_agent,gen_random_uuid());
  v_hash:=encode(extensions.digest(convert_to(payload::text,'utf8'),'sha256'),'hex');
  insert into atum_private.agent_home_archive_pipeline_messages(move_id,kind,effect_hash,message,result_meta)
  values(m.move_id,'import',v_hash,payload,seed)
  on conflict(move_id,kind) do update set updated_at=clock_timestamp() returning * into prior;
  return jsonb_build_object('payload',prior.message,'signing',prior.result_meta);
end
$fn$;

-- The existing owner request body already supersedes requested/draining moves.
-- Temporarily expose an uncommitted automatic ready move as draining inside the
-- same placement lock so the unchanged, reviewed owner path can supersede it.
alter function atum.agent_home_owner_move_request(uuid,uuid,jsonb) set schema atum_private;
alter function atum_private.agent_home_owner_move_request(uuid,uuid,jsonb)
  rename to agent_home_owner_move_request_pre_0365;

create function atum.agent_home_owner_move_request(p_owner uuid,p_agent uuid,p_input jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare
  p atum_private.agent_home_placements;
  active atum_private.agent_home_moves;
  result jsonb;
  demoted boolean:=false;
begin
  select * into p from atum_private.agent_home_placements
    where owner_principal=p_owner and agent_principal=p_agent for update;
  if p.active_move_id is not null then
    select * into active from atum_private.agent_home_moves
      where move_id=p.active_move_id for update;
    if active.intent='automatic_failover' and active.status='ready_to_commit' then
      update atum_private.agent_home_moves set status='draining' where move_id=active.move_id;
      demoted:=true;
    end if;
  end if;
  result:=atum_private.agent_home_owner_move_request_pre_0365(p_owner,p_agent,p_input);
  if demoted and result->>'_kind'='refusal'
    and exists(select 1 from atum_private.agent_home_placements placement
      where placement.home_id=p.home_id and placement.active_move_id=active.move_id) then
    update atum_private.agent_home_moves set status='ready_to_commit'
      where move_id=active.move_id and status='draining';
  end if;
  return result;
end
$fn$;

-- Commit serialization for automatic moves. The placement flip cannot occur
-- until the selected verified archive was imported and acknowledged. For a
-- cloud destination the imported HomeStore pointer advances in this same
-- transaction; no source drain or source-side conversion is involved.
create function atum_private.agent_home_automatic_commit_guard()
returns trigger language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare
  m atum_private.agent_home_moves;
  c atum_private.agent_home_checkpoints;
  a atum_private.agent_home_checkpoint_archives;
  imported atum_private.agent_home_archive_pipeline_messages;
  receipt atum_private.agent_home_archive_pipeline_messages;
  h atum_private.cloud_agent_home;
begin
  if new.home_epoch=old.home_epoch or old.active_move_id is null then return new; end if;
  select * into m from atum_private.agent_home_moves where move_id=old.active_move_id for update;
  if m.intent<>'automatic_failover' then return new; end if;
  select * into c from atum_private.agent_home_checkpoints
    where home_id=old.home_id and generation=old.selected_generation
      and state='committed' and upload_verified for share;
  select * into a from atum_private.agent_home_checkpoint_archives
    where checkpoint_id=c.checkpoint_id and state='ready'
      and manifest_sha256=c.manifest_sha256 for share;
  select * into imported from atum_private.agent_home_archive_pipeline_messages
    where move_id=m.move_id and kind='import';
  select * into receipt from atum_private.agent_home_archive_pipeline_messages
    where move_id=m.move_id and kind='import_receipt';
  if m.status<>'ready_to_commit' or m.drain_result<>'unreachable'
    or new.location_kind<>m.target_kind
    or new.location_device_service_id is distinct from m.target_device_service_id
    or c.checkpoint_id is null or a.checkpoint_id is null or imported.message is null
    or receipt.message is null or receipt.message->'lineage' is distinct from imported.message->'lineage'
    or receipt.message->'target' is distinct from imported.message->'target'
    or receipt.message->>'portableArchiveSha256' is distinct from a.archive_sha256
    or receipt.message->>'portableManifestSha256' is distinct from c.manifest_sha256
    or receipt.message->>'outcome' not in ('imported','replay')
    or receipt.message->'reason' is distinct from 'null'::jsonb
    or receipt.message->'lineage'->>'homeId' is distinct from old.home_id::text
    or receipt.message->'lineage'->>'agentPrincipal' is distinct from old.agent_principal::text
    or (receipt.message->'lineage'->>'homeEpoch')::bigint is distinct from old.home_epoch
    or (receipt.message->'lineage'->>'placementRevision')::bigint is distinct from old.placement_revision
    or (receipt.message->'lineage'->>'generation')::bigint is distinct from old.selected_generation then
    raise exception 'agent_home_archive_required' using errcode='PT409';
  end if;
  if m.target_kind='cloud' then
    select * into h from atum_private.cloud_agent_home
      where owner_principal=old.owner_principal and agent_principal=old.agent_principal for update;
    if not found or h.generation>=c.generation then
      raise exception 'agent_home_cloud_pointer_conflict' using errcode='PT409';
    end if;
    insert into atum_private.cloud_agent_home_history select h.*
      on conflict(agent_principal,generation) do nothing;
    update atum_private.cloud_agent_home set generation=c.generation,
      manifest_key='v1/'||old.owner_principal::text||'/'||old.agent_principal::text
        ||'/generations/'||c.generation::text||'.manifest',
      manifest_sha256=c.manifest_sha256,parent_generation=c.parent_generation,
      quiesced=true,committed_invocation=null,committed_at=clock_timestamp()
      where agent_principal=old.agent_principal;
  end if;
  return new;
end
$fn$;
create trigger agent_home_automatic_commit_guard
before update of location_kind,location_device_service_id,home_epoch
on atum_private.agent_home_placements for each row
execute function atum_private.agent_home_automatic_commit_guard();

revoke all on function
  atum_private.agent_home_fallback_order_from_execution(uuid,uuid,boolean),
  atum_private.agent_home_fallback_order_backfill(),
  atum_private.agent_home_failover_pending_basis(uuid),
  atum_private.agent_home_failover_destination_eligible(
    atum_private.agent_home_placements,atum_private.agent_home_policies,jsonb),
  atum_private.agent_home_failover_next(
    atum_private.agent_home_placements,atum_private.agent_home_policies),
  atum_private.agent_home_archive_import_prepare_pre_0365(uuid,uuid,uuid),
  atum_private.agent_home_owner_move_request_pre_0365(uuid,uuid,jsonb),
  atum_private.agent_home_automatic_commit_guard()
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
revoke all on function
  atum.agent_home_owner_fallback_order(uuid,uuid,jsonb),
  atum.agent_home_failover_sweep(integer),
  atum.agent_home_archive_import_prepare(uuid,uuid,uuid),
  atum.agent_home_owner_move_request(uuid,uuid,jsonb)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function
  atum.agent_home_owner_fallback_order(uuid,uuid,jsonb),
  atum.agent_home_archive_import_prepare(uuid,uuid,uuid),
  atum.agent_home_owner_move_request(uuid,uuid,jsonb)
  to service_role;

do $schedule$
declare v_job bigint;
begin
  if exists(select 1 from pg_extension where extname='pg_cron') then
    select jobid into v_job from cron.job where jobname='atum-agent-home-failover' limit 1;
    if v_job is not null then perform cron.unschedule(v_job); end if;
    perform cron.schedule('atum-agent-home-failover','* * * * *',
      'select atum.agent_home_failover_sweep(32)');
  end if;
end
$schedule$;

commit;
