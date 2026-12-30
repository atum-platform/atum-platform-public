-- Agent home 2.3: fenced Matrix publication without an invocation or occurrence ID.
--
-- The five closed publication kinds reuse the 0281/0284 outbox worker. Authority is still the
-- current home epoch, executor term, lease, placement revision and pinned signer. A requested move
-- accepts source rows until drain acknowledgement; the existing worker may finish those rows after
-- drain, and the existing move commit waits until every row is terminal.
-- Rollback: supabase/rollbacks/0300_agent_home_unledgered_publication.down.sql.
begin;
set local lock_timeout = '10s';

do $guard$
begin
  if to_regprocedure('atum.agent_home_unledgered_publication_enqueue(uuid,uuid,jsonb,text,boolean,text,text)') is not null
    or exists(select 1 from information_schema.columns where table_schema='atum_private'
      and table_name='agent_home_publication_outbox' and column_name='publication_kind') then
    raise exception '0300 apply refused: unledgered publication authority already exists';
  end if;
  if to_regclass('atum_private.agent_home_publication_outbox') is null
    or to_regclass('atum_private.agent_home_publication_payloads') is null
    or to_regprocedure('atum.agent_home_authority_admit(uuid,uuid,text,jsonb,text,boolean)') is null
    or to_regprocedure('atum.agent_home_publication_claim_one(uuid,text,integer)') is null
    or to_regprocedure('atum.agent_home_publication_lease(uuid,text,uuid,integer)') is null
    or to_regprocedure('atum.agent_home_publication_complete(uuid,text,uuid,text)') is null then
    raise exception '0300 refused: apply 0280, 0281 and 0284 first';
  end if;
end $guard$;

alter table atum_private.agent_home_publication_outbox
  drop constraint agent_home_publication_outbox_operation_kind_check,
  alter column operation_id drop not null,
  add column publication_kind text,
  add column client_key text,
  add column payload_bytes integer,
  add column executor_lease_expires_at_platform bigint,
  add column idempotency_superseded_at timestamptz,
  add constraint agent_home_publication_outbox_operation_kind_check
    check (operation_kind in ('invocation','job','unledgered')),
  add constraint agent_home_publication_identity_shape check (
    operation_kind in ('invocation','job') and operation_id is not null
      and publication_kind is null and client_key is null and payload_bytes is null
      and executor_lease_expires_at_platform is null and idempotency_superseded_at is null
    or operation_kind='unledgered' and operation_id is null
      and publication_kind is not null
      and publication_kind in ('notice','routine_result','group_notice','task_event','task_file')
      and client_key is not null and client_key ~ '^[!-~]+$' and length(client_key) between 1 and 255
      and payload_bytes is not null and payload_bytes between 2 and 131072
      and executor_lease_expires_at_platform is not null
      and executor_lease_expires_at_platform between 0 and 9007199254740991
  ),
  add constraint agent_home_publication_superseded_shape check (
    idempotency_superseded_at is null
    or operation_kind='unledgered' and state='refused' and event_id is null
  );
create unique index agent_home_unledgered_publication_once
  on atum_private.agent_home_publication_outbox(home_id,publication_kind,client_key)
  where operation_kind='unledgered' and idempotency_superseded_at is null;

-- Preserve the exact pre-0300 definition for rollback. The public replacement accepts the old
-- operation-bearing fence byte-for-byte and adds one operation-free kind for this lane.
alter function atum.agent_home_authority_admit(uuid,uuid,text,jsonb,text,boolean) set schema atum_private;
alter function atum_private.agent_home_authority_admit(uuid,uuid,text,jsonb,text,boolean)
  rename to agent_home_authority_admit_pre_0300;

create function atum.agent_home_authority_admit(p_owner uuid,p_agent uuid,p_kind text,p_fence jsonb,
  p_signer_key_id text,p_signature_valid boolean)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare p atum_private.agent_home_placements; m atum_private.agent_home_moves; e record;
  k atum_private.agent_home_mac_executor_keys; v_operation_kind text; v_operation_id uuid;
  v_home uuid; v_epoch bigint; v_term bigint; v_lease uuid; v_expiry bigint; v_unledgered boolean;
begin
  v_unledgered:=p_kind='unledgered_publication';
  if p_kind not in ('work_admission','checkpoint','connector_effect','device_effect','matrix_publication','unledgered_publication')
    or p_fence is null or jsonb_typeof(p_fence)<>'object'
    or not atum_private.json_uuid(p_fence->'agentPrincipal') or not atum_private.json_uuid(p_fence->'homeId')
    or not atum_private.json_uuid(p_fence->'leaseId')
    or v_unledgered and not atum_private.json_keys_exact(p_fence,
      array['ownerUserId','agentPrincipal','homeId','homeEpoch','executorTerm','leaseId','leaseExpiresAtPlatform'])
    or not v_unledgered and (
      not atum_private.json_keys_exact(p_fence,
        array['ownerUserId','agentPrincipal','homeId','homeEpoch','executorTerm','leaseId','leaseExpiresAtPlatform','operation'])
      or jsonb_typeof(p_fence->'operation')<>'object'
      or not atum_private.json_keys_exact(p_fence->'operation',array['kind','id'])
      or p_fence->'operation'->>'kind' not in ('invocation','job')
      or not atum_private.json_uuid(p_fence->'operation'->'id')
    ) then
    return jsonb_build_object('outcome','refused','reason','wrong_operation');
  end if;
  select * into p from atum_private.agent_home_placements where owner_principal=p_owner and agent_principal=p_agent;
  if not found or p.state<>'active' then return jsonb_build_object('outcome','refused','reason','wrong_agent'); end if;
  if exists(select 1 from atum_private.agent_home_tombstones where home_id=p.home_id) then
    return jsonb_build_object('outcome','refused','reason','wrong_home');
  end if;
  if p_fence->>'ownerUserId' is distinct from
      (select matrix_user from atum_private.human_matrix_users where principal=p_owner) then
    return jsonb_build_object('outcome','refused','reason','wrong_owner');
  end if;
  if (p_fence->>'agentPrincipal')::uuid<>p_agent then
    return jsonb_build_object('outcome','refused','reason','wrong_agent');
  end if;
  v_home:=(p_fence->>'homeId')::uuid;
  if v_home<>p.home_id then return jsonb_build_object('outcome','refused','reason','wrong_home'); end if;
  v_epoch:=atum_private.json_int(p_fence->'homeEpoch',1,9007199254740991);
  if v_epoch is null or v_epoch<>p.home_epoch then
    return jsonb_build_object('outcome','refused','reason','stale_home_epoch');
  end if;
  select * into e from atum_private.agent_home_current_executor(p_owner,p_agent);
  v_term:=atum_private.json_int(p_fence->'executorTerm',1,9007199254740991);
  if e.executor is null or v_term is null or v_term<>e.executor_term then
    return jsonb_build_object('outcome','refused','reason','stale_executor_term');
  end if;
  v_lease:=(p_fence->>'leaseId')::uuid;
  if v_lease<>e.lease_id then return jsonb_build_object('outcome','refused','reason','wrong_lease'); end if;
  v_expiry:=atum_private.json_int(p_fence->'leaseExpiresAtPlatform',0,9007199254740991);
  if v_expiry is null or v_expiry<>floor(extract(epoch from e.lease_expires)*1000)::bigint
    or e.lease_expires<=clock_timestamp() then
    return jsonb_build_object('outcome','refused','reason','lease_expired');
  end if;
  if p.location_kind<>e.location_kind or p.location_device_service_id is distinct from
      (case when e.location_kind='mac' then e.device_service else null end) then
    return jsonb_build_object('outcome','refused','reason','wrong_signer_location');
  end if;
  if not coalesce(p_signature_valid,false) then
    return jsonb_build_object('outcome','refused','reason','bad_signature');
  end if;
  if p.location_kind='mac' then
    select * into k from atum_private.agent_home_mac_executor_keys
      where device_service_id=p.location_device_service_id and status='active';
    if not found or k.key_id is distinct from p_signer_key_id then
      return jsonb_build_object('outcome','refused','reason','unpinned_signer_key');
    end if;
  elsif not exists(select 1 from atum_private.cloud_controller_signing_keys
      where key_id=p_signer_key_id and state='active') then
    return jsonb_build_object('outcome','refused','reason','unpinned_signer_key');
  end if;
  if not v_unledgered then
    v_operation_kind:=p_fence->'operation'->>'kind';
    v_operation_id:=(p_fence->'operation'->>'id')::uuid;
  end if;
  if p.active_move_id is not null then
    select * into m from atum_private.agent_home_moves where move_id=p.active_move_id;
    if m.status in ('draining','ready_to_commit') then
      if p_kind in ('work_admission','connector_effect','device_effect','unledgered_publication') then
        return jsonb_build_object('outcome','refused','reason','move_in_progress');
      end if;
      if p_kind='checkpoint' and (m.drain_operation_kind is distinct from v_operation_kind
          or m.drain_operation_id is distinct from v_operation_id) then
        return jsonb_build_object('outcome','refused','reason','wrong_operation');
      end if;
    end if;
  end if;
  if p_kind in ('checkpoint','unledgered_publication') then
    return jsonb_build_object('outcome','accepted','reason','current_authority');
  end if;
  if v_operation_kind='invocation' then
    perform 1 from atum.matrix_invocations where fence=v_operation_id and owner=p_owner and agent=p_agent
      and executor=e.executor and state in ('claimed','dispatched','completed') for share;
  else
    perform 1 from atum_private.cloud_occurrences where id=v_operation_id and owner=p_owner and agent=p_agent
      and executor=e.executor and state in ('claimed','completed') for share;
  end if;
  if not found then return jsonb_build_object('outcome','refused','reason','wrong_operation'); end if;
  return jsonb_build_object('outcome','accepted','reason','current_authority');
end $fn$;

create function atum.agent_home_unledgered_publication_enqueue(
  p_owner uuid,p_agent uuid,p_input jsonb,p_signer_key_id text,p_signature_valid boolean,
  p_event_type text,p_payload_base64 text
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare p atum_private.agent_home_placements; m atum_private.agent_home_moves;
  o atum_private.agent_home_publication_outbox;
  admitted jsonb; v_payload bytea; v_json jsonb; v_replay text;
begin
  if p_input is null or not atum_private.json_keys_exact(p_input,array[
      'fence','expectedPlacementRevision','moveSerializationRevision','outboxId','publicationKind',
      'clientKey','roomId','transactionId','payloadSha256','payloadBytes','replay'])
    or jsonb_typeof(p_input->'fence')<>'object'
    or not atum_private.json_keys_exact(p_input->'fence',
      array['ownerUserId','agentPrincipal','homeId','homeEpoch','executorTerm','leaseId','leaseExpiresAtPlatform'])
    or not atum_private.json_uuid(p_input->'fence'->'agentPrincipal')
    or not atum_private.json_uuid(p_input->'fence'->'homeId')
    or not atum_private.json_uuid(p_input->'fence'->'leaseId')
    or not atum_private.json_uuid(p_input->'outboxId')
    or p_input->>'publicationKind' not in ('notice','routine_result','group_notice','task_event','task_file')
    or jsonb_typeof(p_input->'clientKey')<>'string'
    or coalesce(p_input->>'clientKey','') !~ '^[!-~]+$'
    or length(coalesce(p_input->>'clientKey','')) not between 1 and 255
    or coalesce(p_input->>'roomId','') !~ '^![!-~]+$' or length(p_input->>'roomId')>1024
    or jsonb_typeof(p_input->'transactionId')<>'string'
    or length(coalesce(p_input->>'transactionId','')) not between 1 and 255
    or coalesce(p_input->>'payloadSha256','') !~ '^[a-f0-9]{64}$'
    or atum_private.json_int(p_input->'payloadBytes',2,131072) is null
    or atum_private.json_int(p_input->'expectedPlacementRevision',1,9007199254740991) is null
    or atum_private.json_int(p_input->'moveSerializationRevision',1,9007199254740991) is null
    or p_event_type not in ('m.room.message','m.room.encrypted')
    or p_payload_base64 is null or length(p_payload_base64) not between 4 and 174764
    or p_payload_base64 !~ '^[A-Za-z0-9+/]*={0,2}$' then
    raise exception 'agent_home_invalid' using errcode='22023';
  end if;
  begin
    v_payload:=decode(p_payload_base64,'base64');
    v_json:=convert_from(v_payload,'UTF8')::jsonb;
  exception when others then
    raise exception 'agent_home_invalid' using errcode='22023';
  end;
  if octet_length(v_payload)<>atum_private.json_int(p_input->'payloadBytes',2,131072)
    or jsonb_typeof(v_json)<>'object'
    or encode(extensions.digest(v_payload,'sha256'),'hex') is distinct from p_input->>'payloadSha256' then
    raise exception 'agent_home_invalid' using errcode='22023';
  end if;

  select * into p from atum_private.agent_home_placements
    where owner_principal=p_owner and agent_principal=p_agent for update;
  if not found then return jsonb_build_object('outcome','refused','reason','stale_authority'); end if;

  -- The placement lock orders concurrent first offers. The active-key lookup happens only after
  -- that lock, so a waiter observes the winner and returns its exact receipt instead of surfacing
  -- a unique-violation race. Only refused/no-event rows from an older epoch are eligible for reuse.
  select * into o from atum_private.agent_home_publication_outbox
    where home_id=p.home_id and operation_kind='unledgered'
      and publication_kind=p_input->>'publicationKind' and client_key=p_input->>'clientKey'
      and idempotency_superseded_at is null
      and not (state='refused' and event_id is null
        and home_epoch<atum_private.json_int(p_input->'fence'->'homeEpoch',1,9007199254740991));
  if found then
    if o.owner_principal<>p_owner or o.agent_principal<>p_agent
      or o.home_epoch<>(p_input->'fence'->>'homeEpoch')::bigint
      or o.executor_term<>(p_input->'fence'->>'executorTerm')::bigint
      or o.lease_id<>(p_input->'fence'->>'leaseId')::uuid
      or o.executor_lease_expires_at_platform<>
        atum_private.json_int(p_input->'fence'->'leaseExpiresAtPlatform',0,9007199254740991)
      or o.placement_revision<>atum_private.json_int(p_input->'expectedPlacementRevision',1,9007199254740991)
      or o.placement_revision<>atum_private.json_int(p_input->'moveSerializationRevision',1,9007199254740991)
      or o.outbox_id<>(p_input->>'outboxId')::uuid or o.room_id<>p_input->>'roomId'
      or o.transaction_id<>p_input->>'transactionId' or o.payload_sha256<>p_input->>'payloadSha256'
      or o.payload_bytes<>atum_private.json_int(p_input->'payloadBytes',2,131072)
      or o.event_type is distinct from p_event_type or o.signer_key_id is distinct from p_signer_key_id then
      raise exception 'agent_home_idempotency_conflict' using errcode='PT409';
    end if;
    return jsonb_build_object('outboxId',o.outbox_id,'fence',p_input->'fence',
      'publicationKind',o.publication_kind,'clientKey',o.client_key,
      'moveSerializationRevision',o.placement_revision,
      'state',case when o.state='partial' then 'refused' else o.state end,
      'eventId',o.event_id,'reason',coalesce(o.refusal_reason,
        case when o.state in ('refused','partial') then 'matrix_error' else null end));
  end if;

  admitted:=atum.agent_home_authority_admit(p_owner,p_agent,'unledgered_publication',p_input->'fence',
    p_signer_key_id,p_signature_valid);
  if admitted->>'outcome'<>'accepted' then
    return jsonb_build_object('outcome','refused','reason',
      case when admitted->>'reason'='move_in_progress' then 'move_in_progress' else 'stale_authority' end);
  end if;
  if p.active_move_id is not null then
    select * into m from atum_private.agent_home_moves where move_id=p.active_move_id;
    if not found or m.status<>'requested' or m.drain_acked_at is not null or m.expected_home_epoch<>p.home_epoch then
      return jsonb_build_object('outcome','refused','reason','move_in_progress');
    end if;
  end if;
  if p.placement_revision<>atum_private.json_int(p_input->'expectedPlacementRevision',1,9007199254740991)
    or p.placement_revision<>atum_private.json_int(p_input->'moveSerializationRevision',1,9007199254740991) then
    return jsonb_build_object('outcome','refused','reason','stale_authority');
  end if;
  if exists(select 1 from atum_private.agent_home_publication_outbox
      where outbox_id=(p_input->>'outboxId')::uuid) then
    raise exception 'agent_home_idempotency_conflict' using errcode='PT409';
  end if;

  -- Replay refusal is side-effect free: it precedes both supersession and row insertion. A later
  -- exact HTTP retry still resolves above without consuming its fresh replay tuple.
  v_replay:=atum_private.agent_home_replay_admit(
    p.location_device_service_id,p_signer_key_id,p_input->'replay');
  if v_replay<>'accepted' then
    return jsonb_build_object('outcome','refused','reason',v_replay);
  end if;
  if (select count(*) from atum_private.agent_home_publication_outbox queued
      where queued.agent_principal=p_agent and queued.state in ('queued','admitted','sending'))>=500 then
    raise exception 'agent_home_publication_queue_full' using errcode='PT429',detail='60';
  end if;
  update atum_private.agent_home_publication_outbox prior set
      idempotency_superseded_at=clock_timestamp(),updated_at=clock_timestamp()
    where prior.home_id=p.home_id and prior.operation_kind='unledgered'
      and prior.publication_kind=p_input->>'publicationKind' and prior.client_key=p_input->>'clientKey'
      and prior.idempotency_superseded_at is null and prior.state='refused' and prior.event_id is null
      and prior.home_epoch<(p_input->'fence'->>'homeEpoch')::bigint;
  insert into atum_private.agent_home_publication_outbox(
      outbox_id,home_id,owner_principal,agent_principal,home_epoch,executor_term,lease_id,
      operation_kind,operation_id,publication_kind,client_key,payload_bytes,placement_revision,
      executor_lease_expires_at_platform,room_id,transaction_id,payload_sha256,source_move_id,
      event_type,part_index,part_count,signer_key_id)
    values((p_input->>'outboxId')::uuid,p.home_id,p_owner,p_agent,
      (p_input->'fence'->>'homeEpoch')::bigint,(p_input->'fence'->>'executorTerm')::bigint,
      (p_input->'fence'->>'leaseId')::uuid,'unledgered',null,p_input->>'publicationKind',
      p_input->>'clientKey',atum_private.json_int(p_input->'payloadBytes',2,131072),p.placement_revision,
      atum_private.json_int(p_input->'fence'->'leaseExpiresAtPlatform',0,9007199254740991),
      p_input->>'roomId',p_input->>'transactionId',p_input->>'payloadSha256',m.move_id,
      p_event_type,0,1,p_signer_key_id) returning * into o;
  insert into atum_private.agent_home_publication_payloads(outbox_id,event_type,payload_bytes,payload_sha256)
    values(o.outbox_id,p_event_type,v_payload,o.payload_sha256);
  return jsonb_build_object('outboxId',o.outbox_id,'fence',p_input->'fence',
    'publicationKind',o.publication_kind,'clientKey',o.client_key,
    'moveSerializationRevision',o.placement_revision,'state',o.state,'eventId',o.event_id,'reason',o.refusal_reason);
end $fn$;

revoke all on function
  atum_private.agent_home_authority_admit_pre_0300(uuid,uuid,text,jsonb,text,boolean),
  atum.agent_home_authority_admit(uuid,uuid,text,jsonb,text,boolean),
  atum.agent_home_unledgered_publication_enqueue(uuid,uuid,jsonb,text,boolean,text,text)
  from public,anon,authenticated,service_role;
grant execute on function
  atum.agent_home_authority_admit(uuid,uuid,text,jsonb,text,boolean),
  atum.agent_home_unledgered_publication_enqueue(uuid,uuid,jsonb,text,boolean,text,text)
  to service_role;

commit;
