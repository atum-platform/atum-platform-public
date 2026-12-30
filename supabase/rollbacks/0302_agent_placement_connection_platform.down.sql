-- Roll back 0302 agent-home placement/connection platform authority.
begin;
set local lock_timeout = '10s';

do $guard$
begin
  if exists(select 1 from atum_private.agent_home_owner_preflights)
    or exists(select 1 from atum_private.agent_home_owner_requests)
    or exists(select 1 from atum_private.agent_home_connection_catalogs)
    or exists(select 1 from atum_private.agent_home_catalog_requests)
    or exists(select 1 from atum_private.agent_home_model_connection_refs)
    or exists(select 1 from atum_private.agent_home_archive_pipeline_messages)
    or exists(select 1 from atum_private.agent_home_cloud_dispatches)
    or exists(select 1 from atum_private.agent_home_feature_reports)
    or exists(select 1 from atum_private.agent_home_cloud_replays)
    or exists(select 1 from atum_private.agent_home_moves where owner_profile='atum.agent-home/2.4') then
    raise exception 'unsafe_0302_rollback: agent-home 2.4 platform state exists';
  end if;
end $guard$;

drop function atum.agent_home_cloud_move_commit(uuid,uuid,jsonb);
drop function atum.agent_home_archive_import_store(uuid,uuid,jsonb,boolean);
drop function atum.agent_home_archive_import_prepare(uuid,uuid,uuid);
drop function atum.agent_home_cloud_move_feed(uuid,text,uuid,text);
drop function atum.agent_home_cloud_key_binding(uuid,uuid,uuid);
drop function atum.agent_home_cloud_archive_read(uuid,uuid,uuid,bigint);
drop function atum.agent_home_cloud_archive_upload_complete(uuid,uuid,uuid,bigint,uuid,bigint,text);
drop function atum.agent_home_cloud_archive_upload_check(uuid,uuid,uuid,bigint,uuid,bigint);
drop function atum.agent_home_cloud_archive_upload_begin(uuid,uuid,uuid,bigint,bigint);
drop function atum.agent_home_archive_import_receipt_read(uuid,uuid,uuid);
drop function atum.agent_home_archive_import_receipt_admit(uuid,uuid,jsonb,boolean,uuid);
drop function atum.agent_home_archive_import_read(uuid,uuid,uuid);
drop function atum.agent_home_archive_import_stage(uuid,uuid,jsonb,boolean);
drop function atum.agent_home_archive_conversion_admit(uuid,uuid,jsonb,boolean);
drop function atum.agent_home_cloud_export_admit(uuid,uuid,jsonb,boolean);
drop function atum_private.agent_home_cloud_meta_seed(uuid);
drop function atum_private.agent_home_response_signing_seed(uuid,uuid,uuid);
drop function atum.agent_home_cloud_checkpoint_commit(uuid,uuid,uuid,jsonb,jsonb,boolean);
drop function atum.agent_home_feature_report(uuid,uuid,jsonb,boolean);
drop function atum.agent_home_cloud_context(uuid,text,uuid,text);
drop function atum.agent_home_cloud_participant_context(uuid,text,uuid);

drop function atum.cloud_controller_lease(uuid,jsonb);
alter function atum_private.cloud_controller_lease_pre_0302(uuid,jsonb)
  rename to cloud_controller_lease;
alter function atum_private.cloud_controller_lease(uuid,jsonb) set schema atum;
drop function atum.matrix_executor_lease(uuid,jsonb);
alter function atum_private.matrix_executor_lease_pre_0302(uuid,jsonb)
  rename to matrix_executor_lease;
alter function atum_private.matrix_executor_lease(uuid,jsonb) set schema atum;
drop function atum_private.matrix_execution_policy_invocation_guard(uuid,jsonb,boolean);
alter function atum_private.matrix_execution_policy_invocation_guard_pre_0302(uuid,jsonb,boolean)
  rename to matrix_execution_policy_invocation_guard;
drop function atum_private.matrix_execution_policy_lease_gate(uuid,uuid,uuid,jsonb,jsonb);
alter function atum_private.matrix_execution_policy_lease_gate_pre_0302(uuid,uuid,uuid,jsonb,jsonb)
  rename to matrix_execution_policy_lease_gate;
drop function atum_private.matrix_execution_desired(uuid,uuid);
alter function atum_private.matrix_execution_desired_pre_0302(uuid,uuid)
  rename to matrix_execution_desired;

create or replace function atum_private.matrix_answering_fenced(p_agent uuid) returns boolean
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
begin
  if p_agent is null then return false; end if;
  perform pg_advisory_xact_lock_shared(hashtextextended('atum.answering:'||p_agent::text,0));
  return exists(select 1 from atum.matrix_agents m where m.principal=p_agent and m.answering_mode='cloud'
    and not exists(select 1 from atum_private.matrix_execution_policies p where p.agent=m.principal and p.owner=m.owner));
end $fn$;

drop function atum.agent_home_move_commit(uuid,uuid,jsonb);
alter function atum_private.agent_home_move_commit_pre_0302(uuid,uuid,jsonb)
  rename to agent_home_move_commit;
alter function atum_private.agent_home_move_commit(uuid,uuid,jsonb) set schema atum;
drop function atum_private.agent_home_executor_matches(uuid,uuid,uuid);
drop function atum_private.agent_home_execution_destination(uuid,uuid);

drop trigger agent_home_owner_readiness_progress_bump on atum_private.agent_home_readiness;
drop trigger agent_home_owner_progress_bump on atum_private.agent_home_moves;
drop function atum_private.agent_home_owner_readiness_progress_bump();
drop function atum_private.agent_home_owner_progress_bump();
drop trigger agent_home_model_ref_sync on atum_private.matrix_model_destination_state;
drop function atum_private.agent_home_model_ref_sync();

drop function atum.agent_home_owner_model_choice_write(uuid,uuid,jsonb);
drop function atum_private.agent_home_apply_choice(uuid,uuid,jsonb);
drop function atum_private.agent_home_choice_revision(uuid,uuid);
drop function atum.agent_home_catalog_read(uuid,uuid,uuid);
drop function atum.agent_home_catalog_ingest(uuid,uuid,jsonb,boolean);
drop function atum.agent_home_owner_move_progress(uuid,uuid,uuid);
drop function atum.agent_home_owner_move_cancel(uuid,uuid,jsonb);
drop function atum.agent_home_owner_move_request(uuid,uuid,jsonb);
drop function atum_private.agent_home_owner_request_replay(uuid,uuid,text,uuid,text);
drop function atum_private.agent_home_owner_progress_json(uuid,uuid,atum_private.agent_home_moves);
drop function atum.agent_home_owner_preflight(uuid,uuid,jsonb);
drop function atum.agent_home_owner_snapshot(uuid,uuid);
drop function atum_private.agent_home_move_maintenance(uuid,uuid);
drop function atum_private.agent_home_preflight_block(uuid,uuid,atum_private.agent_home_placements,text,uuid,jsonb,bigint,boolean);
drop function atum_private.agent_home_feature_inventory(uuid,uuid,text,uuid,text,uuid);
drop function atum_private.agent_home_cloud_choice_available(uuid,uuid,jsonb);
drop function atum_private.agent_home_catalog_choice_available(uuid,uuid,uuid,jsonb,timestamp with time zone);
drop function atum_private.agent_home_cloud_profile_ready(uuid,uuid);
drop function atum_private.agent_home_current_reachability(atum_private.agent_home_placements);
drop function atum_private.agent_home_owner_refusal(uuid,uuid,text,uuid,uuid,text);
drop function atum_private.agent_home_owner_effect_hash(jsonb);
drop function atum_private.agent_home_platform_sequence_next(uuid,uuid);

create or replace function atum_private.agent_home_ensure(p_owner uuid,p_agent uuid) returns atum_private.agent_home_placements
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare p atum_private.agent_home_placements; e record; v_home uuid;
begin
  if not atum_private.agent_home_owned(p_owner,p_agent) then raise exception 'agent_home_denied' using errcode='42501'; end if;
  perform pg_advisory_xact_lock(hashtextextended('atum.agent-home:'||p_agent::text,277));
  select * into p from atum_private.agent_home_placements where agent_principal=p_agent for update;
  if found then return p; end if;
  select * into e from atum_private.agent_home_current_executor(p_owner,p_agent);
  if e.executor is null then raise exception 'agent_home_unavailable' using errcode='PT503'; end if;
  v_home:=gen_random_uuid();
  insert into atum_private.agent_home_policies(agent_principal,owner_principal,fallback_order)
    values(p_agent,p_owner,jsonb_build_array(jsonb_build_object('destination',
      atum_private.agent_home_location(e.location_kind,case when e.location_kind='mac' then e.device_service else null end),
      'enabled',true))) on conflict(agent_principal) do nothing;
  insert into atum_private.agent_home_placements(home_id,owner_principal,agent_principal,location_kind,
      location_device_service_id,home_epoch,placement_revision,selected_generation,rollback_floor_generation)
    values(v_home,p_owner,p_agent,e.location_kind,case when e.location_kind='mac' then e.device_service else null end,1,1,1,1)
    returning * into p;
  insert into atum_private.agent_home_checkpoints(checkpoint_id,home_id,owner_principal,agent_principal,generation,
      parent_generation,producing_home_epoch,expected_placement_revision,manifest_sha256,upload_verified,state,committed_at)
    values(gen_random_uuid(),v_home,p_owner,p_agent,1,null,1,1,repeat('0',64),true,'genesis',clock_timestamp());
  return p;
end $fn$;

create or replace function atum_private.agent_home_replay_admit(p_device uuid,p_signer_key_id text,p_replay jsonb) returns text
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare v_now timestamptz:=clock_timestamp(); v_now_ms bigint; v_issued bigint; v_expires bigint; v_inserted boolean;
begin
  if p_device is null or coalesce(p_signer_key_id,'') !~ '^[A-Za-z0-9_-]{43}$'
    or p_replay is null or not atum_private.json_keys_exact(p_replay,array['commandId','sequence','issuedAt','expiresAt','nonce'])
    or not atum_private.json_uuid(p_replay->'commandId') or coalesce(p_replay->>'nonce','') !~ '^[A-Za-z0-9_-]{43}$' then
    raise exception 'agent_home_invalid' using errcode='22023'; end if;
  v_now_ms:=floor(extract(epoch from v_now)*1000)::bigint;
  v_issued:=atum_private.json_int(p_replay->'issuedAt',0,9007199254740991);
  v_expires:=atum_private.json_int(p_replay->'expiresAt',0,9007199254740991);
  if atum_private.json_int(p_replay->'sequence',1,9007199254740991) is null or v_issued is null or v_expires is null
    or v_issued>v_now_ms or v_expires<=v_now_ms or v_expires>v_issued+7200000 then return 'signature_expired'; end if;
  delete from atum_private.agent_home_executor_replays where expires_at<=v_now;
  insert into atum_private.agent_home_executor_replays(device_service_id,signer_key_id,command_id,sequence,nonce,expires_at)
    values(p_device,p_signer_key_id,(p_replay->>'commandId')::uuid,(p_replay->>'sequence')::bigint,
      p_replay->>'nonce',to_timestamp(v_expires/1000.0))
    on conflict do nothing returning true into v_inserted;
  return case when coalesce(v_inserted,false) then 'accepted' else 'replayed' end;
end $fn$;

create or replace function atum.agent_home_readiness_report(p_owner uuid,p_agent uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare p atum_private.agent_home_placements; e record; v_ready boolean; v_power text; v_local bigint;
  v_now timestamptz:=clock_timestamp(); v_replay text;
begin
  if p_input is null or not atum_private.json_keys_exact(p_input,array['fence','reportedAtLocal','powerState','checks','replay','signerKeyId','signatureValid'])
    or jsonb_typeof(p_input->'checks')<>'object' or not atum_private.json_keys_exact(p_input->'checks',array['homeAccessible','runtimeUsable','matrixIntakeWorking'])
    or p_input->>'powerState' not in ('awake','asleep_wakeable','asleep_not_wakeable','unknown') then
    raise exception 'agent_home_invalid' using errcode='22023'; end if;
  select * into p from atum_private.agent_home_placements where owner_principal=p_owner and agent_principal=p_agent for update;
  if not found or p.state<>'active' or exists(select 1 from atum_private.agent_home_tombstones where home_id=p.home_id) then
    raise exception 'agent_home_tombstoned' using errcode='42501'; end if;
  select * into e from atum_private.agent_home_current_executor(p_owner,p_agent);
  if e.executor is null or (p_input->'fence'->>'homeId')::uuid<>p.home_id
    or atum_private.json_int(p_input->'fence'->'homeEpoch',1,9007199254740991)<>p.home_epoch
    or (p_input->'fence'->>'leaseId')::uuid<>e.lease_id
    or atum_private.json_int(p_input->'fence'->'executorTerm',1,9007199254740991)<>e.executor_term
    or e.lease_expires<=v_now or not (p_input->>'signatureValid')::boolean
    or not exists(select 1 from atum_private.agent_home_mac_executor_keys k
      where k.device_service_id=p.location_device_service_id and k.status='active' and k.key_id=p_input->>'signerKeyId') then
    return jsonb_build_object('outcome','refused','reason','stale_authority'); end if;
  v_replay:=atum_private.agent_home_replay_admit(p.location_device_service_id,p_input->>'signerKeyId',p_input->'replay');
  if v_replay<>'accepted' then return jsonb_build_object('outcome','refused','reason',v_replay); end if;
  v_power:=p_input->>'powerState'; v_local:=atum_private.json_int(p_input->'reportedAtLocal',0,9007199254740991);
  v_ready:=(p_input->'checks'->>'homeAccessible')::boolean and (p_input->'checks'->>'runtimeUsable')::boolean
    and (p_input->'checks'->>'matrixIntakeWorking')::boolean and v_power<>'asleep_not_wakeable';
  insert into atum_private.agent_home_readiness(home_id,location_kind,location_device_service_id,home_epoch,
      received_at_platform,reported_at_local_ms,last_ready_at_platform,reachable,power_state,home_accessible,runtime_usable,matrix_intake_working)
    values(p.home_id,p.location_kind,p.location_device_service_id,p.home_epoch,v_now,v_local,
      case when v_ready then v_now else null end,v_ready,v_power,(p_input->'checks'->>'homeAccessible')::boolean,
      (p_input->'checks'->>'runtimeUsable')::boolean,(p_input->'checks'->>'matrixIntakeWorking')::boolean)
    on conflict(home_id,location_kind,coalesce(location_device_service_id,'00000000-0000-0000-0000-000000000000'::uuid))
    do update set home_epoch=excluded.home_epoch,received_at_platform=excluded.received_at_platform,
      reported_at_local_ms=excluded.reported_at_local_ms,
      last_ready_at_platform=case when excluded.reachable then excluded.received_at_platform else agent_home_readiness.last_ready_at_platform end,
      reachable=excluded.reachable,power_state=excluded.power_state,home_accessible=excluded.home_accessible,
      runtime_usable=excluded.runtime_usable,matrix_intake_working=excluded.matrix_intake_working;
  return jsonb_build_object('ownerUserId',(select matrix_user from atum_private.human_matrix_users where principal=p_owner),
    'agentPrincipal',p_agent,'homeId',p.home_id,'homeEpoch',p.home_epoch,
    'receivedAtPlatform',floor(extract(epoch from v_now)*1000),'lastReadyAtPlatform',case when v_ready then floor(extract(epoch from v_now)*1000) else null end,
    'reachable',v_ready,'powerState',v_power,'basis','authenticated_agent_service_readiness');
end $fn$;

drop table atum_private.agent_home_feature_reports;
drop table atum_private.agent_home_cloud_dispatches;
drop table atum_private.agent_home_archive_pipeline_messages;
drop table atum_private.agent_home_cloud_replays;
drop sequence atum_private.agent_home_cloud_signing_sequence;
drop table atum_private.agent_home_platform_sequences;
drop table atum_private.agent_home_model_connection_refs;
drop table atum_private.agent_home_catalog_requests;
drop table atum_private.agent_home_connection_catalogs;
drop table atum_private.agent_home_owner_requests;
drop table atum_private.agent_home_owner_preflights;
drop table atum_private.agent_home_feature_inventory_state;

alter table atum_private.agent_home_moves
  drop column owner_failure_reason,
  drop column owner_controller_commit_meta,
  drop column owner_controller_commit_result,
  drop column owner_forced_unreachable,
  drop column owner_ready_to_commit_at,
  drop column owner_conversation_overrides_cleared,
  drop column owner_progress_sequence,
  drop column owner_conversation_override_count,
  drop column owner_accept_checkpoint_loss,
  drop column owner_feature_losses,
  drop column owner_feature_inventory_revision,
  drop column owner_catalog_revision,
  drop column owner_chosen_model,
  drop column owner_preflight_id,
  drop column owner_profile;

revoke all on function atum.agent_home_move_commit(uuid,uuid,jsonb)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function atum.agent_home_move_commit(uuid,uuid,jsonb) to service_role;

commit;
