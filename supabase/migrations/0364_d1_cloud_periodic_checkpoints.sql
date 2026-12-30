-- D1 steady-state cloud checkpoints.
--
-- The cloud participant reuses the agent-home archive bucket and authority fence,
-- but periodic checkpoints are deliberately disjoint from move-drain checkpoints:
-- reserve first, upload and verify exact bytes, then commit the HomeStore pointer,
-- checkpoint and placement generation in one transaction. The move-only 0302 RPCs
-- remain unchanged.
begin;
set local lock_timeout='10s';

do $guard$
begin
  if to_regprocedure('atum.agent_home_cloud_checkpoint_reserve(uuid,uuid,jsonb,boolean)') is not null
    or to_regprocedure('atum.agent_home_cloud_standing(uuid,text,uuid)') is not null then
    raise exception '0364 apply refused: already applied or partial state';
  end if;
  if to_regclass('atum_private.agent_home_checkpoint_archives') is null
    or to_regclass('atum_private.cloud_agent_home') is null
    or to_regprocedure('atum.agent_home_authority_admit(uuid,uuid,text,jsonb,text,boolean)') is null
    or to_regprocedure('atum_private.agent_home_replay_admit(uuid,text,jsonb)') is null
    or to_regprocedure('atum_private.agent_home_cloud_meta_seed(uuid)') is null
    or to_regprocedure('atum.agent_home_cloud_participant_context(uuid,text,uuid)') is null then
    raise exception '0364 refused: agent-home 2.5 cloud/archive authority is required';
  end if;
end
$guard$;

create function atum.agent_home_cloud_checkpoint_reserve(
  p_owner uuid,p_agent uuid,p_input jsonb,p_signature_valid boolean
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare
  p atum_private.agent_home_placements;
  c atum_private.agent_home_checkpoints;
  admitted jsonb;
  v_replay text;
  v_checkpoint uuid;
  v_revision bigint;
  v_meta jsonb;
begin
  if p_input is null or p_signature_valid is not true
    or not atum_private.json_keys_exact(p_input,
      array['meta','checkpointId','expectedPlacementRevision','fence'])
    or not atum_private.json_uuid(p_input->'checkpointId')
    or p_input->'meta'->>'signer'<>'cloud_workload'
    or atum_private.json_int(p_input->'expectedPlacementRevision',1,9007199254740991) is null then
    raise exception 'agent_home_invalid' using errcode='22023';
  end if;
  v_checkpoint:=(p_input->>'checkpointId')::uuid;
  v_revision:=(p_input->>'expectedPlacementRevision')::bigint;
  v_meta:=p_input->'meta';
  select * into p from atum_private.agent_home_placements
    where owner_principal=p_owner and agent_principal=p_agent for update;
  if not found or p.state<>'active' or p.location_kind<>'cloud'
    or p.active_move_id is not null or p.placement_revision<>v_revision then
    return jsonb_build_object('outcome','refused','reason','stale_revision');
  end if;
  admitted:=atum.agent_home_authority_admit(p_owner,p_agent,'checkpoint',p_input->'fence',
    v_meta->>'signerKeyId',p_signature_valid);
  if admitted->>'outcome'<>'accepted' then return admitted; end if;
  if (p_input->'fence'->>'homeEpoch')::bigint<>p.home_epoch then
    return jsonb_build_object('outcome','refused','reason','stale_epoch');
  end if;
  update atum_private.agent_home_checkpoints set state='failed',failure_reason='reservation_expired'
    where home_id=p.home_id and state='reserved'
      and reserved_at<=clock_timestamp()-interval '15 minutes';
  select * into c from atum_private.agent_home_checkpoints where checkpoint_id=v_checkpoint for update;
  if found then
    if c.home_id<>p.home_id or c.generation<>p.selected_generation+1
      or c.parent_generation<>p.selected_generation or c.producing_home_epoch<>p.home_epoch
      or c.expected_placement_revision<>p.placement_revision or c.move_id is not null then
      raise exception 'agent_home_idempotency_conflict' using errcode='PT409';
    end if;
    if c.state<>'reserved' then raise exception 'agent_home_checkpoint_terminal' using errcode='PT409'; end if;
    return jsonb_build_object('outcome','reserved','checkpointId',c.checkpoint_id,
      'generation',c.generation,'parentGeneration',c.parent_generation,
      'homeEpoch',c.producing_home_epoch,'placementRevision',c.expected_placement_revision);
  end if;
  v_replay:=atum_private.agent_home_replay_admit(null,v_meta->>'signerKeyId',jsonb_build_object(
    'commandId',v_meta->'commandId','sequence',v_meta->'sequence','issuedAt',v_meta->'issuedAt',
    'expiresAt',v_meta->'expiresAt','nonce',v_meta->'nonce'));
  if v_replay<>'accepted' then return jsonb_build_object('outcome','refused','reason',v_replay); end if;
  if exists(select 1 from atum_private.agent_home_checkpoints
      where home_id=p.home_id and state='reserved') then
    return jsonb_build_object('outcome','refused','reason','checkpoint_busy');
  end if;
  insert into atum_private.agent_home_checkpoints(checkpoint_id,home_id,owner_principal,
    agent_principal,generation,parent_generation,producing_home_epoch,
    expected_placement_revision,move_id,state)
  values(v_checkpoint,p.home_id,p_owner,p_agent,p.selected_generation+1,p.selected_generation,
    p.home_epoch,p.placement_revision,null,'reserved') returning * into c;
  return jsonb_build_object('outcome','reserved','checkpointId',c.checkpoint_id,
    'generation',c.generation,'parentGeneration',c.parent_generation,
    'homeEpoch',c.producing_home_epoch,'placementRevision',c.expected_placement_revision);
end
$fn$;

create function atum.agent_home_cloud_checkpoint_archive_upload_begin(
  p_owner uuid,p_agent uuid,p_checkpoint uuid,p_generation bigint,p_byte_size bigint
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare
  p atum_private.agent_home_placements;
  c atum_private.agent_home_checkpoints;
  a atum_private.agent_home_checkpoint_archives;
  e record;
  v_token uuid:=gen_random_uuid();
  v_path text;
begin
  if p_checkpoint is null or p_generation is null or p_byte_size not between 1 and 2147483648 then
    raise exception 'agent_home_invalid' using errcode='22023';
  end if;
  select * into p from atum_private.agent_home_placements
    where owner_principal=p_owner and agent_principal=p_agent for update;
  select * into c from atum_private.agent_home_checkpoints
    where checkpoint_id=p_checkpoint and home_id=p.home_id for update;
  select * into e from atum_private.agent_home_current_executor(p_owner,p_agent);
  if not found or c.checkpoint_id is null or p.state<>'active' or p.location_kind<>'cloud' or p.active_move_id is not null
    or e.executor is null or e.location_kind<>'cloud' or c.state<>'reserved' or c.move_id is not null
    or c.generation<>p_generation or c.generation<>p.selected_generation+1
    or c.parent_generation<>p.selected_generation or c.producing_home_epoch<>p.home_epoch
    or c.expected_placement_revision<>p.placement_revision then
    raise exception 'agent_home_denied' using errcode='42501';
  end if;
  select * into a from atum_private.agent_home_checkpoint_archives
    where checkpoint_id=p_checkpoint for update;
  if found and a.state='ready' then
    if a.byte_size<>p_byte_size then return jsonb_build_object('outcome','conflict'); end if;
    return jsonb_build_object('outcome','stored','homeId',a.home_id,'checkpointId',a.checkpoint_id,
      'generation',a.generation,'bucket',a.storage_bucket,'path',a.storage_path,
      'bytes',a.byte_size,'sha256',a.archive_sha256,'rootVersion',a.root_version);
  end if;
  if found and a.upload_expires_at>clock_timestamp() then
    return jsonb_build_object('outcome','busy','retryAfterSeconds',greatest(1,
      ceil(extract(epoch from a.upload_expires_at-clock_timestamp()))::integer));
  end if;
  v_path:='agent-home/v2.1/'||p_owner::text||'/'||p_agent::text||'/'||p.home_id::text
    ||'/generations/'||p_generation::text||'/'||p_checkpoint::text||'.'||v_token::text||'.sealed';
  insert into atum_private.agent_home_checkpoint_archives(checkpoint_id,home_id,owner_principal,
    agent_principal,generation,storage_path,byte_size,root_version,state,upload_token,upload_expires_at)
  values(p_checkpoint,p.home_id,p_owner,p_agent,p_generation,v_path,p_byte_size,1,'uploading',v_token,
    clock_timestamp()+interval '90 seconds')
  on conflict(checkpoint_id) do update set storage_path=excluded.storage_path,
    byte_size=excluded.byte_size,root_version=excluded.root_version,state='uploading',
    archive_sha256=null,manifest_sha256=null,upload_token=excluded.upload_token,
    upload_expires_at=excluded.upload_expires_at,updated_at=clock_timestamp()
  returning * into a;
  return jsonb_build_object('outcome','upload','homeId',a.home_id,'checkpointId',a.checkpoint_id,
    'generation',a.generation,'bucket',a.storage_bucket,'path',a.storage_path,
    'uploadToken',a.upload_token,
    'uploadExpiresAt',floor(extract(epoch from a.upload_expires_at)*1000)::bigint,
    'rootVersion',a.root_version);
end
$fn$;

create function atum.agent_home_cloud_checkpoint_archive_upload_check(
  p_owner uuid,p_agent uuid,p_checkpoint uuid,p_generation bigint,p_upload_token uuid,p_byte_size bigint
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare
  p atum_private.agent_home_placements;
  c atum_private.agent_home_checkpoints;
  a atum_private.agent_home_checkpoint_archives;
begin
  select * into p from atum_private.agent_home_placements
    where owner_principal=p_owner and agent_principal=p_agent;
  select * into c from atum_private.agent_home_checkpoints
    where checkpoint_id=p_checkpoint and home_id=p.home_id;
  select * into a from atum_private.agent_home_checkpoint_archives
    where checkpoint_id=p_checkpoint and home_id=p.home_id and generation=p_generation;
  if not found or p.state<>'active' or p.location_kind<>'cloud' or p.active_move_id is not null
    or c.state not in ('reserved','committed') or c.move_id is not null
    or c.producing_home_epoch<>p.home_epoch or a.byte_size<>p_byte_size then
    return jsonb_build_object('outcome','conflict');
  end if;
  if a.state='ready' then return jsonb_build_object('outcome','stored','homeId',a.home_id,
    'checkpointId',a.checkpoint_id,'generation',a.generation,'bucket',a.storage_bucket,
    'path',a.storage_path,'bytes',a.byte_size,'sha256',a.archive_sha256,
    'rootVersion',a.root_version); end if;
  if a.upload_token is distinct from p_upload_token or a.upload_expires_at<=clock_timestamp() then
    return jsonb_build_object('outcome','conflict');
  end if;
  return jsonb_build_object('outcome','upload','homeId',a.home_id,'checkpointId',a.checkpoint_id,
    'generation',a.generation,'bucket',a.storage_bucket,'path',a.storage_path,
    'uploadToken',a.upload_token,
    'uploadExpiresAt',floor(extract(epoch from a.upload_expires_at)*1000)::bigint,
    'rootVersion',a.root_version);
end
$fn$;

create function atum.agent_home_cloud_checkpoint_archive_upload_complete(
  p_owner uuid,p_agent uuid,p_checkpoint uuid,p_generation bigint,p_upload_token uuid,
  p_byte_size bigint,p_archive_sha256 text
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare
  p atum_private.agent_home_placements;
  c atum_private.agent_home_checkpoints;
  a atum_private.agent_home_checkpoint_archives;
begin
  if p_upload_token is null or p_byte_size not between 1 and 2147483648
    or coalesce(p_archive_sha256,'') !~ '^[a-f0-9]{64}$' then
    raise exception 'agent_home_invalid' using errcode='22023';
  end if;
  select * into p from atum_private.agent_home_placements
    where owner_principal=p_owner and agent_principal=p_agent for update;
  select * into c from atum_private.agent_home_checkpoints
    where checkpoint_id=p_checkpoint and home_id=p.home_id for update;
  select * into a from atum_private.agent_home_checkpoint_archives
    where checkpoint_id=p_checkpoint and home_id=p.home_id and generation=p_generation for update;
  if not found or p.state<>'active' or p.location_kind<>'cloud' or p.active_move_id is not null
    or c.state<>'reserved' or c.move_id is not null or c.producing_home_epoch<>p.home_epoch
    or c.expected_placement_revision<>p.placement_revision or a.state<>'uploading'
    or a.upload_token is distinct from p_upload_token or a.upload_expires_at<=clock_timestamp()
    or a.byte_size<>p_byte_size then
    raise exception 'agent_home_archive_conflict' using errcode='PT409';
  end if;
  update atum_private.agent_home_checkpoint_archives set state='ready',
    archive_sha256=p_archive_sha256,upload_token=null,upload_expires_at=null,
    updated_at=clock_timestamp() where checkpoint_id=p_checkpoint returning * into a;
  return jsonb_build_object('outcome','stored','bytes',a.byte_size,'sha256',a.archive_sha256,
    'rootVersion',a.root_version);
end
$fn$;

create function atum.agent_home_cloud_periodic_checkpoint_commit(
  p_owner uuid,p_agent uuid,p_checkpoint uuid,p_capture jsonb,p_home jsonb,p_signature_valid boolean
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare
  p atum_private.agent_home_placements;
  c atum_private.agent_home_checkpoints;
  a atum_private.agent_home_checkpoint_archives;
  h atum_private.cloud_agent_home;
  e record;
  admitted jsonb;
  v_replay text;
  v_generation bigint;
  v_parent bigint;
  v_revision bigint;
begin
  if p_checkpoint is null or p_capture is null or p_home is null or p_signature_valid is not true
    or p_capture->'meta'->>'signer'<>'cloud_workload'
    or p_capture->>'reason' not in ('cadence_dirty','idle') then
    raise exception 'agent_home_invalid' using errcode='22023';
  end if;
  select * into p from atum_private.agent_home_placements
    where owner_principal=p_owner and agent_principal=p_agent for update;
  select * into c from atum_private.agent_home_checkpoints
    where checkpoint_id=p_checkpoint and home_id=p.home_id for update;
  if c.state='committed' then
    if c.generation=(p_capture->>'generation')::bigint
      and c.parent_generation=(p_capture->>'parentGeneration')::bigint
      and c.manifest_sha256=p_capture->>'manifestSha256' then
      return jsonb_build_object('_platformSequence',atum_private.agent_home_platform_sequence_next(p_owner,p_agent),
        'fence',p_capture->'fence','expectedHomeEpoch',c.producing_home_epoch,
        'expectedPlacementRevision',c.expected_placement_revision,
        'nextPlacementRevision',p.placement_revision,'generation',c.generation,
        'selectedGenerationBefore',c.parent_generation,'parentGeneration',c.parent_generation,
        'producingHomeEpoch',c.producing_home_epoch,'eraseEpoch',p.erase_epoch,
        'manifestSha256',c.manifest_sha256,'uploadVerified',true,'outcome','already_committed');
    end if;
    raise exception 'agent_home_idempotency_conflict' using errcode='PT409';
  end if;
  if not found or p.state<>'active' or p.location_kind<>'cloud' or p.active_move_id is not null
    or c.state<>'reserved' or c.move_id is not null then
    return jsonb_build_object('outcome','refused','reason','stale_revision');
  end if;
  admitted:=atum.agent_home_authority_admit(p_owner,p_agent,'checkpoint',p_capture->'fence',
    p_capture->'meta'->>'signerKeyId',p_signature_valid);
  if admitted->>'outcome'<>'accepted' then return admitted; end if;
  v_generation:=atum_private.json_int(p_capture->'generation',1,9007199254740991);
  v_parent:=atum_private.json_int(p_capture->'parentGeneration',1,9007199254740991);
  v_revision:=atum_private.json_int(p_capture->'expectedPlacementRevision',1,9007199254740991);
  if v_generation is null or v_parent is null or v_generation<>v_parent+1
    or c.generation<>v_generation or c.parent_generation<>v_parent
    or c.producing_home_epoch<>p.home_epoch or c.expected_placement_revision<>p.placement_revision
    or v_parent<>p.selected_generation or v_revision<>p.placement_revision
    or p_capture->'fence'->>'homeId'<>p.home_id::text
    or (p_capture->'fence'->>'homeEpoch')::bigint<>p.home_epoch
    or p_capture->>'manifestSha256'<>p_home->>'manifestSha256'
    or not atum_private.cloud_agent_home_ref_valid(p_home,p_owner,p_agent,v_generation) then
    return jsonb_build_object('outcome','stale_revision');
  end if;
  select * into a from atum_private.agent_home_checkpoint_archives
    where checkpoint_id=c.checkpoint_id and home_id=p.home_id and generation=v_generation
      and state='ready' and archive_sha256 is not null for update;
  if not found then
    return jsonb_build_object('_platformSequence',atum_private.agent_home_platform_sequence_next(p_owner,p_agent),
      'fence',p_capture->'fence','expectedHomeEpoch',c.producing_home_epoch,
      'expectedPlacementRevision',c.expected_placement_revision,
      'nextPlacementRevision',p.placement_revision,'generation',c.generation,
      'selectedGenerationBefore',p.selected_generation,'parentGeneration',c.parent_generation,
      'producingHomeEpoch',c.producing_home_epoch,'eraseEpoch',p.erase_epoch,
      'manifestSha256',p_capture->>'manifestSha256','uploadVerified',false,
      'outcome','verification_failed');
  end if;
  select * into h from atum_private.cloud_agent_home
    where owner_principal=p_owner and agent_principal=p_agent for update;
  select * into e from atum_private.agent_home_current_executor(p_owner,p_agent);
  if not found or h.agent_principal is null or h.generation<>v_parent
    or e.executor is null or e.location_kind<>'cloud'
    or e.executor_term<>(p_capture->'fence'->>'executorTerm')::bigint then
    return jsonb_build_object('outcome','stale_revision');
  end if;
  v_replay:=atum_private.agent_home_replay_admit(null,p_capture->'meta'->>'signerKeyId',jsonb_build_object(
    'commandId',p_capture->'meta'->'commandId','sequence',p_capture->'meta'->'sequence',
    'issuedAt',p_capture->'meta'->'issuedAt','expiresAt',p_capture->'meta'->'expiresAt',
    'nonce',p_capture->'meta'->'nonce'));
  if v_replay<>'accepted' then return jsonb_build_object('outcome','refused','reason',v_replay); end if;
  insert into atum_private.cloud_agent_home_history select h.*
    on conflict(agent_principal,generation) do nothing;
  update atum_private.cloud_agent_home set generation=v_generation,
    manifest_key=p_home->>'manifestKey',manifest_sha256=p_home->>'manifestSha256',
    size_bytes=(p_home->>'sizeBytes')::bigint,image_digest=p_home->>'imageDigest',
    config_digest=p_home->>'configDigest',quiesced=(p_home->>'quiesced')::boolean,
    parent_generation=v_parent,committed_lease_generation=e.executor_term,
    committed_invocation=null,committed_at=clock_timestamp()
    where agent_principal=p_agent;
  update atum_private.agent_home_checkpoints set state='committed',
    manifest_sha256=p_capture->>'manifestSha256',upload_verified=true,committed_at=clock_timestamp()
    where checkpoint_id=c.checkpoint_id returning * into c;
  update atum_private.agent_home_checkpoint_archives
    set manifest_sha256=c.manifest_sha256,updated_at=clock_timestamp()
    where checkpoint_id=c.checkpoint_id;
  update atum_private.agent_home_placements set selected_generation=v_generation,
    placement_revision=placement_revision+1,updated_at=clock_timestamp()
    where home_id=p.home_id returning * into p;
  return jsonb_build_object('_platformSequence',atum_private.agent_home_platform_sequence_next(p_owner,p_agent),
    'fence',p_capture->'fence','expectedHomeEpoch',c.producing_home_epoch,
    'expectedPlacementRevision',c.expected_placement_revision,
    'nextPlacementRevision',p.placement_revision,'generation',c.generation,
    'selectedGenerationBefore',c.parent_generation,'parentGeneration',c.parent_generation,
    'producingHomeEpoch',c.producing_home_epoch,'eraseEpoch',p.erase_epoch,
    'manifestSha256',c.manifest_sha256,'uploadVerified',true,'outcome','committed');
end
$fn$;

create function atum.agent_home_cloud_standing(
  p_controller uuid,p_credential_digest text,p_executor uuid
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare
  context jsonb;
  p atum_private.agent_home_placements;
  c atum_private.agent_home_checkpoints;
  a atum_private.agent_home_checkpoint_archives;
  archive jsonb;
begin
  context:=atum.agent_home_cloud_participant_context(p_controller,p_credential_digest,p_executor);
  select * into p from atum_private.agent_home_placements
    where owner_principal=(context->>'ownerPrincipal')::uuid
      and agent_principal=(context->>'agentPrincipal')::uuid for share;
  if not found or p.state<>'active' or p.location_kind<>'cloud' or p.active_move_id is not null then
    return null;
  end if;
  select checkpoint.* into c
  from atum_private.agent_home_checkpoints checkpoint
  join atum_private.agent_home_checkpoint_archives stored
    on stored.checkpoint_id=checkpoint.checkpoint_id and stored.home_id=checkpoint.home_id
  where checkpoint.home_id=p.home_id and checkpoint.generation=p.selected_generation
    and checkpoint.state='committed' and checkpoint.upload_verified
    and stored.state='ready' and stored.generation=checkpoint.generation
    and stored.manifest_sha256=checkpoint.manifest_sha256
  order by checkpoint.generation desc limit 1;
  if c.checkpoint_id is not null then
    select * into a from atum_private.agent_home_checkpoint_archives
      where checkpoint_id=c.checkpoint_id;
  end if;
  archive:=case when c.checkpoint_id is null then null else jsonb_build_object(
    'generation',c.generation,'manifestSha256',c.manifest_sha256,
    'archiveSha256',a.archive_sha256,'bytes',a.byte_size) end;
  return jsonb_build_object('placement',atum_private.agent_home_placement_json(p),
    'latestVerifiedArchive',archive);
end
$fn$;

revoke all on function
  atum.agent_home_cloud_checkpoint_reserve(uuid,uuid,jsonb,boolean),
  atum.agent_home_cloud_checkpoint_archive_upload_begin(uuid,uuid,uuid,bigint,bigint),
  atum.agent_home_cloud_checkpoint_archive_upload_check(uuid,uuid,uuid,bigint,uuid,bigint),
  atum.agent_home_cloud_checkpoint_archive_upload_complete(uuid,uuid,uuid,bigint,uuid,bigint,text),
  atum.agent_home_cloud_periodic_checkpoint_commit(uuid,uuid,uuid,jsonb,jsonb,boolean),
  atum.agent_home_cloud_standing(uuid,text,uuid)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function
  atum.agent_home_cloud_checkpoint_reserve(uuid,uuid,jsonb,boolean),
  atum.agent_home_cloud_checkpoint_archive_upload_begin(uuid,uuid,uuid,bigint,bigint),
  atum.agent_home_cloud_checkpoint_archive_upload_check(uuid,uuid,uuid,bigint,uuid,bigint),
  atum.agent_home_cloud_checkpoint_archive_upload_complete(uuid,uuid,uuid,bigint,uuid,bigint,text),
  atum.agent_home_cloud_periodic_checkpoint_commit(uuid,uuid,uuid,jsonb,jsonb,boolean),
  atum.agent_home_cloud_standing(uuid,text,uuid)
  to service_role;

commit;
