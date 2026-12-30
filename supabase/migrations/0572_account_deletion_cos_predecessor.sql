-- Replay the existing verified CoS worker on the held-production lineage.
-- 0404 was held; 0470 and 0472 recorded a no-op. Keep their original worker,
-- isolation predicates and privilege split. Pin the held controller and desk
-- bodies before wrapping them.
begin;
set local lock_timeout='10s';

do $install$
begin
  if to_regclass('atum_private.company_private_cos_erasure_intents') is not null then
    if to_regclass('atum_private.company_erasure_generations') is null
      or to_regprocedure('atum.company_host_erasure(uuid,uuid,text,jsonb,text)') is null then
      raise exception '0566 refused: partial private CoS erasure authority';
    end if;
    return;
  end if;
  if (select md5(prosrc) from pg_proc where oid=to_regprocedure('atum.company_private_cos_controller(uuid,text,uuid,text,jsonb)'))
       is distinct from 'bc7c432a25c12b56b05924ad012968e7'
    or (select md5(prosrc) from pg_proc where oid=to_regprocedure('atum.host_desk_read_admit(uuid,uuid,text)'))
       is distinct from '9396d960a2723871a9352a7cf1eef7a1' then
    raise exception '0566 held CoS predecessor drift';
  end if;

alter table atum_private.company_private_cos_controller_receipts
  drop constraint company_private_cos_controller_receipts_resource_check,
  add constraint company_private_cos_controller_receipts_resource_check check(resource in (
    'ready','authority','dispatched','commit','outbox','published','stop','receipt','recover',
    'greeting','erase','erasure','purge'));

create table atum_private.company_private_cos_erasure_intents(
  membership_incarnation uuid primary key references atum_private.company_private_cos_pairs(membership_incarnation),
  erasure_id uuid not null unique default gen_random_uuid(),
  company uuid not null,member uuid not null,agent uuid not null,executor uuid not null,home uuid not null,
  placement_revision bigint not null check(placement_revision between 1 and 9007199254740991),
  home_epoch bigint not null check(home_epoch between 1 and 9007199254740991),
  object_prefix text not null unique check(object_prefix ~
    '^v1/[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}/[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}/$'),
  state text not null default 'authorized'
    check(state in ('authorized','fenced_pending','verified_complete')),
  authorized_at timestamptz not null default clock_timestamp(),fenced_at timestamptz,controller_fenced_at timestamptz,
  local_cleanup_at timestamptz,backup_expected_at timestamptz,
  storage_empty_at timestamptz,settle_until timestamptz,storage_reverified_at timestamptz,
  backup_capture_at timestamptz,backup_snapshot_ids jsonb,
  backup_inventory_at timestamptz,backup_pending_snapshot_ids jsonb,
  backup_health text check(backup_health in ('pending','verified','overdue','unhealthy')),
  next_check_at timestamptz not null default clock_timestamp(),failure_count integer not null default 0
    check(failure_count between 0 and 1000000),
  verified_at timestamptz,erase_epoch bigint,deleted_versions bigint not null default 0 check(deleted_versions>=0),
  completion_receipt jsonb,last_failure text,updated_at timestamptz not null default clock_timestamp(),
  foreign key(company,member,membership_incarnation) references
    atum_private.company_private_cos_pairs(company,member,membership_incarnation),
  foreign key(company,member,membership_incarnation,agent,executor) references
    atum_private.company_private_cos_bindings(company,member,membership_incarnation,agent,executor),
  foreign key(home) references atum_private.agent_home_placements(home_id),
  check((state in ('fenced_pending','verified_complete'))=(fenced_at is not null)),
  check((local_cleanup_at is null)=(controller_fenced_at is null)),
  check((local_cleanup_at is null)=(backup_expected_at is null)),
  check((storage_empty_at is null)=(settle_until is null)),
  check(backup_snapshot_ids is null or jsonb_typeof(backup_snapshot_ids)='array'),
  check(backup_pending_snapshot_ids is null or jsonb_typeof(backup_pending_snapshot_ids)='array'),
  check(state<>'verified_complete' or verified_at is not null and erase_epoch is not null
    and controller_fenced_at is not null and local_cleanup_at is not null and completion_receipt is not null
    and storage_reverified_at is not null and storage_reverified_at>=settle_until
    and backup_inventory_at is not null and backup_inventory_at>=settle_until
    and backup_pending_snapshot_ids='[]'::jsonb and backup_health='verified'));
create index company_private_cos_erasure_pending
  on atum_private.company_private_cos_erasure_intents(next_check_at,authorized_at)
  where state<>'verified_complete';

create table atum_private.company_private_cos_erasure_runner(
  singleton boolean primary key default true check(singleton),worker uuid,lease_expires_at timestamptz,
  updated_at timestamptz not null default clock_timestamp());
insert into atum_private.company_private_cos_erasure_runner(singleton) values(true);

alter table atum_private.company_private_cos_erasure_intents enable row level security;
alter table atum_private.company_private_cos_erasure_runner enable row level security;
revoke all on atum_private.company_private_cos_erasure_intents,
  atum_private.company_private_cos_erasure_runner
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
do $revoke_operator_tables$
begin
  if exists(select 1 from pg_roles where rolname='ledger_operator') then
    execute 'revoke all on table atum_private.company_private_cos_erasure_intents, atum_private.company_private_cos_erasure_runner from ledger_operator';
  end if;
end
$revoke_operator_tables$;

create function atum_private.company_private_cos_erasure_authorize_one(p_incarnation uuid)
returns atum_private.company_private_cos_erasure_intents
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare p atum_private.company_private_cos_pairs;j atum_private.company_private_cos_identity_jobs;
  b atum_private.company_private_cos_bindings;h atum_private.agent_home_placements;
  intent atum_private.company_private_cos_erasure_intents;
begin
  perform pg_advisory_xact_lock(hashtextextended('atum.private-cos-erasure:'||p_incarnation::text,396));
  select * into intent from atum_private.company_private_cos_erasure_intents
    where membership_incarnation=p_incarnation for update;
  if found then return intent;end if;
  select * into p from atum_private.company_private_cos_pairs
    where membership_incarnation=p_incarnation for update;
  select * into j from atum_private.company_private_cos_identity_jobs
    where membership_incarnation=p_incarnation for share;
  select * into b from atum_private.company_private_cos_bindings
    where membership_incarnation=p_incarnation for share;
  select * into h from atum_private.agent_home_placements where home_id=b.home for share;
  if p.membership_incarnation is null or j.membership_incarnation is null or b.membership_incarnation is null
    or h.home_id is null or p.state<>'retired' or true /* 0566 held: approval required */
    or j.company<>p.company or j.member<>p.member or j.agent<>b.agent or j.executor<>b.executor or j.home<>b.home
    or h.owner_principal<>p.company or h.agent_principal<>b.agent or h.home_id<>b.home
    or h.state<>'active' or h.location_kind<>'cloud' or h.active_move_id is not null
    or exists(select 1 from atum_private.company_private_cos_bindings newer
      where newer.membership_incarnation<>p.membership_incarnation
        and (newer.agent=b.agent or newer.home=b.home)) then
    raise exception 'matrix_denied';
  end if;
  insert into atum_private.company_private_cos_erasure_intents(
    membership_incarnation,company,member,agent,executor,home,placement_revision,home_epoch,object_prefix)
  values(p.membership_incarnation,p.company,p.member,b.agent,b.executor,b.home,h.placement_revision,h.home_epoch,
    'v1/'||p.company::text||'/'||b.agent::text||'/') returning * into intent;
  return intent;
end $fn$;

create function atum.company_private_cos_erasure_claim(p_worker uuid,p_limit integer default 10)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare lease atum_private.company_private_cos_erasure_runner;items jsonb;
begin
  if p_worker is null or p_limit not between 1 and 10 then raise exception 'matrix_invalid';end if;
  select * into lease from atum_private.company_private_cos_erasure_runner where singleton for update;
  if lease.worker is not null and lease.worker<>p_worker and lease.lease_expires_at>clock_timestamp() then
    return jsonb_build_object('schemaVersion',1,'workerId',p_worker,'items','[]'::jsonb);
  end if;
  update atum_private.company_private_cos_erasure_runner set worker=p_worker,
    lease_expires_at=clock_timestamp()+interval '4 minutes',updated_at=clock_timestamp() where singleton;
  -- The production ledger held this worker. Its claim loop may process
  -- existing, explicitly authorized D2 intents only on this history.
  select coalesce(jsonb_agg(jsonb_build_object(
    'membershipIncarnation',i.membership_incarnation,'erasureId',i.erasure_id,
    'ownerPrincipal',i.company,'agentPrincipal',i.agent,'executorId',i.executor,'homeId',i.home,
    'placementRevision',i.placement_revision,'homeEpoch',i.home_epoch,'objectPrefix',i.object_prefix,
    'state',i.state,'localCleanup',case when i.local_cleanup_at is null then 'required' else 'recorded' end,
    'writeFence',case when i.controller_fenced_at is null then 'required' else 'recorded' end,
    'localCleanupAt',i.local_cleanup_at,'backupExpectedAt',i.backup_expected_at,
    'backupHealth',i.backup_health,'pendingSnapshots',case when i.backup_pending_snapshot_ids is null then null
      else jsonb_array_length(i.backup_pending_snapshot_ids) end,
    'snapshotIds',i.backup_snapshot_ids,'storageEmptyAt',i.storage_empty_at,'settleUntil',i.settle_until,
    'storageReverifiedAt',i.storage_reverified_at,'failureCount',i.failure_count)
    order by i.authorized_at),'[]'::jsonb) into items
  from (select * from atum_private.company_private_cos_erasure_intents
    where state<>'verified_complete' and next_check_at<=clock_timestamp()
    order by next_check_at,authorized_at limit p_limit) i;
  return jsonb_build_object('schemaVersion',1,'workerId',p_worker,'items',items);
end $fn$;

create function atum_private.company_private_cos_erasure_json(
  i atum_private.company_private_cos_erasure_intents,p_request uuid,p_executor uuid) returns jsonb
language sql stable security definer set search_path=pg_catalog,pg_temp as $fn$
  select jsonb_build_object('schemaVersion',1,'requestId',p_request,'executorId',p_executor,
    'resource','erasure','accepted',true,'membershipIncarnation',i.membership_incarnation,
    'homeId',i.home,'erasureId',i.erasure_id,'state',i.state,
    'localCleanup',case when i.local_cleanup_at is null then 'required' else 'recorded' end,
    'writeFence',case when i.controller_fenced_at is null then 'required' else 'recorded' end,
    'localCleanupAt',i.local_cleanup_at,'backupExpectedAt',i.backup_expected_at,
    'backupHealth',i.backup_health,'pendingSnapshots',case when i.backup_pending_snapshot_ids is null then null
      else jsonb_array_length(i.backup_pending_snapshot_ids) end,
    'nextCheckAt',i.next_check_at,'eraseEpoch',i.erase_epoch)
$fn$;

create function atum_private.company_private_cos_erasure_controller(
  p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare request_id uuid;j atum_private.company_private_cos_identity_jobs;
  intent atum_private.company_private_cos_erasure_intents;prior atum_private.company_private_cos_controller_receipts;
  result_value jsonb;
begin
  if p_input is null or not atum_private.cloud_controller_current(p_controller,p_credential_digest)
    or not atum_private.json_uuid(p_input->'requestId') or not atum_private.json_uuid(p_input->'membershipIncarnation')
    or not atum_private.json_uuid(p_input->'homeId') or p_input->>'schemaVersion'<>'1'
    or p_input->>'operation' not in ('observe','local_cleanup')
    or p_input->>'operation'='observe' and not atum_private.json_keys_exact(p_input,
      array['schemaVersion','requestId','operation','membershipIncarnation','homeId'])
    or p_input->>'operation'='local_cleanup' and (not atum_private.json_keys_exact(p_input,
      array['schemaVersion','requestId','operation','membershipIncarnation','homeId','erasureId'])
      or not atum_private.json_uuid(p_input->'erasureId')) then raise exception 'matrix_invalid';end if;
  request_id:=(p_input->>'requestId')::uuid;
  if p_input->>'operation'='local_cleanup' then
    select * into prior from atum_private.company_private_cos_controller_receipts where request=request_id;
    if found then
      if prior.executor<>p_executor or prior.resource<>'erasure' or prior.input_digest<>ledger._fingerprint(p_input)
        then raise exception 'matrix_request_conflict' using errcode='PT409';end if;
      return prior.result;
    end if;
  end if;
  select * into j from atum_private.company_private_cos_identity_jobs where executor=p_executor
    and controller=p_controller and membership_incarnation=(p_input->>'membershipIncarnation')::uuid for share;
  if not found or j.home<>(p_input->>'homeId')::uuid then raise exception 'matrix_denied';end if;
  intent:=atum_private.company_private_cos_erasure_authorize_one(j.membership_incarnation);
  if p_input->>'operation'='local_cleanup' then
    if intent.erasure_id<>(p_input->>'erasureId')::uuid or intent.state<>'fenced_pending'
      then raise exception 'matrix_denied';end if;
    update atum_private.company_private_cos_erasure_intents set
      controller_fenced_at=coalesce(controller_fenced_at,clock_timestamp()),
      local_cleanup_at=coalesce(local_cleanup_at,clock_timestamp()),
      -- Eight days is only an expected health deadline. Snapshot identity plus a later inventory
      -- authorizes completion; elapsed time never does.
      backup_expected_at=coalesce(backup_expected_at,clock_timestamp()+interval '8 days'),
      next_check_at=clock_timestamp(),updated_at=clock_timestamp()
      where membership_incarnation=intent.membership_incarnation returning * into intent;
  end if;
  result_value:=atum_private.company_private_cos_erasure_json(intent,request_id,p_executor);
  if p_input->>'operation'='local_cleanup' then
    insert into atum_private.company_private_cos_controller_receipts(request,executor,resource,input_digest,result)
      values(request_id,p_executor,'erasure',ledger._fingerprint(p_input),result_value);
  end if;
  return result_value;
end $fn$;

create function atum.company_private_cos_erasure_worker(p_worker uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare lease atum_private.company_private_cos_erasure_runner;
  intent atum_private.company_private_cos_erasure_intents;tomb jsonb;
  v_deleted bigint;v_policy boolean;v_tagged boolean;v_reason text;v_retry integer;
  v_ids jsonb;v_pending_ids jsonb;
begin
  if p_input is null or not atum_private.json_uuid(p_input->'erasureId')
    or p_input->>'operation' not in (
      'fenced','storage_empty','storage_reverified','backup_capture','backup_inventory','defer','complete')
    then raise exception 'matrix_invalid';end if;
  select * into lease from atum_private.company_private_cos_erasure_runner where singleton for update;
  if lease.worker is distinct from p_worker or lease.lease_expires_at<=clock_timestamp()
    then raise exception 'matrix_denied';end if;
  select * into intent from atum_private.company_private_cos_erasure_intents
    where erasure_id=(p_input->>'erasureId')::uuid for update;
  if not found then raise exception 'matrix_not_found';end if;

  if p_input->>'operation'='fenced' then
    if not atum_private.json_keys_exact(p_input,array['operation','erasureId'])
      then raise exception 'matrix_invalid';end if;
    if intent.state='authorized' then
      perform 1 from atum_private.company_private_cos_identity_jobs
        where membership_incarnation=intent.membership_incarnation and teardown_state='complete' for share;
      if not found then raise exception 'matrix_denied';end if;
      update atum_private.company_private_cos_erasure_intents set state='fenced_pending',
        fenced_at=clock_timestamp(),next_check_at=clock_timestamp(),updated_at=clock_timestamp()
        where erasure_id=intent.erasure_id returning * into intent;
    end if;

  elsif p_input->>'operation'='storage_empty' then
    if not atum_private.json_keys_exact(p_input,array['operation','erasureId','deletedVersions'])
      or atum_private.json_int(p_input->'deletedVersions',0,9007199254740991) is null
      then raise exception 'matrix_invalid';end if;
    if intent.state<>'fenced_pending' or intent.local_cleanup_at is null
      or intent.controller_fenced_at is null then raise exception 'matrix_denied';end if;
    v_deleted:=(p_input->>'deletedVersions')::bigint;
    update atum_private.company_private_cos_erasure_intents set
      storage_empty_at=clock_timestamp(),settle_until=clock_timestamp()+interval '24 hours',
      storage_reverified_at=null,deleted_versions=deleted_versions+v_deleted,
      backup_inventory_at=null,backup_pending_snapshot_ids=null,
      backup_health=case when backup_snapshot_ids is null then null else 'pending' end,
      next_check_at=clock_timestamp()+interval '24 hours',last_failure=null,updated_at=clock_timestamp()
      where erasure_id=intent.erasure_id returning * into intent;

  elsif p_input->>'operation'='storage_reverified' then
    if not atum_private.json_keys_exact(p_input,array['operation','erasureId'])
      then raise exception 'matrix_invalid';end if;
    if intent.state<>'fenced_pending' or intent.settle_until is null
      or intent.settle_until>clock_timestamp() then raise exception 'matrix_denied';end if;
    update atum_private.company_private_cos_erasure_intents set storage_reverified_at=clock_timestamp(),
      next_check_at=clock_timestamp(),last_failure=null,updated_at=clock_timestamp()
      where erasure_id=intent.erasure_id returning * into intent;

  elsif p_input->>'operation'='backup_capture' then
    if not atum_private.json_keys_exact(p_input,
        array['operation','erasureId','snapshotIds','policyEnabled','volumeTagged'])
      or jsonb_typeof(p_input->'snapshotIds')<>'array' or jsonb_array_length(p_input->'snapshotIds')>1000
      or exists(select 1 from jsonb_array_elements_text(p_input->'snapshotIds') value
        where value !~ '^snap-[0-9a-f]+$')
      or jsonb_typeof(p_input->'policyEnabled')<>'boolean'
      or jsonb_typeof(p_input->'volumeTagged')<>'boolean'
      then raise exception 'matrix_invalid';end if;
    if intent.state<>'fenced_pending' or intent.local_cleanup_at is null
      or intent.controller_fenced_at is null then raise exception 'matrix_denied';end if;
    v_policy:=(p_input->>'policyEnabled')::boolean;v_tagged:=(p_input->>'volumeTagged')::boolean;
    select coalesce(jsonb_agg(value order by value),'[]'::jsonb) into v_ids
      from (select distinct value from jsonb_array_elements_text(
        coalesce(intent.backup_snapshot_ids,'[]'::jsonb)||(p_input->'snapshotIds'))) ids;
    update atum_private.company_private_cos_erasure_intents set
      backup_capture_at=coalesce(backup_capture_at,clock_timestamp()),backup_snapshot_ids=v_ids,
      backup_health=case when v_policy and v_tagged then 'pending' else 'unhealthy' end,
      next_check_at=case when v_policy and v_tagged then clock_timestamp()
        else clock_timestamp()+interval '1 hour' end,
      last_failure=case when not v_policy then 'dlm_policy_disabled'
        when not v_tagged then 'snapshot_volume_tag_missing' else null end,
      updated_at=clock_timestamp() where erasure_id=intent.erasure_id returning * into intent;

  elsif p_input->>'operation'='backup_inventory' then
    if not atum_private.json_keys_exact(p_input,
        array['operation','erasureId','remainingSnapshotIds','lateSnapshotIds','policyEnabled','volumeTagged'])
      or jsonb_typeof(p_input->'remainingSnapshotIds')<>'array'
      or jsonb_typeof(p_input->'lateSnapshotIds')<>'array'
      or jsonb_array_length(p_input->'remainingSnapshotIds')>1000
      or jsonb_array_length(p_input->'lateSnapshotIds')>1000
      or exists(select 1 from jsonb_array_elements_text(
          (p_input->'remainingSnapshotIds')||(p_input->'lateSnapshotIds')) value
        where value !~ '^snap-[0-9a-f]+$')
      or jsonb_typeof(p_input->'policyEnabled')<>'boolean'
      or jsonb_typeof(p_input->'volumeTagged')<>'boolean'
      then raise exception 'matrix_invalid';end if;
    if intent.state<>'fenced_pending' or intent.storage_reverified_at is null
      or intent.settle_until is null or intent.storage_reverified_at<intent.settle_until
      or intent.backup_snapshot_ids is null then raise exception 'matrix_denied';end if;
    v_policy:=(p_input->>'policyEnabled')::boolean;v_tagged:=(p_input->>'volumeTagged')::boolean;
    select coalesce(jsonb_agg(value order by value),'[]'::jsonb) into v_ids
      from (select distinct value from jsonb_array_elements_text(
        intent.backup_snapshot_ids||(p_input->'lateSnapshotIds'))) ids;
    select coalesce(jsonb_agg(value order by value),'[]'::jsonb) into v_pending_ids
      from (select distinct value from jsonb_array_elements_text(
        (p_input->'remainingSnapshotIds')||(p_input->'lateSnapshotIds'))) pending;
    update atum_private.company_private_cos_erasure_intents set backup_snapshot_ids=v_ids,
      backup_inventory_at=clock_timestamp(),backup_pending_snapshot_ids=v_pending_ids,
      backup_health=case when not v_policy or not v_tagged then 'unhealthy'
        when jsonb_array_length(v_pending_ids)=0 then 'verified'
        when backup_expected_at<=clock_timestamp() then 'overdue' else 'pending' end,
      next_check_at=case when v_policy and v_tagged and jsonb_array_length(v_pending_ids)=0
        then clock_timestamp() when not v_policy or not v_tagged then clock_timestamp()+interval '1 hour'
        else clock_timestamp()+interval '6 hours' end,
      last_failure=case when not v_policy then 'dlm_policy_disabled'
        when not v_tagged then 'snapshot_volume_tag_missing'
        when jsonb_array_length(v_pending_ids)>0 and backup_expected_at<=clock_timestamp()
          then 'backup_expiry_overdue' else null end,
      updated_at=clock_timestamp() where erasure_id=intent.erasure_id returning * into intent;

  elsif p_input->>'operation'='defer' then
    if not atum_private.json_keys_exact(p_input,array['operation','erasureId','reason','retrySeconds'])
      or p_input->>'reason' not in ('local_pending','settle_pending','storage_unavailable','backup_unavailable')
      or atum_private.json_int(p_input->'retrySeconds',60,86400) is null
      then raise exception 'matrix_invalid';end if;
    v_reason:=p_input->>'reason';v_retry:=(p_input->>'retrySeconds')::integer;
    update atum_private.company_private_cos_erasure_intents set
      next_check_at=clock_timestamp()+make_interval(secs=>v_retry),
      failure_count=failure_count+case when v_reason in ('local_pending','settle_pending') then 0 else 1 end,
      last_failure=case when v_reason in ('local_pending','settle_pending') then last_failure else v_reason end,
      updated_at=clock_timestamp() where erasure_id=intent.erasure_id returning * into intent;

  else
    if not atum_private.json_keys_exact(p_input,array['operation','erasureId'])
      then raise exception 'matrix_invalid';end if;
    if intent.state='verified_complete' then null;
    elsif intent.state<>'fenced_pending' or intent.controller_fenced_at is null
      or intent.local_cleanup_at is null or intent.storage_reverified_at is null
      or intent.settle_until is null or intent.storage_reverified_at<intent.settle_until
      or intent.backup_inventory_at is null or intent.backup_inventory_at<intent.settle_until
      or intent.backup_pending_snapshot_ids<>'[]'::jsonb or intent.backup_health<>'verified'
      then raise exception 'matrix_denied';
    else
      tomb:=atum.agent_home_erase(intent.company,intent.agent,jsonb_build_object(
        'erasureId',intent.erasure_id,'homeId',intent.home,'expectedPlacementRevision',intent.placement_revision,
        'locations',jsonb_build_array(jsonb_build_object('kind','cloud','homeId',intent.home))));
      if tomb->>'status'<>'complete' or (tomb->>'homeId')::uuid<>intent.home
        then raise exception 'matrix_denied';end if;
      delete from atum_private.cloud_agent_home_history
        where owner_principal=intent.company and agent_principal=intent.agent;
      delete from atum_private.cloud_agent_home
        where owner_principal=intent.company and agent_principal=intent.agent;
      update atum_private.company_private_cos_erasure_intents set state='verified_complete',
        verified_at=clock_timestamp(),erase_epoch=(tomb->>'eraseEpoch')::bigint,
        completion_receipt=jsonb_build_object('schemaVersion',1,'erasureId',erasure_id,
          'membershipIncarnation',membership_incarnation,'homeId',home,'objectPrefix',object_prefix,
          'placementRevision',placement_revision,'deletedVersions',deleted_versions,
          'platformFencedAt',fenced_at,'controllerFencedAt',controller_fenced_at,
          'localCleanupAt',local_cleanup_at,'storageEmptyAt',storage_empty_at,
          'settleUntil',settle_until,'storageReverifiedAt',storage_reverified_at,
          'snapshotIds',backup_snapshot_ids,'backupInventoryAt',backup_inventory_at,
          'verifiedAt',clock_timestamp()),
        next_check_at=clock_timestamp(),last_failure=null,updated_at=clock_timestamp()
        where erasure_id=intent.erasure_id returning * into intent;
    end if;
  end if;

  update atum_private.company_private_cos_erasure_runner
    set lease_expires_at=clock_timestamp()+interval '4 minutes',updated_at=clock_timestamp()
    where singleton and worker=p_worker;
  return jsonb_build_object('schemaVersion',1,'erasureId',intent.erasure_id,'state',intent.state,
    'localCleanup',case when intent.local_cleanup_at is null then 'required' else 'recorded' end,
    'writeFence',case when intent.controller_fenced_at is null then 'required' else 'recorded' end,
    'localCleanupAt',intent.local_cleanup_at,'backupExpectedAt',intent.backup_expected_at,
    'backupHealth',intent.backup_health,'pendingSnapshots',
      case when intent.backup_pending_snapshot_ids is null then null
        else jsonb_array_length(intent.backup_pending_snapshot_ids) end,
    'storageEmptyAt',intent.storage_empty_at,'settleUntil',intent.settle_until,
    'storageReverifiedAt',intent.storage_reverified_at,'nextCheckAt',intent.next_check_at,
    'eraseEpoch',intent.erase_epoch);
end $fn$;

alter function atum.company_private_cos_controller(uuid,text,uuid,text,jsonb)
  rename to company_private_cos_controller_pre_0404;
alter function atum.company_private_cos_controller_pre_0404(uuid,text,uuid,text,jsonb)
  set schema atum_private;
create function atum.company_private_cos_controller(
  p_controller uuid,p_credential_digest text,p_executor uuid,p_resource text,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare intent atum_private.company_private_cos_erasure_intents;trusted jsonb;
begin
  if p_resource='erasure' then
    return atum_private.company_private_cos_erasure_controller(
      p_controller,p_credential_digest,p_executor,p_input);
  end if;
  if p_resource='erase' then raise exception 'matrix_denied';end if;
  if p_resource='purge' then
    if p_input is null or not atum_private.json_keys_exact(p_input,array['schemaVersion','requestId',
        'membershipIncarnation','homeId','erasureId','eraseEpoch']) or p_input->>'schemaVersion'<>'1'
      or not atum_private.json_uuid(p_input->'requestId') or not atum_private.json_uuid(p_input->'membershipIncarnation')
      or not atum_private.json_uuid(p_input->'homeId') or not atum_private.json_uuid(p_input->'erasureId')
      or atum_private.json_int(p_input->'eraseEpoch',1,9007199254740991) is null then raise exception 'matrix_invalid';end if;
    select * into intent from atum_private.company_private_cos_erasure_intents
      where membership_incarnation=(p_input->>'membershipIncarnation')::uuid
        and erasure_id=(p_input->>'erasureId')::uuid and home=(p_input->>'homeId')::uuid
        and erase_epoch=(p_input->>'eraseEpoch')::bigint and state='verified_complete' for share;
    if not found then raise exception 'matrix_denied';end if;
    trusted:=jsonb_build_object('schemaVersion',1,'requestId',p_input->'requestId',
      'membershipIncarnation',p_input->'membershipIncarnation','homeId',p_input->'homeId',
      'eraseEpoch',p_input->'eraseEpoch','homeDeleted',true,'memoryDeleted',true);
    return atum_private.company_private_cos_controller_pre_0404(
      p_controller,p_credential_digest,p_executor,'purge',trusted);
  end if;
  return atum_private.company_private_cos_controller_pre_0404(
    p_controller,p_credential_digest,p_executor,p_resource,p_input);
end $fn$;

revoke all on function
  atum_private.company_private_cos_erasure_authorize_one(uuid),
  atum_private.company_private_cos_erasure_json(atum_private.company_private_cos_erasure_intents,uuid,uuid),
  atum_private.company_private_cos_erasure_controller(uuid,text,uuid,jsonb),
  atum.company_private_cos_erasure_claim(uuid,integer),
  atum.company_private_cos_erasure_worker(uuid,jsonb),
  atum_private.company_private_cos_controller_pre_0404(uuid,text,uuid,text,jsonb),
  atum.company_private_cos_controller(uuid,text,uuid,text,jsonb)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
do $revoke_operator_functions$
begin
  if exists(select 1 from pg_roles where rolname='ledger_operator') then
    execute 'revoke all on function atum_private.company_private_cos_erasure_authorize_one(uuid), atum_private.company_private_cos_erasure_json(atum_private.company_private_cos_erasure_intents,uuid,uuid), atum_private.company_private_cos_erasure_controller(uuid,text,uuid,jsonb), atum.company_private_cos_erasure_claim(uuid,integer), atum.company_private_cos_erasure_worker(uuid,jsonb), atum_private.company_private_cos_controller_pre_0404(uuid,text,uuid,text,jsonb), atum.company_private_cos_controller(uuid,text,uuid,text,jsonb) from ledger_operator';
  end if;
end
$revoke_operator_functions$;
grant execute on function atum.company_private_cos_erasure_claim(uuid,integer),
  atum.company_private_cos_erasure_worker(uuid,jsonb) to service_role;
grant execute on function atum.company_private_cos_controller(uuid,text,uuid,text,jsonb)
  to service_role;
do $grant_operator$
begin
  if exists(select 1 from pg_roles where rolname='ledger_operator') then
    execute 'grant execute on function atum.company_private_cos_controller(uuid,text,uuid,text,jsonb) to ledger_operator';
  end if;
end
$grant_operator$;

alter table atum_private.company_private_cos_erasure_intents
  add column native_required boolean not null default false,
  add column native_inventory jsonb,
  add column native_report jsonb,
  add column native_discoveries jsonb not null default '[]'::jsonb;

-- Independent platform history, not a host-supplied cleanup inventory. Retain
-- generations through Stop/move/rollback so erasure cannot see only "latest".
create table atum_private.company_erasure_generations(
  company uuid not null,agent uuid not null,host uuid not null,generation bigint not null,
  host_incarnation uuid not null,home_ref text,
  primary key(company,agent,host,generation),
  check(generation between 1 and 9007199254740991));
create table atum_private.company_erasure_witness_operations(
  operation uuid primary key,erasure uuid not null,
  digest text not null check(digest ~ '^[a-f0-9]{64}$'));
alter table atum_private.company_erasure_generations enable row level security;
alter table atum_private.company_erasure_witness_operations enable row level security;
revoke all on atum_private.company_erasure_generations,atum_private.company_erasure_witness_operations
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
if exists(select 1 from pg_roles where rolname='ledger_operator') then
  execute $operator$revoke all on atum_private.company_erasure_generations,atum_private.company_erasure_witness_operations
  from ledger_operator;$operator$;
end if;

insert into atum_private.company_erasure_generations
select r.owner,r.agent,r.computer,r.generation,r.incarnation,
  'sha256:'||encode(extensions.digest(r.home_root,'sha256'),'hex')
from atum_private.agent_runtime r join atum.principals p on p.id=r.owner
where p.kind='organization' and r.runtime='hermes' and r.generation>0
  and r.computer is not null and r.incarnation is not null;

create function atum_private.company_erasure_reopen(p_company uuid,p_agent uuid) returns void
language sql security definer set search_path=pg_catalog,pg_temp as $$
  update atum_private.company_private_cos_erasure_intents set
    native_required=true,native_report=null,
    local_cleanup_at=null,controller_fenced_at=null,backup_expected_at=null,
    native_inventory=case when native_inventory is null then null else
      jsonb_set(jsonb_set(native_inventory,'{sealed}','false'::jsonb),'{revision}',
        to_jsonb((native_inventory->>'revision')::bigint+1)) end,
    state=case when state='verified_complete' then 'fenced_pending' else state end,
    storage_empty_at=null,settle_until=null,storage_reverified_at=null,
    backup_inventory_at=null,backup_pending_snapshot_ids=null,
    backup_health=case when backup_snapshot_ids is null then null else 'pending' end,
    next_check_at=clock_timestamp(),updated_at=clock_timestamp()
  where company=p_company and agent=p_agent
$$;
create function atum_private.company_erasure_runtime_record() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare added integer;
begin
  if new.runtime<>'hermes' or not exists(select 1 from atum.principals where id=new.owner and kind='organization') then return new;end if;
  if new.desired='running' and exists(select 1 from atum_private.agent_home_tombstones
    where owner_principal=new.owner and agent_principal=new.agent) then
    raise exception 'agent_home_tombstoned' using errcode='42501';end if;
  if new.generation<1 or new.computer is null or new.incarnation is null then return new;end if;
  insert into atum_private.company_erasure_generations values(new.owner,new.agent,new.computer,new.generation,
    new.incarnation,'sha256:'||encode(extensions.digest(new.home_root,'sha256'),'hex')) on conflict do nothing;
  get diagnostics added=row_count;
  if added=0 and new.home_root is not null then
    update atum_private.company_erasure_generations set home_ref='sha256:'||encode(extensions.digest(new.home_root,'sha256'),'hex')
      where company=new.owner and agent=new.agent and host=new.computer and generation=new.generation and home_ref is null;
    get diagnostics added=row_count;
  end if;
  if added>0 then perform atum_private.company_erasure_reopen(new.owner,new.agent);end if;
  return new;
end $$;
create trigger company_erasure_runtime_record after insert or update on atum_private.agent_runtime
  for each row execute function atum_private.company_erasure_runtime_record();

create function atum_private.company_erasure_rejoin() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare old_pair record;
begin
  for old_pair in select i.agent from atum_private.company_private_cos_erasure_intents i
    join atum_private.company_private_cos_pairs p using(membership_incarnation)
    where i.company=new.company and i.member=new.member and p.membership_epoch<new.membership_epoch
      and (i.native_required or exists(select 1 from atum_private.company_erasure_generations g
        where g.company=i.company and g.agent=i.agent)) loop
    perform atum_private.company_erasure_reopen(new.company,old_pair.agent);
  end loop;
  return new;
end $$;
create trigger company_erasure_rejoin after insert on atum_private.company_private_cos_pairs
  for each row execute function atum_private.company_erasure_rejoin();

-- Unknown observations are never forgotten by replacing the latest report. They
-- stop blocking only when an independent producer includes the exact item in
-- its expected inventory. Historical discoveries remain as private audit data.
create function atum_private.company_erasure_unexpected(p_inventory jsonb,p_observations jsonb) returns jsonb
language sql immutable set search_path=pg_catalog,pg_temp as $$
  select coalesce(jsonb_agg(observation),'[]'::jsonb) from (
    select distinct observation from jsonb_array_elements(p_observations) observation
    where not exists(select 1 from jsonb_array_elements(coalesce(p_inventory->'runtimes','[]'::jsonb)) r
      where (observation->'runtime'='null'::jsonb or observation->'runtime'=r->'runtime')
        and r->'items' @> jsonb_build_array(observation->'item'))
  ) unresolved
$$;

-- Trusted provisioning/backup-publication/index producer seam. D1's witness
-- transport MUST NOT invoke this using witness-authored expected items.
create function atum.company_private_cos_erasure_inventory(p_erasure uuid,p_inventory jsonb) returns void
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare i atum_private.company_private_cos_erasure_intents;p atum_private.company_private_cos_pairs;
  entry jsonb;target jsonb;prior jsonb;
begin
  select * into strict i from atum_private.company_private_cos_erasure_intents where erasure_id=p_erasure for update;
  select * into strict p from atum_private.company_private_cos_pairs where membership_incarnation=i.membership_incarnation;
  if (atum_private.json_keys_exact(p_inventory,array['revision','scope','sealed','runtimes','objectStores'])
    and atum_private.json_int(p_inventory->'revision',1,9007199254740991) is not null
    and jsonb_typeof(p_inventory->'sealed')='boolean'
    and p_inventory->'scope'=jsonb_build_object('kind','pair','companyId',i.company,'pairId',i.membership_incarnation,'incarnation',p.membership_epoch)
    and jsonb_typeof(p_inventory->'runtimes')='array' and jsonb_array_length(p_inventory->'runtimes') between 1 and 1000
    and jsonb_typeof(p_inventory->'objectStores')='array' and jsonb_array_length(p_inventory->'objectStores') between 1 and 8) is not true then
    raise exception 'matrix_invalid' using errcode='22023';end if;
  if i.native_inventory=p_inventory then return;end if;
  if (p_inventory->>'revision')::bigint<>coalesce((i.native_inventory->>'revision')::bigint,0)+1 then
    raise exception 'matrix_request_conflict' using errcode='PT409';end if;
  for entry in select value from jsonb_array_elements(p_inventory->'objectStores') loop
    if (atum_private.json_keys_exact(entry,array['bucket','prefix'])
      and entry->>'bucket' ~ '^[a-z0-9][a-z0-9.-]{2,62}$'
      and entry->>'prefix'=i.company::text||'/'||i.agent::text||'/') is not true then
      raise exception 'matrix_invalid' using errcode='22023';end if;
  end loop;
  for entry in select value from jsonb_array_elements(p_inventory->'runtimes') loop
    if (atum_private.json_keys_exact(entry,array['runtime','items'])
      and atum_private.json_keys_exact(entry->'runtime',array['hostId','agentId','runtimeGeneration'])
      and entry#>>'{runtime,agentId}'=i.agent::text
      and jsonb_typeof(entry->'items')='array' and jsonb_array_length(entry->'items') between 1 and 10000
      and exists(select 1 from atum_private.company_erasure_generations g where g.company=i.company and g.agent=i.agent
        and g.host::text=entry#>>'{runtime,hostId}' and g.generation::text=entry#>>'{runtime,runtimeGeneration}')) is not true then
      raise exception 'matrix_invalid' using errcode='22023';end if;
    for target in select value from jsonb_array_elements(entry->'items') loop
      if (target->>'kind' in ('home','local_snapshot','backup_object','derived') and length(target->>'ref') between 1 and 2048
        and case when target->>'kind'='backup_object' then
          atum_private.json_keys_exact(target,array['kind','ref','version']) and length(target->>'version') between 1 and 1024
          and exists(select 1 from jsonb_array_elements(p_inventory->'objectStores') s
            where starts_with(target->>'ref','s3://'||(s->>'bucket')||'/'||(s->>'prefix')))
        else atum_private.json_keys_exact(target,array['kind','ref'])
          and case when target->>'kind'='derived' then true else target->>'ref' ~ '^sha256:[a-f0-9]{64}$' end end) is not true then
        raise exception 'matrix_invalid' using errcode='22023';end if;
    end loop;
  end loop;
  -- No dropped generation, snapshot, backup data version/delete marker, or
  -- derived namespace. A producer may add late copies, never shrink the ledger.
  if exists(select 1 from jsonb_array_elements(coalesce(i.native_inventory->'runtimes','[]'::jsonb)) old
    where not exists(select 1 from jsonb_array_elements(p_inventory->'runtimes') fresh
      where fresh->'runtime'=old->'runtime' and fresh->'items' @> (old->'items')))
    or exists(select 1 from atum_private.company_erasure_generations g where g.company=i.company and g.agent=i.agent
      and (g.home_ref is null or not exists(select 1 from jsonb_array_elements(p_inventory->'runtimes') r
        where r#>>'{runtime,hostId}'=g.host::text and r#>>'{runtime,runtimeGeneration}'=g.generation::text
          and r->'items' @> jsonb_build_array(jsonb_build_object('kind','home','ref',g.home_ref))))) then
    raise exception 'company_erasure_inventory_incomplete' using errcode='22023';end if;
  perform atum_private.company_erasure_reopen(i.company,i.agent);
  update atum_private.company_private_cos_erasure_intents set native_inventory=p_inventory where erasure_id=p_erasure;
end $$;

alter function atum.company_private_cos_erasure_claim(uuid,integer) rename to company_private_cos_erasure_claim_pre_0470;
alter function atum.company_private_cos_erasure_claim_pre_0470(uuid,integer) set schema atum_private;
create function atum.company_private_cos_erasure_claim(p_worker uuid,p_limit integer default 10) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare result jsonb;items jsonb;
begin
  result:=atum_private.company_private_cos_erasure_claim_pre_0470(p_worker,p_limit);
  select coalesce(jsonb_agg(value||jsonb_build_object('nativeRequired',i.native_required or exists(
    select 1 from atum_private.company_erasure_generations g where g.company=i.company and g.agent=i.agent),
    'nativeInventory',i.native_inventory,'nativeUnexpectedItems',atum_private.company_erasure_unexpected(i.native_inventory,i.native_discoveries))),'[]'::jsonb) into items
  from jsonb_array_elements(result->'items') value join atum_private.company_private_cos_erasure_intents i
    on i.erasure_id::text=value->>'erasureId';
  return jsonb_set(result,'{items}',items);
end $$;

create function atum.company_private_cos_erasure_refresh(p_erasure uuid) returns jsonb
language sql security definer set search_path=pg_catalog,pg_temp as $$
  select jsonb_build_object('nativeRequired',i.native_required or exists(
    select 1 from atum_private.company_erasure_generations g where g.company=i.company and g.agent=i.agent),
    'nativeInventory',i.native_inventory,'nativeUnexpectedItems',atum_private.company_erasure_unexpected(i.native_inventory,i.native_discoveries))
  from atum_private.company_private_cos_erasure_intents i where erasure_id=p_erasure
$$;

alter function atum.company_private_cos_erasure_worker(uuid,jsonb) rename to company_private_cos_erasure_worker_pre_0470;
alter function atum.company_private_cos_erasure_worker_pre_0470(uuid,jsonb) set schema atum_private;
create function atum.company_private_cos_erasure_worker(p_worker uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare i atum_private.company_private_cos_erasure_intents;r jsonb;op jsonb;
begin
  -- Match predecessor's runner -> intent lock order (no inventory lock across I/O).
  perform 1 from atum_private.company_private_cos_erasure_runner
    where singleton and worker=p_worker and lease_expires_at>clock_timestamp() for update;
  if not found then raise exception 'matrix_denied';end if;
  select * into strict i from atum_private.company_private_cos_erasure_intents
    where erasure_id=(p_input->>'erasureId')::uuid for update;
  if p_input->>'operation'='native_inventory' then
    r:=p_input->'report';
    if (atum_private.json_keys_exact(p_input,array['operation','erasureId','report'])
      and atum_private.json_keys_exact(r,array['inventoryRevision','verified','missingItems','unexpectedItems','witnessOperations'])
      and atum_private.json_int(r->'inventoryRevision',0,9007199254740991) is not null
      and jsonb_typeof(r->'verified')='boolean' and jsonb_typeof(r->'missingItems')='array'
      and jsonb_typeof(r->'unexpectedItems')='array' and jsonb_typeof(r->'witnessOperations')='array') is not true then
      raise exception 'matrix_invalid' using errcode='22023';end if;
    if r->'verified'='true'::jsonb and (r->'inventoryRevision' is distinct from i.native_inventory->'revision'
      or i.native_inventory->'sealed' is distinct from 'true'::jsonb or r->'missingItems'<>'[]'::jsonb
      or r->'unexpectedItems'<>'[]'::jsonb or jsonb_array_length(r->'witnessOperations')=0
      or atum_private.company_erasure_unexpected(i.native_inventory,i.native_discoveries)<>'[]'::jsonb) then
      raise exception 'matrix_denied';end if;
    for op in select value from jsonb_array_elements(r->'witnessOperations') loop
      if (atum_private.json_keys_exact(op,array['operationId','sha256']) and atum_private.json_uuid(op->'operationId')
        and op->>'sha256' ~ '^[a-f0-9]{64}$') is not true then raise exception 'matrix_invalid' using errcode='22023';end if;
      if exists(select 1 from atum_private.company_erasure_witness_operations prior where prior.operation=(op->>'operationId')::uuid
        and (prior.erasure<>i.erasure_id or prior.digest<>op->>'sha256')) then raise exception 'matrix_request_conflict' using errcode='PT409';end if;
      insert into atum_private.company_erasure_witness_operations values((op->>'operationId')::uuid,i.erasure_id,op->>'sha256') on conflict do nothing;
    end loop;
    update atum_private.company_private_cos_erasure_intents set native_report=r,
      native_discoveries=(select coalesce(jsonb_agg(value),'[]'::jsonb) from (
        select distinct value from jsonb_array_elements(i.native_discoveries||(r->'unexpectedItems'))) all_seen),
      updated_at=clock_timestamp()
      where erasure_id=i.erasure_id;
    return jsonb_build_object('state',i.state,'nativeVerified',r->'verified');
  end if;
  if p_input->>'operation'='complete' and (i.native_required or exists(select 1 from atum_private.company_erasure_generations g
    where g.company=i.company and g.agent=i.agent)) and
    (i.native_inventory->'sealed' is distinct from 'true'::jsonb or i.native_report->'verified' is distinct from 'true'::jsonb
      or i.native_report->'inventoryRevision' is distinct from i.native_inventory->'revision'
      or atum_private.company_erasure_unexpected(i.native_inventory,i.native_discoveries)<>'[]'::jsonb) then raise exception 'matrix_denied';end if;
  return atum_private.company_private_cos_erasure_worker_pre_0470(p_worker,p_input);
end $$;

revoke all on function atum_private.company_erasure_reopen(uuid,uuid),atum_private.company_erasure_runtime_record(),
  atum_private.company_erasure_rejoin(),atum_private.company_erasure_unexpected(jsonb,jsonb),atum_private.company_private_cos_erasure_claim_pre_0470(uuid,integer),
  atum_private.company_private_cos_erasure_worker_pre_0470(uuid,jsonb),
  atum.company_private_cos_erasure_claim(uuid,integer),atum.company_private_cos_erasure_worker(uuid,jsonb),
  atum.company_private_cos_erasure_inventory(uuid,jsonb),atum.company_private_cos_erasure_refresh(uuid)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
if exists(select 1 from pg_roles where rolname='ledger_operator') then
  execute $operator$revoke all on function atum_private.company_erasure_reopen(uuid,uuid),atum_private.company_erasure_runtime_record(),
  atum_private.company_erasure_rejoin(),atum_private.company_erasure_unexpected(jsonb,jsonb),atum_private.company_private_cos_erasure_claim_pre_0470(uuid,integer),
  atum_private.company_private_cos_erasure_worker_pre_0470(uuid,jsonb),
  atum.company_private_cos_erasure_claim(uuid,integer),atum.company_private_cos_erasure_worker(uuid,jsonb),
  atum.company_private_cos_erasure_inventory(uuid,jsonb),atum.company_private_cos_erasure_refresh(uuid)
  from ledger_operator;$operator$;
end if;
grant execute on function atum.company_private_cos_erasure_claim(uuid,integer),atum.company_private_cos_erasure_worker(uuid,jsonb),
  atum.company_private_cos_erasure_inventory(uuid,jsonb),atum.company_private_cos_erasure_refresh(uuid) to service_role;
create table atum_private.company_host_erasure_receipts(
 operation uuid primary key,erasure uuid not null,computer uuid not null,incarnation uuid not null,
 generation bigint not null,agent uuid not null,revision bigint not null,
 witness jsonb not null,canonical text not null,receipt jsonb not null,
 local_ack boolean not null default false,observed_floor timestamptz,
 received_at timestamptz not null default clock_timestamp());
alter table atum_private.company_host_erasure_receipts enable row level security;
revoke all on atum_private.company_host_erasure_receipts from public,anon,authenticated,service_role;

create function atum.company_host_erasure(p_computer uuid,p_incarnation uuid,p_digest text,p_request jsonb,p_canonical text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare w jsonb;inv jsonb;r jsonb;i atum_private.company_private_cos_erasure_intents;
 prior atum_private.company_host_erasure_receipts;op uuid;wop uuid;rev bigint;g bigint;a uuid;floor_time timestamptz;
begin
 -- Lock enrollment until commit. Register/rotation cannot race receipt issuance.
 perform 1 from atum_private.agent_runtime_hosts where computer=p_computer and incarnation=p_incarnation and digest=p_digest for share;
 if not found then raise exception 'matrix_denied' using errcode='42501';end if;
 if (atum_private.json_keys_exact(p_request,array['profile','operationId','effectId','call'])
   and p_request->>'profile'='atum.company-host/1' and atum_private.json_uuid(p_request->'operationId')
   and p_request->'operationId'=p_request->'effectId'
   and atum_private.json_keys_exact(p_request->'call',array['operation','payload'])
   and p_request#>>'{call,operation}' in ('erasure.witness','erasure.local_cleanup')
   and p_request#>>'{call,payload,physicalIncarnation}'=p_incarnation::text
   and atum_private.json_int(p_request#>'{call,payload,inventoryRevision}',1,9007199254740991) is not null) is not true then
   raise exception 'matrix_invalid' using errcode='22023';end if;
 op:=(p_request->>'operationId')::uuid;rev:=(p_request#>>'{call,payload,inventoryRevision}')::bigint;
 if p_request#>>'{call,operation}'='erasure.witness' then
   if not atum_private.json_keys_exact(p_request#>'{call,payload}',array['witness','physicalIncarnation','inventoryRevision']) then
     raise exception 'matrix_invalid' using errcode='22023';end if;
   w:=p_request#>'{call,payload,witness}';wop:=op;
   if (p_canonical::jsonb=w and atum_private.json_keys_exact(w,array['profile','operation_id','scope','runtime','items','complete','issued_at'])
     and w->>'profile'='atum.company-erasure-witness/1' and w->>'operation_id'=op::text
     and atum_private.json_keys_exact(w->'runtime',array['host_id','runtime_generation','agent_id'])
     and w#>>'{runtime,host_id}'=p_computer::text and atum_private.json_uuid(w#>'{runtime,agent_id}')
     and atum_private.json_int(w#>'{runtime,runtime_generation}',1,9007199254740991) is not null
     and jsonb_typeof(w->'complete')='boolean' and jsonb_typeof(w->'items')='array'
     and jsonb_array_length(w->'items')<=10000 and (w->>'issued_at')::timestamptz<=clock_timestamp()) is not true then
     raise exception 'matrix_invalid' using errcode='22023';end if;
 else
   if not atum_private.json_keys_exact(p_request#>'{call,payload}',array['witnessOperationId','physicalIncarnation','inventoryRevision'])
     or not atum_private.json_uuid(p_request#>'{call,payload,witnessOperationId}') or p_canonical is not null then
     raise exception 'matrix_invalid' using errcode='22023';end if;
   wop:=(p_request#>>'{call,payload,witnessOperationId}')::uuid;
   select witness into w from atum_private.company_host_erasure_receipts where operation=wop;
   if not found then raise exception 'matrix_denied' using errcode='42501';end if;
 end if;
 a:=(w#>>'{runtime,agent_id}')::uuid;g:=(w#>>'{runtime,runtime_generation}')::bigint;
 -- Retained G12 history must match the physical host and independently retired D5 intent.
 select intent.* into i from atum_private.company_private_cos_erasure_intents intent
   join atum_private.company_private_cos_pairs pair using(membership_incarnation)
   join atum_private.company_erasure_generations history on history.company=intent.company and history.agent=intent.agent
   where intent.agent=a and intent.company::text=w#>>'{scope,company_id}'
     and history.host=p_computer and history.host_incarnation=p_incarnation and history.generation=g
     and pair.state='retired' and intent.state in ('fenced_pending','verified_complete')
     and w->'scope'=jsonb_build_object('kind','pair','company_id',intent.company,'pair_id',intent.membership_incarnation,'incarnation',pair.membership_epoch)
   for update of intent;
 if not found then raise exception 'matrix_denied' using errcode='42501';end if;
 inv:=i.native_inventory;
 if inv->'sealed' is distinct from 'true'::jsonb or (inv->>'revision')::bigint is distinct from rev then
   raise exception 'matrix_denied' using errcode='42501';end if;
 select value into r from jsonb_array_elements(inv->'runtimes') where value->'runtime'=jsonb_build_object('hostId',p_computer,'agentId',a,'runtimeGeneration',g);
 if r is null then raise exception 'matrix_denied' using errcode='42501';end if;
 select * into prior from atum_private.company_host_erasure_receipts where operation=wop;
 if found and (prior.erasure<>i.erasure_id or prior.computer<>p_computer or prior.incarnation<>p_incarnation
   or prior.revision<>rev or prior.witness<>w or p_canonical is not null and prior.canonical<>p_canonical) then
   raise exception 'matrix_request_conflict' using errcode='PT409';end if;
 if p_request#>>'{call,operation}'='erasure.witness' then
   if prior.operation is not null then return prior.receipt;end if;
   insert into atum_private.company_host_erasure_receipts(operation,erasure,computer,incarnation,generation,agent,revision,witness,canonical,receipt)
     values(op,i.erasure_id,p_computer,p_incarnation,g,a,rev,w,p_canonical,jsonb_build_object(
       'profile','atum.company-erasure-witness/1','operationId',op,
       'witnessDigest',encode(extensions.digest(convert_to(p_canonical,'UTF8'),'sha256'),'hex'),
       'inventoryRevision',rev,'physicalIncarnation',p_incarnation,'localCleanup',true)) returning * into prior;
   return prior.receipt;
 end if;
 -- The native producer separately attests writers fenced + all exact local roots absent.
 -- Require full local coverage for this generation. Pending backups/derived items stay with D5.
 if prior.operation is null or exists(select 1 from jsonb_array_elements(r->'items') target
   where target->>'kind' in ('home','local_snapshot') and not exists(select 1 from jsonb_array_elements(w->'items') obs
     where obs-'state'-'observed_at'=target and obs->>'state' in ('deleted','absent')
       and (obs->>'observed_at')::timestamptz<=(w->>'issued_at')::timestamptz
       and (obs->>'observed_at')::timestamptz>=greatest(i.fenced_at,i.controller_fenced_at,i.local_cleanup_at))) then
   raise exception 'matrix_denied' using errcode='42501';end if;
 select min((value->>'observed_at')::timestamptz) into floor_time from jsonb_array_elements(w->'items')
   where value->>'kind' in ('home','local_snapshot');
 if floor_time is null then raise exception 'matrix_denied' using errcode='42501';end if;
 update atum_private.company_host_erasure_receipts set local_ack=true,observed_floor=floor_time where operation=wop;
 -- All independently inventoried generations must have their own host ACK at this revision.
 if not exists(select 1 from jsonb_array_elements(inv->'runtimes') entry where not exists(
   select 1 from atum_private.company_host_erasure_receipts ack where ack.erasure=i.erasure_id and ack.revision=rev and ack.local_ack
     and entry->'runtime'=jsonb_build_object('hostId',ack.computer,'agentId',ack.agent,'runtimeGeneration',ack.generation))) then
   update atum_private.company_private_cos_erasure_intents set
     controller_fenced_at=coalesce(controller_fenced_at,(select min(observed_floor) from atum_private.company_host_erasure_receipts where erasure=i.erasure_id and revision=rev and local_ack)),
     local_cleanup_at=coalesce(local_cleanup_at,(select min(observed_floor) from atum_private.company_host_erasure_receipts where erasure=i.erasure_id and revision=rev and local_ack)),
     backup_expected_at=coalesce(backup_expected_at,clock_timestamp()+interval '8 days'),next_check_at=clock_timestamp(),updated_at=clock_timestamp()
     where erasure_id=i.erasure_id;
 end if;
 return prior.receipt;
end $$;

create function atum.company_host_erasure_witnesses(p_erasure uuid) returns jsonb
language sql security definer set search_path=pg_catalog,pg_temp as $$
 select coalesce(jsonb_agg(jsonb_build_object('witness',r.witness,'receipt',r.receipt) order by r.received_at,r.operation),'[]'::jsonb)
 from (select distinct on (erasure,computer,agent,generation) * from atum_private.company_host_erasure_receipts
   order by erasure,computer,agent,generation,received_at desc,operation desc) r
 join atum_private.company_private_cos_erasure_intents i on i.erasure_id=r.erasure
 join atum_private.agent_runtime_hosts h on h.computer=r.computer and h.incarnation=r.incarnation
 join atum_private.company_erasure_generations g on g.company=i.company and g.agent=r.agent and g.host=r.computer
   and g.generation=r.generation and g.host_incarnation=r.incarnation
 where r.erasure=p_erasure and r.revision=(i.native_inventory->>'revision')::bigint
$$;
revoke all on function atum.company_host_erasure(uuid,uuid,text,jsonb,text),atum.company_host_erasure_witnesses(uuid)
 from public,anon,authenticated,service_role;
grant execute on function atum.company_host_erasure(uuid,uuid,text,jsonb,text),atum.company_host_erasure_witnesses(uuid) to service_role;
end $install$;
commit;
