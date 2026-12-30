-- Agent-home 2.4 S1 follow-up: canonical Mac model-application report and owner projection.
--
-- 0302 persists the current-home choice and sanitized catalog. This migration adds the
-- missing Mac report/readback seam; it does not apply a model, discover a provider, hold a
-- credential, schedule work or create another choice authority. Rollback:
-- supabase/rollbacks/0303_agent_home_model_application_projection.down.sql.
begin;
set local lock_timeout = '10s';

do $guard$
begin
  if to_regclass('atum_private.agent_home_model_applications') is not null then
    raise exception '0303 apply refused: model-application projection already exists';
  end if;
  if to_regclass('atum_private.agent_home_model_connection_refs') is null
    or to_regclass('atum_private.agent_home_connection_catalogs') is null
    or to_regprocedure('atum.agent_home_owner_model_choice_write(uuid,uuid,jsonb)') is null then
    raise exception '0303 refused: apply 0302 first';
  end if;
end $guard$;

create table atum_private.agent_home_model_applications (
  owner_principal uuid not null references atum.principals(id) on delete restrict,
  agent_principal uuid not null references atum.principals(id) on delete restrict,
  application_id uuid not null unique,
  device_service_id uuid not null references atum_private.device_services(device_service_id) on delete restrict,
  home_id uuid not null references atum_private.agent_home_placements(home_id) on delete restrict,
  home_epoch bigint not null check(home_epoch between 1 and 9007199254740991),
  active_move_id uuid,
  choice_revision bigint not null check(choice_revision between 0 and 9007199254740991),
  catalog_revision bigint not null check(catalog_revision between 1 and 9007199254740991),
  stored_choice jsonb not null check(jsonb_typeof(stored_choice)='object'),
  status text not null check(status in ('applied','unavailable')),
  reason text check(reason is null or reason in ('sign_in_expired','connection_unavailable',
    'connection_needs_attention','model_unavailable','effort_unavailable','catalog_stale')),
  applied_at_platform timestamptz,
  applied_turn_sequence bigint check(applied_turn_sequence between 1 and 9007199254740991),
  reported_at timestamptz not null default clock_timestamp(),
  primary key(owner_principal,agent_principal),
  foreign key(home_id,active_move_id) references atum_private.agent_home_moves(home_id,move_id) on delete restrict,
  check ((status='applied')=(reason is null and applied_at_platform is not null and applied_turn_sequence is not null)),
  check (status<>'applied' or active_move_id is null)
);

create table atum_private.agent_home_model_application_requests (
  owner_principal uuid not null references atum.principals(id) on delete restrict,
  agent_principal uuid not null references atum.principals(id) on delete restrict,
  idempotency_key uuid not null,
  application_id uuid not null,
  request_hash text not null check(request_hash ~ '^[a-f0-9]{64}$'),
  result jsonb not null check(jsonb_typeof(result)='object'),
  created_at timestamptz not null default clock_timestamp(),
  primary key(owner_principal,agent_principal,idempotency_key),
  unique(owner_principal,agent_principal,application_id)
);

alter table atum_private.agent_home_model_applications enable row level security;
alter table atum_private.agent_home_model_application_requests enable row level security;
revoke all on atum_private.agent_home_model_applications,atum_private.agent_home_model_application_requests
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

create function atum_private.agent_home_model_application_projection(p_owner uuid,p_agent uuid) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $fn$
declare p atum_private.agent_home_placements; choice atum_private.agent_home_model_connection_refs;
  catalog atum_private.agent_home_connection_catalogs; application atum_private.agent_home_model_applications;
  owner_user text; reach jsonb; v_destination text; v_status text; v_reason text;
  v_applied_at bigint; v_turn bigint; v_exact boolean:=false; v_catalog_revision bigint;
begin
  select * into p from atum_private.agent_home_placements
    where owner_principal=p_owner and agent_principal=p_agent and state='active';
  if not found or p.location_kind<>'mac' then raise exception 'agent_home_model_application_not_found' using errcode='PT404'; end if;
  if exists(select 1 from atum_private.agent_home_tombstones where home_id=p.home_id) then
    raise exception 'agent_home_tombstoned' using errcode='42501'; end if;
  v_destination:='mac:'||p.location_device_service_id::text;
  select * into choice from atum_private.agent_home_model_connection_refs
    where owner_principal=p_owner and agent_principal=p_agent and destination=v_destination;
  if not found then raise exception 'agent_home_model_application_not_found' using errcode='PT404'; end if;
  select * into catalog from atum_private.agent_home_connection_catalogs
    where owner_principal=p_owner and agent_principal=p_agent and device_service_id=p.location_device_service_id;
  v_catalog_revision:=coalesce(catalog.catalog_revision,1);
  select * into application from atum_private.agent_home_model_applications
    where owner_principal=p_owner and agent_principal=p_agent;
  if found then
    v_exact:=application.device_service_id=p.location_device_service_id
      and application.home_id=p.home_id and application.home_epoch=p.home_epoch
      and application.active_move_id is not distinct from p.active_move_id
      and application.choice_revision=choice.choice_revision
      and application.catalog_revision=v_catalog_revision
      and application.stored_choice=choice.choice;
  end if;
  reach:=atum_private.agent_home_current_reachability(p);
  if v_exact then
    v_status:=application.status; v_reason:=application.reason;
    v_applied_at:=case when application.applied_at_platform is null then null
      else floor(extract(epoch from application.applied_at_platform)*1000)::bigint end;
    v_turn:=application.applied_turn_sequence;
  elsif p.active_move_id is not null or reach->>'state'<>'reachable' then
    v_status:='pending'; v_reason:='waiting_for_home';
  elsif catalog.device_service_id is null or catalog.home_id<>p.home_id or catalog.home_epoch<>p.home_epoch
      or catalog.active_move_id is not null or catalog.effective_fresh_until_platform<=clock_timestamp() then
    v_status:='pending'; v_reason:='catalog_refresh_required';
  else
    v_status:='pending'; v_reason:='turn_in_progress';
  end if;
  select matrix_user into owner_user from atum_private.human_matrix_users where principal=p_owner;
  return jsonb_build_object('profile','atum.agent-home/2.4','ownerUserId',owner_user,
    'agentPrincipal',p_agent,'deviceServiceId',p.location_device_service_id,'homeId',p.home_id,
    'homeEpoch',p.home_epoch,'activeMoveId',p.active_move_id,'placementRevision',p.placement_revision,
    'choiceRevision',choice.choice_revision,'catalogRevision',v_catalog_revision,'choice',choice.choice,
    'applicationBoundary','next_turn_boundary','preferencePersistence','persisted','status',v_status,
    'reason',v_reason,'turnDisposition',case when v_status='applied' then 'ready' else 'held' end,
    'billingSourceChange',case when v_status='applied' then 'none' else 'forbidden' end,
    'appliedAtPlatform',v_applied_at,'appliedTurnSequence',v_turn);
end $fn$;

create function atum.agent_home_owner_model_application_read(p_owner uuid,p_agent uuid) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $fn$
begin
  if not atum_private.agent_home_owned(p_owner,p_agent) then raise exception 'matrix_denied' using errcode='42501'; end if;
  return atum_private.agent_home_model_application_projection(p_owner,p_agent);
end $fn$;

create function atum.agent_home_model_application_report(
  p_owner uuid,p_agent uuid,p_input jsonb,p_signature_valid boolean
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare p atum_private.agent_home_placements; choice atum_private.agent_home_model_connection_refs;
  catalog atum_private.agent_home_connection_catalogs; prior atum_private.agent_home_model_application_requests;
  executor record; v_key uuid; v_application uuid; v_device uuid; v_hash text; v_status text; v_reason text;
  v_replay text; v_meta jsonb; v_fence jsonb; v_reported jsonb; result jsonb;
begin
  if p_input is null or not atum_private.json_uuid(p_input->'applicationId')
    or not atum_private.json_uuid(p_input->'idempotencyKey')
    or not atum_private.json_uuid(p_input->'meta'->'deviceServiceId')
    or jsonb_typeof(p_input->'reportedStatus')<>'object' or p_signature_valid is not true then
    raise exception 'agent_home_invalid' using errcode='22023'; end if;
  v_key:=(p_input->>'idempotencyKey')::uuid; v_application:=(p_input->>'applicationId')::uuid;
  v_device:=(p_input->'meta'->>'deviceServiceId')::uuid;
  v_hash:=encode(extensions.digest(convert_to(p_input::text,'utf8'),'sha256'),'hex');
  select * into prior from atum_private.agent_home_model_application_requests
    where owner_principal=p_owner and agent_principal=p_agent and idempotency_key=v_key;
  if found then
    if prior.request_hash<>v_hash then raise exception 'idempotency_conflict' using errcode='PT409'; end if;
    return prior.result;
  end if;
  if exists(select 1 from atum_private.agent_home_model_application_requests
      where owner_principal=p_owner and agent_principal=p_agent and application_id=v_application) then
    raise exception 'idempotency_conflict' using errcode='PT409'; end if;
  select * into p from atum_private.agent_home_placements
    where owner_principal=p_owner and agent_principal=p_agent for update;
  if not found or p.location_kind<>'mac' or p.location_device_service_id<>v_device
    or p_input->'meta'->>'signer'<>'mac_executor'
    or not exists(select 1 from atum_private.agent_home_mac_executor_keys k
      where k.device_service_id=v_device and k.key_id=p_input->'meta'->>'signerKeyId' and k.status='active') then
    raise exception 'wrong_device' using errcode='PT409'; end if;
  v_fence:=p_input->'fence';
  if v_fence->>'ownerUserId' is distinct from
      (select matrix_user from atum_private.human_matrix_users where principal=p_owner)
    or v_fence->>'agentPrincipal' is distinct from p_agent::text
    or v_fence->>'homeId' is distinct from p.home_id::text
    or (v_fence->>'homeEpoch')::bigint<>p.home_epoch
    or p_input->>'expectedHomeId'<>p.home_id::text
    or (p_input->>'expectedHomeEpoch')::bigint<>p.home_epoch then
    raise exception 'stale_home' using errcode='PT409'; end if;
  if nullif(p_input->>'expectedActiveMoveId','')::uuid is distinct from p.active_move_id then
    raise exception 'active_move_changed' using errcode='PT409'; end if;
  select * into executor from atum_private.agent_home_current_executor(p_owner,p_agent);
  if executor.executor is null or executor.location_kind<>'mac' or executor.device_service<>v_device
    or (v_fence->>'executorTerm')::bigint<>executor.executor_term
    or (v_fence->>'leaseId')::uuid<>executor.lease_id
    or (v_fence->>'leaseExpiresAtPlatform')::bigint<>
      floor(extract(epoch from executor.lease_expires)*1000)::bigint
    or executor.lease_expires<=clock_timestamp() then raise exception 'stale_home' using errcode='PT409'; end if;
  select * into choice from atum_private.agent_home_model_connection_refs
    where owner_principal=p_owner and agent_principal=p_agent
      and destination='mac:'||v_device::text for update;
  if not found or (p_input->>'choiceRevision')::bigint>choice.choice_revision
    or p_input->'storedChoice'<>choice.choice then raise exception 'choice_mismatch' using errcode='PT409'; end if;
  if (p_input->>'choiceRevision')::bigint<choice.choice_revision then
    raise exception 'stale_choice_revision' using errcode='PT409'; end if;
  select * into catalog from atum_private.agent_home_connection_catalogs where owner_principal=p_owner
    and agent_principal=p_agent and device_service_id=v_device for share;
  if not found or catalog.home_id<>p.home_id or catalog.home_epoch<>p.home_epoch
    or catalog.active_move_id is distinct from p.active_move_id
    or (p_input->>'catalogRevision')::bigint<>catalog.catalog_revision then
    raise exception 'stale_catalog_revision' using errcode='PT409'; end if;
  v_meta:=p_input->'meta';
  v_replay:=atum_private.agent_home_replay_admit(v_device,v_meta->>'signerKeyId',jsonb_build_object(
    'commandId',v_meta->'commandId','sequence',v_meta->'sequence','issuedAt',v_meta->'issuedAt',
    'expiresAt',v_meta->'expiresAt','nonce',v_meta->'nonce'));
  if v_replay<>'accepted' then raise exception 'idempotency_conflict' using errcode='PT409'; end if;
  v_reported:=p_input->'reportedStatus'; v_status:=v_reported->>'status'; v_reason:=v_reported->>'reason';
  insert into atum_private.agent_home_model_applications(owner_principal,agent_principal,application_id,
      device_service_id,home_id,home_epoch,active_move_id,choice_revision,catalog_revision,stored_choice,
      status,reason,applied_at_platform,applied_turn_sequence)
  values(p_owner,p_agent,v_application,v_device,p.home_id,p.home_epoch,p.active_move_id,
      choice.choice_revision,catalog.catalog_revision,choice.choice,v_status,v_reason,
      case when v_status='applied' then to_timestamp((v_reported->>'appliedAtPlatform')::numeric/1000.0) else null end,
      case when v_status='applied' then (v_reported->>'appliedTurnSequence')::bigint else null end)
  on conflict(owner_principal,agent_principal) do update set application_id=excluded.application_id,
    device_service_id=excluded.device_service_id,home_id=excluded.home_id,home_epoch=excluded.home_epoch,
    active_move_id=excluded.active_move_id,choice_revision=excluded.choice_revision,
    catalog_revision=excluded.catalog_revision,stored_choice=excluded.stored_choice,status=excluded.status,
    reason=excluded.reason,applied_at_platform=excluded.applied_at_platform,
    applied_turn_sequence=excluded.applied_turn_sequence,reported_at=clock_timestamp();
  result:=atum_private.agent_home_model_application_projection(p_owner,p_agent);
  insert into atum_private.agent_home_model_application_requests(owner_principal,agent_principal,
      idempotency_key,application_id,request_hash,result)
    values(p_owner,p_agent,v_key,v_application,v_hash,result);
  return result;
end $fn$;

revoke all on function
  atum.agent_home_owner_model_application_read(uuid,uuid),
  atum.agent_home_model_application_report(uuid,uuid,jsonb,boolean)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function
  atum.agent_home_owner_model_application_read(uuid,uuid),
  atum.agent_home_model_application_report(uuid,uuid,jsonb,boolean)
  to service_role;
revoke all on function atum_private.agent_home_model_application_projection(uuid,uuid)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

commit;
