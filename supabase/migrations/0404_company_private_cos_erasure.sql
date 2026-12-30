-- T5 erasure authority: a due membership incarnation authorizes one immutable
-- owner/agent prefix. The cloud controller may request/observe and attest only
-- its local cleanup; only the trusted platform worker can fence, verify S3 and
-- create the generic home tombstone used by /purge.
-- Threat model: erasure completeness covers the legitimate controller, crashes, retries, races,
-- and AWS listing/snapshot eventual consistency. A compromised executor host is out of scope: it
-- already possessed plaintext and could retain a copy. The executor still has Get/Put only and an
-- explicit bucket-policy delete deny; the controller's durable local fence stops legitimate writes.
begin;
set local lock_timeout='10s';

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
    or h.home_id is null or p.state<>'retired' or p.purge_at>clock_timestamp()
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
declare lease atum_private.company_private_cos_erasure_runner;r record;items jsonb;
begin
  if p_worker is null or p_limit not between 1 and 10 then raise exception 'matrix_invalid';end if;
  select * into lease from atum_private.company_private_cos_erasure_runner where singleton for update;
  if lease.worker is not null and lease.worker<>p_worker and lease.lease_expires_at>clock_timestamp() then
    return jsonb_build_object('schemaVersion',1,'workerId',p_worker,'items','[]'::jsonb);
  end if;
  update atum_private.company_private_cos_erasure_runner set worker=p_worker,
    lease_expires_at=clock_timestamp()+interval '4 minutes',updated_at=clock_timestamp() where singleton;
  for r in select p.membership_incarnation from atum_private.company_private_cos_pairs p
    join atum_private.company_private_cos_identity_jobs j using(membership_incarnation)
    join atum_private.company_private_cos_bindings b using(membership_incarnation)
    where p.state='retired' and p.purge_at<=clock_timestamp()
      and not exists(select 1 from atum_private.company_private_cos_erasure_intents i
        where i.membership_incarnation=p.membership_incarnation)
    order by p.purge_at limit p_limit loop
    perform atum_private.company_private_cos_erasure_authorize_one(r.membership_incarnation);
  end loop;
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
commit;
