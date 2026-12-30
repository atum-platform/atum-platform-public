-- Agent-home 2.4 S1: owner placement, connection-catalog and current-home model authority.
--
-- This extends 0280/0284/0300. The placement row, move ledger, checkpoint lineage,
-- publication drain and model-destination revision remain canonical. This migration adds
-- only owner request/replay records, server-computed preflights, sanitized Mac catalogs,
-- opaque connection references and owner progress projections. It stores no provider key,
-- token, account identifier, workload key, prompt, message or browser payload.
--
-- 0301 belongs to the concurrent app-developer-flow lane. 0290-0299 remain the hotfix
-- reserve; this is the next main-sequence allocation. Rollback:
-- supabase/rollbacks/0302_agent_placement_connection_platform.down.sql.
begin;
set local lock_timeout = '10s';

do $guard$
begin
  if to_regclass('atum_private.agent_home_owner_preflights') is not null then
    raise exception '0302 apply refused: agent-placement connection authority already exists';
  end if;
  if to_regclass('atum_private.agent_home_placements') is null
    or to_regclass('atum_private.agent_home_moves') is null
    or to_regclass('atum_private.agent_home_checkpoint_archives') is null
    or to_regclass('atum_private.matrix_model_destination_state') is null
    or to_regclass('atum_private.matrix_model_destination_choices') is null
    or to_regclass('atum_private.device_services') is null
    or to_regclass('atum_private.cloud_agent_home') is null
    or to_regclass('atum_private.cloud_file_lease_attestations') is null
    or to_regprocedure('atum.agent_home_move_commit(uuid,uuid,jsonb)') is null then
    raise exception '0302 refused: apply 0249, 0280, 0284 and their prerequisites first';
  end if;
end $guard$;

alter table atum_private.agent_home_moves
  add column owner_profile text check(owner_profile is null or owner_profile='atum.agent-home/2.4'),
  add column owner_preflight_id uuid,
  add column owner_chosen_model jsonb check(owner_chosen_model is null or jsonb_typeof(owner_chosen_model)='object'),
  add column owner_catalog_revision bigint check(owner_catalog_revision is null or owner_catalog_revision between 0 and 9007199254740991),
  add column owner_feature_inventory_revision bigint check(owner_feature_inventory_revision is null or owner_feature_inventory_revision between 1 and 9007199254740991),
  add column owner_feature_losses text[] check(owner_feature_losses is null or cardinality(owner_feature_losses)<=13),
  add column owner_accept_checkpoint_loss boolean,
  add column owner_conversation_override_count integer check(owner_conversation_override_count is null or owner_conversation_override_count between 0 and 1000000),
  add column owner_conversation_overrides_cleared boolean not null default false,
  add column owner_ready_to_commit_at timestamptz,
  add column owner_forced_unreachable boolean not null default false,
  add column owner_controller_commit_result jsonb check(owner_controller_commit_result is null or jsonb_typeof(owner_controller_commit_result)='object'),
  add column owner_controller_commit_meta jsonb check(owner_controller_commit_meta is null or jsonb_typeof(owner_controller_commit_meta)='object'),
  add column owner_progress_sequence bigint not null default 1 check(owner_progress_sequence between 1 and 9007199254740991),
  add column owner_failure_reason text check(owner_failure_reason is null or owner_failure_reason in
    ('preflight_stale','target_unavailable','source_unreachable','drain_failed','archive_export_failed',
     'archive_conversion_failed','archive_import_failed','integrity_check_failed','placement_conflict',
     'model_unavailable','owner_cancelled','superseded','sleep_budget_elapsed','destination_unreachable'));

create table atum_private.agent_home_feature_inventory_state (
  owner_principal uuid not null references atum.principals(id) on delete restrict,
  agent_principal uuid not null references atum.principals(id) on delete restrict,
  revision bigint not null check(revision between 1 and 9007199254740991),
  content_sha256 text not null check(content_sha256 ~ '^[a-f0-9]{64}$'),
  updated_at timestamptz not null default clock_timestamp(),
  primary key(owner_principal,agent_principal)
);

create table atum_private.agent_home_owner_preflights (
  preflight_id uuid primary key default gen_random_uuid(),
  owner_principal uuid not null references atum.principals(id) on delete restrict,
  agent_principal uuid not null references atum.principals(id) on delete restrict,
  idempotency_key uuid not null,
  request_id uuid not null,
  request_hash text not null check(request_hash ~ '^[a-f0-9]{64}$'),
  preflight_revision bigint generated always as identity unique,
  result jsonb not null check(jsonb_typeof(result)='object'),
  outcome text not null check(outcome in ('ready','blocked')),
  expires_at timestamptz not null,
  created_at timestamptz not null default clock_timestamp(),
  unique(owner_principal,agent_principal,idempotency_key)
);
create index agent_home_owner_preflights_agent on atum_private.agent_home_owner_preflights(agent_principal,created_at desc);

create table atum_private.agent_home_owner_requests (
  owner_principal uuid not null references atum.principals(id) on delete restrict,
  agent_principal uuid not null references atum.principals(id) on delete restrict,
  operation text not null check(operation in ('request','cancel','model_choice')),
  idempotency_key uuid not null,
  request_hash text not null check(request_hash ~ '^[a-f0-9]{64}$'),
  result jsonb not null check(jsonb_typeof(result)='object'),
  created_at timestamptz not null default clock_timestamp(),
  primary key(owner_principal,agent_principal,operation,idempotency_key)
);

create table atum_private.agent_home_connection_catalogs (
  owner_principal uuid not null references atum.principals(id) on delete restrict,
  agent_principal uuid not null references atum.principals(id) on delete restrict,
  device_service_id uuid not null references atum_private.device_services(device_service_id) on delete restrict,
  home_id uuid not null references atum_private.agent_home_placements(home_id) on delete restrict,
  home_epoch bigint not null check(home_epoch between 1 and 9007199254740991),
  active_move_id uuid,
  client_catalog_revision bigint not null check(client_catalog_revision between 1 and 9007199254740991),
  catalog_revision bigint not null check(catalog_revision between 1 and 9007199254740991),
  content_sha256 text not null check(content_sha256 ~ '^[a-f0-9]{64}$'),
  connections jsonb not null check(jsonb_typeof(connections)='array' and jsonb_array_length(connections)<=64),
  received_at_platform timestamptz not null,
  effective_generated_at_platform timestamptz not null,
  effective_fresh_until_platform timestamptz not null,
  updated_at timestamptz not null default clock_timestamp(),
  primary key(owner_principal,agent_principal,device_service_id),
  foreign key(home_id,active_move_id) references atum_private.agent_home_moves(home_id,move_id) on delete restrict
);
create index agent_home_connection_catalogs_device on atum_private.agent_home_connection_catalogs(device_service_id,updated_at desc);

create table atum_private.agent_home_catalog_requests (
  owner_principal uuid not null references atum.principals(id) on delete restrict,
  agent_principal uuid not null references atum.principals(id) on delete restrict,
  idempotency_key uuid not null,
  publish_id uuid not null,
  request_hash text not null check(request_hash ~ '^[a-f0-9]{64}$'),
  result jsonb not null check(jsonb_typeof(result)='object'),
  created_at timestamptz not null default clock_timestamp(),
  primary key(owner_principal,agent_principal,idempotency_key),
  unique(owner_principal,agent_principal,publish_id)
);

create table atum_private.agent_home_model_connection_refs (
  owner_principal uuid not null references atum.principals(id) on delete restrict,
  agent_principal uuid not null references atum.principals(id) on delete restrict,
  destination text not null check(destination='cloud' or destination ~ '^mac:[0-9a-f-]{36}$'),
  connection_ref text not null check(connection_ref ~ '^conn_[A-Za-z0-9_-]{16,64}$'),
  choice jsonb not null check(jsonb_typeof(choice)='object'),
  choice_revision bigint not null check(choice_revision between 1 and 9007199254740991),
  updated_at timestamptz not null default clock_timestamp(),
  primary key(owner_principal,agent_principal,destination)
);

create table atum_private.agent_home_platform_sequences (
  owner_principal uuid not null references atum.principals(id) on delete restrict,
  agent_principal uuid not null references atum.principals(id) on delete restrict,
  sequence bigint not null check(sequence between 1 and 9007199254740991),
  primary key(owner_principal,agent_principal)
);

create table atum_private.agent_home_cloud_replays (
  signer_key_id text not null references atum_private.cloud_controller_signing_keys(key_id) on delete restrict,
  command_id uuid not null,
  sequence bigint not null check(sequence between 1 and 9007199254740991),
  nonce text not null check(nonce ~ '^[A-Za-z0-9_-]{43}$'),
  expires_at timestamptz not null,
  recorded_at timestamptz not null default clock_timestamp(),
  primary key(signer_key_id,nonce),
  unique(signer_key_id,command_id),
  unique(signer_key_id,sequence)
);
create index agent_home_cloud_replay_expiry on atum_private.agent_home_cloud_replays(expires_at);

create table atum_private.agent_home_archive_pipeline_messages (
  move_id uuid not null references atum_private.agent_home_moves(move_id) on delete restrict,
  kind text not null check(kind in ('export','conversion','import','import_receipt')),
  effect_hash text not null check(effect_hash ~ '^[a-f0-9]{64}$'),
  message jsonb not null check(jsonb_typeof(message)='object'),
  result jsonb check(result is null or jsonb_typeof(result)='object'),
  result_meta jsonb check(result_meta is null or jsonb_typeof(result_meta)='object'),
  created_at timestamptz not null default clock_timestamp(),
  updated_at timestamptz not null default clock_timestamp(),
  primary key(move_id,kind)
);

create sequence atum_private.agent_home_cloud_signing_sequence as bigint
  minvalue 1 maxvalue 9007199254740991 no cycle;

create table atum_private.agent_home_cloud_dispatches (
  move_id uuid primary key references atum_private.agent_home_moves(move_id) on delete restrict,
  controller uuid not null references atum_private.cloud_controllers(id) on delete restrict,
  executor uuid not null references atum.matrix_executors(id) on delete restrict,
  cursor_sequence bigint generated always as identity unique,
  portable_nonce bytea not null check(octet_length(portable_nonce)=12),
  meta_seeds jsonb check(meta_seeds is null or jsonb_typeof(meta_seeds)='object'),
  created_at timestamptz not null default clock_timestamp(),
  updated_at timestamptz not null default clock_timestamp()
);

create table atum_private.agent_home_feature_reports (
  id bigint generated always as identity primary key,
  owner_principal uuid not null references atum.principals(id) on delete restrict,
  agent_principal uuid not null references atum.principals(id) on delete restrict,
  location_kind text not null check(location_kind in ('cloud','mac')),
  location_device_service_id uuid references atum_private.device_services(device_service_id) on delete restrict,
  home_id uuid not null references atum_private.agent_home_placements(home_id) on delete restrict,
  home_epoch bigint not null check(home_epoch between 1 and 9007199254740991),
  report_revision bigint not null check(report_revision between 1 and 9007199254740991),
  loss_codes text[] not null default '{}' check(cardinality(loss_codes)<=13),
  unknown_export_class boolean not null default false,
  conversation_override_count integer not null default 0 check(conversation_override_count between 0 and 1000000),
  reported_at timestamptz not null default clock_timestamp(),
  check((location_kind='cloud')=(location_device_service_id is null))
);
create unique index agent_home_feature_reports_location on atum_private.agent_home_feature_reports(
  owner_principal,agent_principal,location_kind,
  coalesce(location_device_service_id,'00000000-0000-0000-0000-000000000000'::uuid));

alter table atum_private.agent_home_feature_inventory_state enable row level security;
alter table atum_private.agent_home_owner_preflights enable row level security;
alter table atum_private.agent_home_owner_requests enable row level security;
alter table atum_private.agent_home_connection_catalogs enable row level security;
alter table atum_private.agent_home_catalog_requests enable row level security;
alter table atum_private.agent_home_model_connection_refs enable row level security;
alter table atum_private.agent_home_platform_sequences enable row level security;
alter table atum_private.agent_home_cloud_replays enable row level security;
alter table atum_private.agent_home_archive_pipeline_messages enable row level security;
alter table atum_private.agent_home_cloud_dispatches enable row level security;
alter table atum_private.agent_home_feature_reports enable row level security;
revoke all on sequence atum_private.agent_home_cloud_signing_sequence
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
revoke all on atum_private.agent_home_feature_inventory_state,atum_private.agent_home_owner_preflights,
  atum_private.agent_home_owner_requests,atum_private.agent_home_connection_catalogs,
  atum_private.agent_home_catalog_requests,atum_private.agent_home_model_connection_refs,
  atum_private.agent_home_platform_sequences,atum_private.agent_home_cloud_replays,
  atum_private.agent_home_archive_pipeline_messages,atum_private.agent_home_cloud_dispatches,
  atum_private.agent_home_feature_reports
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

create function atum_private.agent_home_platform_sequence_next(p_owner uuid,p_agent uuid) returns bigint
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare v bigint;
begin
  insert into atum_private.agent_home_platform_sequences(owner_principal,agent_principal,sequence)
    values(p_owner,p_agent,1)
  on conflict(owner_principal,agent_principal) do update
    set sequence=atum_private.agent_home_platform_sequences.sequence+1
  returning sequence into v;
  return v;
end $fn$;

-- 0280 used a synthetic generation 1 for every newly materialized placement.
-- A cloud home already has a canonical committed HomeStore pointer, so bind the
-- portable lineage to that exact generation on first materialization (and
-- repair only an untouched synthetic genesis row from the pre-0302 window).
create or replace function atum_private.agent_home_ensure(p_owner uuid,p_agent uuid) returns atum_private.agent_home_placements
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare p atum_private.agent_home_placements; e record; h atum_private.cloud_agent_home;
  c atum_private.agent_home_checkpoints; v_home uuid; v_generation bigint:=1; v_manifest text:=repeat('0',64);
begin
  if not atum_private.agent_home_owned(p_owner,p_agent) then raise exception 'agent_home_denied' using errcode='42501'; end if;
  perform pg_advisory_xact_lock(hashtextextended('atum.agent-home:'||p_agent::text,277));
  select * into p from atum_private.agent_home_placements where agent_principal=p_agent for update;
  if found then
    if p.location_kind='cloud' then
      select * into h from atum_private.cloud_agent_home where owner_principal=p_owner and agent_principal=p_agent for share;
      if found and h.generation<>p.selected_generation then
        select * into c from atum_private.agent_home_checkpoints where home_id=p.home_id and state='genesis' for update;
        if p.selected_generation=1 and p.rollback_floor_generation=1 and p.active_move_id is null
          and c.generation=1 and not exists(select 1 from atum_private.agent_home_checkpoints x
            where x.home_id=p.home_id and x.checkpoint_id<>c.checkpoint_id and x.state in ('reserved','committed'))
          and not exists(select 1 from atum_private.agent_home_moves x where x.home_id=p.home_id) then
          update atum_private.agent_home_checkpoints set generation=h.generation,
            producing_home_epoch=p.home_epoch,expected_placement_revision=p.placement_revision,
            manifest_sha256=h.manifest_sha256,committed_at=h.committed_at where checkpoint_id=c.checkpoint_id;
          update atum_private.agent_home_placements set selected_generation=h.generation,
            rollback_floor_generation=h.generation,updated_at=clock_timestamp()
            where home_id=p.home_id returning * into p;
        else
          raise exception 'agent_home_generation_conflict' using errcode='PT409';
        end if;
      end if;
    end if;
    return p;
  end if;
  select * into e from atum_private.agent_home_current_executor(p_owner,p_agent);
  if e.executor is null then raise exception 'agent_home_unavailable' using errcode='PT503'; end if;
  if e.location_kind='cloud' then
    select * into h from atum_private.cloud_agent_home where owner_principal=p_owner and agent_principal=p_agent for share;
    if found then v_generation:=h.generation; v_manifest:=h.manifest_sha256; end if;
  end if;
  v_home:=gen_random_uuid();
  insert into atum_private.agent_home_policies(agent_principal,owner_principal,fallback_order)
    values(p_agent,p_owner,jsonb_build_array(jsonb_build_object('destination',
      atum_private.agent_home_location(e.location_kind,case when e.location_kind='mac' then e.device_service else null end),
      'enabled',true))) on conflict(agent_principal) do nothing;
  insert into atum_private.agent_home_placements(home_id,owner_principal,agent_principal,location_kind,
      location_device_service_id,home_epoch,placement_revision,selected_generation,rollback_floor_generation)
    values(v_home,p_owner,p_agent,e.location_kind,case when e.location_kind='mac' then e.device_service else null end,
      1,1,v_generation,v_generation) returning * into p;
  insert into atum_private.agent_home_checkpoints(checkpoint_id,home_id,owner_principal,agent_principal,generation,
      parent_generation,producing_home_epoch,expected_placement_revision,manifest_sha256,upload_verified,state,committed_at)
    values(gen_random_uuid(),v_home,p_owner,p_agent,v_generation,null,1,1,v_manifest,true,'genesis',
      coalesce(h.committed_at,clock_timestamp()));
  return p;
end $fn$;

-- Owner authentication metadata can be renewed independently of one logical
-- effect. requestId and the operation idempotency key remain explicit columns;
-- the effect hash deliberately excludes meta and still conflicts on every
-- changed effect field.
create function atum_private.agent_home_owner_effect_hash(p_input jsonb) returns text
language sql immutable security definer set search_path=pg_catalog,pg_temp as $fn$
  select encode(extensions.digest(convert_to((p_input-'meta')::text,'utf8'),'sha256'),'hex')
$fn$;

create or replace function atum_private.agent_home_replay_admit(
  p_device uuid,p_signer_key_id text,p_replay jsonb
) returns text language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare v_now timestamptz:=clock_timestamp(); v_now_ms bigint; v_issued bigint; v_expires bigint; v_inserted boolean;
begin
  if coalesce(p_signer_key_id,'') !~ '^[A-Za-z0-9_-]{43}$'
    or p_replay is null or not atum_private.json_keys_exact(p_replay,array['commandId','sequence','issuedAt','expiresAt','nonce'])
    or not atum_private.json_uuid(p_replay->'commandId') or coalesce(p_replay->>'nonce','') !~ '^[A-Za-z0-9_-]{43}$' then
    raise exception 'agent_home_invalid' using errcode='22023';
  end if;
  v_now_ms:=floor(extract(epoch from v_now)*1000)::bigint;
  v_issued:=atum_private.json_int(p_replay->'issuedAt',0,9007199254740991);
  v_expires:=atum_private.json_int(p_replay->'expiresAt',0,9007199254740991);
  if atum_private.json_int(p_replay->'sequence',1,9007199254740991) is null or v_issued is null or v_expires is null
    or v_issued>v_now_ms or v_expires<=v_now_ms or v_expires>v_issued+7200000 then return 'signature_expired'; end if;
  if p_device is null then
    if not exists(select 1 from atum_private.cloud_controller_signing_keys
        where key_id=p_signer_key_id and state='active') then return 'unpinned_signer_key'; end if;
    delete from atum_private.agent_home_cloud_replays where expires_at<=v_now;
    insert into atum_private.agent_home_cloud_replays(signer_key_id,command_id,sequence,nonce,expires_at)
      values(p_signer_key_id,(p_replay->>'commandId')::uuid,(p_replay->>'sequence')::bigint,
        p_replay->>'nonce',to_timestamp(v_expires/1000.0))
      on conflict do nothing returning true into v_inserted;
  else
    delete from atum_private.agent_home_executor_replays where expires_at<=v_now;
    insert into atum_private.agent_home_executor_replays(device_service_id,signer_key_id,command_id,sequence,nonce,expires_at)
      values(p_device,p_signer_key_id,(p_replay->>'commandId')::uuid,(p_replay->>'sequence')::bigint,
        p_replay->>'nonce',to_timestamp(v_expires/1000.0))
      on conflict do nothing returning true into v_inserted;
  end if;
  return case when coalesce(v_inserted,false) then 'accepted' else 'replayed' end;
end $fn$;

create function atum_private.agent_home_owner_refusal(
  p_owner uuid,p_agent uuid,p_operation text,p_request uuid,p_move uuid,p_reason text
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare p atum_private.agent_home_placements;
begin
  select * into p from atum_private.agent_home_placements
    where owner_principal=p_owner and agent_principal=p_agent;
  return jsonb_build_object('_kind','refusal','_platformSequence',atum_private.agent_home_platform_sequence_next(p_owner,p_agent),
    'operation',p_operation,'requestId',p_request,'moveId',p_move,'outcome','refused','reason',p_reason,
    'currentHomeEpoch',p.home_epoch,'currentActiveMoveId',p.active_move_id);
end $fn$;

create function atum_private.agent_home_current_reachability(p atum_private.agent_home_placements) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $fn$
declare r atum_private.agent_home_readiness; m atum_private.agent_home_moves; v_last bigint;
  v_move_silence boolean:=false; v_fresh boolean:=false;
begin
  if p.active_move_id is not null then
    select * into m from atum_private.agent_home_moves where move_id=p.active_move_id;
    v_move_silence:=found and m.source_kind=p.location_kind
      and m.source_device_service_id is not distinct from p.location_device_service_id
      and m.status in ('draining','ready_to_commit');
  end if;
  select * into r from atum_private.agent_home_readiness x where x.home_id=p.home_id
    and x.home_epoch=p.home_epoch and x.location_kind=p.location_kind
    and x.location_device_service_id is not distinct from p.location_device_service_id
    order by x.received_at_platform desc limit 1;
  if found then
    v_last:=floor(extract(epoch from r.received_at_platform)*1000)::bigint;
    v_fresh:=r.received_at_platform>clock_timestamp()-interval '2 minutes' or v_move_silence;
    if v_fresh then
      if r.reachable and r.home_accessible and r.runtime_usable and r.matrix_intake_working then
        return jsonb_build_object('state','reachable','lastSeenAtPlatform',v_last);
      end if;
      if r.power_state in ('asleep_wakeable','asleep_not_wakeable') then
        return jsonb_build_object('state','asleep','lastSeenAtPlatform',v_last);
      end if;
      return jsonb_build_object('state','offline','lastSeenAtPlatform',v_last);
    end if;
  end if;
  select floor(extract(epoch from greatest(l.acquired_at,x.updated_at))*1000)::bigint into v_last
    from atum_private.matrix_executor_leases l
    join atum.matrix_executors x on x.id=l.executor and x.owner=l.owner and x.agent=l.agent
    left join atum_private.device_services d on d.owner_principal=l.owner and d.matrix_device_id=x.device and d.state='active'
    where l.owner=p.owner_principal and l.agent=p.agent_principal and l.expires_at>clock_timestamp()
      and case when x.kind='cloud' then 'cloud' else 'mac' end=p.location_kind
      and (case when x.kind='cloud' then null else d.device_service_id end) is not distinct from p.location_device_service_id
    limit 1;
  if found then return jsonb_build_object('state','reachable','lastSeenAtPlatform',v_last); end if;
  return jsonb_build_object('state','offline','lastSeenAtPlatform',v_last);
end $fn$;

create function atum_private.agent_home_cloud_profile_ready(p_owner uuid,p_agent uuid) returns boolean
language sql stable security definer set search_path=pg_catalog,pg_temp as $fn$
  select exists(
    select 1 from atum_private.cloud_enrollments e
    join atum.matrix_executors x on x.id=e.executor and x.state='active' and x.expires_at>clock_timestamp()
    join atum_private.cloud_file_lease_attestations a on a.agent=e.agent and a.executor=e.executor
    join atum_private.cloud_runtime_revisions r on r.active and r.revision=a.runtime_revision
      and r.definition_revision=a.definition_revision and r.capabilities=a.capabilities
    where e.owner=p_owner and e.agent=p_agent and e.kind='cloud' and e.state='active' and e.trust='trusted'
      and a.capabilities @> '["atum.agent-home/2.4"]'::jsonb
  )
$fn$;

create function atum.agent_home_cloud_participant_context(
  p_controller uuid,p_credential_digest text,p_executor uuid
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare e atum_private.cloud_enrollments; p atum_private.agent_home_placements; owner_user text;
begin
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest) then
    raise exception 'matrix_denied' using errcode='42501'; end if;
  select enrollment.* into e from atum_private.cloud_enrollments enrollment
    join atum.matrix_executors executor on executor.id=enrollment.executor
      and executor.owner=enrollment.owner and executor.agent=enrollment.agent
      and executor.state='active' and executor.expires_at>clock_timestamp()
    where enrollment.controller=p_controller and enrollment.executor=p_executor
      and enrollment.kind='cloud' and enrollment.state='active' and enrollment.trust='trusted'
    for share of enrollment,executor;
  if not found then raise exception 'matrix_denied' using errcode='42501'; end if;
  p:=atum_private.agent_home_ensure(e.owner,e.agent);
  select matrix_user into owner_user from atum_private.human_matrix_users where principal=e.owner;
  return jsonb_build_object('ownerPrincipal',e.owner,'ownerUserId',owner_user,'agentPrincipal',e.agent,
    'executorId',e.executor,'placement',atum_private.agent_home_placement_json(p));
end $fn$;

create function atum.agent_home_cloud_context(
  p_controller uuid,p_credential_digest text,p_executor uuid,p_signer_key_id text
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare context jsonb; k atum_private.cloud_controller_signing_keys;
begin
  context:=atum.agent_home_cloud_participant_context(p_controller,p_credential_digest,p_executor);
  select * into k from atum_private.cloud_controller_signing_keys
    where controller=p_controller and key_id=p_signer_key_id and state='active' for share;
  if not found then raise exception 'agent_home_denied' using errcode='42501'; end if;
  return context||jsonb_build_object('controllerKeyId',k.key_id,
    'controllerPublicKey',atum_private.b64u(k.public_key));
end $fn$;

create function atum.agent_home_feature_report(
  p_owner uuid,p_agent uuid,p_input jsonb,p_signature_valid boolean
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare p atum_private.agent_home_placements; r atum_private.agent_home_feature_reports;
  v_revision bigint; v_codes text[]; v_replay text; v_meta jsonb;
begin
  if p_input is null or not atum_private.json_keys_exact(p_input,
      array['meta','homeId','homeEpoch','reportRevision','lossCodes','unknownExportClass','conversationOverrideCount'])
    or not atum_private.json_uuid(p_input->'homeId') or jsonb_typeof(p_input->'lossCodes')<>'array'
    or jsonb_array_length(p_input->'lossCodes')>13 or jsonb_typeof(p_input->'unknownExportClass')<>'boolean'
    or atum_private.json_int(p_input->'conversationOverrideCount',0,1000000) is null
    or p_signature_valid is not true then raise exception 'agent_home_invalid' using errcode='22023'; end if;
  begin
    select coalesce(array_agg(value order by value collate "C"),array[]::text[]) into v_codes
      from jsonb_array_elements_text(p_input->'lossCodes');
  exception when others then raise exception 'agent_home_invalid' using errcode='22023'; end;
  if cardinality(v_codes)<>(select count(distinct value) from jsonb_array_elements_text(p_input->'lossCodes'))
    or exists(select 1 from unnest(v_codes) code where code not in
      ('google_protected_route','protected_private_skill','cloud_browser_session','cloud_computer',
       'drive_publication','routine_execution','push_delivery','changes_since_last_checkpoint_lost',
       'model_source_changes_to_atum','local_tools_unavailable','local_files_unavailable',
       'local_browser_sessions_unavailable','conversation_overrides_cleared')) then
    raise exception 'agent_home_invalid' using errcode='22023'; end if;
  select * into p from atum_private.agent_home_placements
    where owner_principal=p_owner and agent_principal=p_agent for update;
  if not found or p.home_id<>(p_input->>'homeId')::uuid
    or p.home_epoch<>(p_input->>'homeEpoch')::bigint then
    raise exception 'agent_home_stale_cas' using errcode='PT409'; end if;
  v_revision:=atum_private.json_int(p_input->'reportRevision',1,9007199254740991);
  v_meta:=p_input->'meta';
  v_replay:=atum_private.agent_home_replay_admit(p.location_device_service_id,v_meta->>'signerKeyId',jsonb_build_object(
    'commandId',v_meta->'commandId','sequence',v_meta->'sequence','issuedAt',v_meta->'issuedAt',
    'expiresAt',v_meta->'expiresAt','nonce',v_meta->'nonce'));
  select * into r from atum_private.agent_home_feature_reports report
    where report.owner_principal=p_owner and report.agent_principal=p_agent and report.location_kind=p.location_kind
      and report.location_device_service_id is not distinct from p.location_device_service_id for update;
  if found and v_revision<r.report_revision then raise exception 'agent_home_stale_cas' using errcode='PT409'; end if;
  if v_replay<>'accepted' then
    if found and v_revision=r.report_revision and r.loss_codes=v_codes
      and r.unknown_export_class=(p_input->>'unknownExportClass')::boolean
      and r.conversation_override_count=(p_input->>'conversationOverrideCount')::integer then
      return jsonb_build_object('outcome','replay','reportRevision',r.report_revision); end if;
    raise exception 'agent_home_idempotency_conflict' using errcode='PT409';
  end if;
  if found then
    if v_revision=r.report_revision and (r.loss_codes<>v_codes
        or r.unknown_export_class<>(p_input->>'unknownExportClass')::boolean
        or r.conversation_override_count<>(p_input->>'conversationOverrideCount')::integer) then
      raise exception 'agent_home_idempotency_conflict' using errcode='PT409'; end if;
    update atum_private.agent_home_feature_reports set home_id=p.home_id,home_epoch=p.home_epoch,
      report_revision=v_revision,loss_codes=v_codes,unknown_export_class=(p_input->>'unknownExportClass')::boolean,
      conversation_override_count=(p_input->>'conversationOverrideCount')::integer,reported_at=clock_timestamp()
      where id=r.id;
  else
    insert into atum_private.agent_home_feature_reports(owner_principal,agent_principal,location_kind,
      location_device_service_id,home_id,home_epoch,report_revision,loss_codes,unknown_export_class,
      conversation_override_count) values(p_owner,p_agent,p.location_kind,p.location_device_service_id,
      p.home_id,p.home_epoch,v_revision,v_codes,(p_input->>'unknownExportClass')::boolean,
      (p_input->>'conversationOverrideCount')::integer);
  end if;
  return jsonb_build_object('outcome','accepted','reportRevision',v_revision);
end $fn$;

create function atum.agent_home_cloud_checkpoint_commit(
  p_owner uuid,p_agent uuid,p_checkpoint uuid,p_capture jsonb,p_home jsonb,p_signature_valid boolean
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare p atum_private.agent_home_placements; m atum_private.agent_home_moves;
  c atum_private.agent_home_checkpoints; h atum_private.cloud_agent_home; e record;
  admitted jsonb; v_replay text; v_generation bigint; v_parent bigint; v_revision bigint;
begin
  if p_checkpoint is null or p_capture is null or p_home is null or p_signature_valid is not true
    or p_capture->'meta'->>'signer'<>'cloud_workload'
    or p_capture->>'reason'<>'move_drain' then raise exception 'agent_home_invalid' using errcode='22023'; end if;
  select * into p from atum_private.agent_home_placements
    where owner_principal=p_owner and agent_principal=p_agent for update;
  select * into m from atum_private.agent_home_moves where move_id=p.active_move_id and home_id=p.home_id for update;
  if not found or p.location_kind<>'cloud' or m.source_kind<>'cloud'
    or m.status<>'draining' or m.drain_result<>'quiesced' then
    raise exception 'agent_home_state_conflict' using errcode='PT409'; end if;
  select * into c from atum_private.agent_home_checkpoints
    where checkpoint_id=p_checkpoint and home_id=p.home_id for update;
  if found then
    if c.state='committed' and c.generation=(p_capture->>'generation')::bigint
      and c.parent_generation=(p_capture->>'parentGeneration')::bigint
      and c.manifest_sha256=p_capture->>'manifestSha256' then
      return jsonb_build_object('_platformSequence',atum_private.agent_home_platform_sequence_next(p_owner,p_agent),
        'fence',p_capture->'fence','expectedHomeEpoch',c.producing_home_epoch,
        'expectedPlacementRevision',c.expected_placement_revision,'nextPlacementRevision',p.placement_revision,
        'generation',c.generation,'selectedGenerationBefore',c.parent_generation,'parentGeneration',c.parent_generation,
        'producingHomeEpoch',c.producing_home_epoch,'eraseEpoch',p.erase_epoch,'manifestSha256',c.manifest_sha256,
        'uploadVerified',true,'outcome','already_committed');
    end if;
    raise exception 'agent_home_idempotency_conflict' using errcode='PT409';
  end if;
  admitted:=atum.agent_home_authority_admit(p_owner,p_agent,'checkpoint',p_capture->'fence',
    p_capture->'meta'->>'signerKeyId',p_signature_valid);
  if admitted->>'outcome'<>'accepted' then return admitted; end if;
  v_replay:=atum_private.agent_home_replay_admit(null,p_capture->'meta'->>'signerKeyId',jsonb_build_object(
    'commandId',p_capture->'meta'->'commandId','sequence',p_capture->'meta'->'sequence',
    'issuedAt',p_capture->'meta'->'issuedAt','expiresAt',p_capture->'meta'->'expiresAt','nonce',p_capture->'meta'->'nonce'));
  if v_replay<>'accepted' then return jsonb_build_object('outcome','refused','reason',v_replay); end if;
  v_generation:=atum_private.json_int(p_capture->'generation',1,9007199254740991);
  v_parent:=atum_private.json_int(p_capture->'parentGeneration',1,9007199254740991);
  v_revision:=atum_private.json_int(p_capture->'expectedPlacementRevision',1,9007199254740991);
  if v_generation is null or v_parent is null or v_generation<>v_parent+1 or v_parent<>p.selected_generation
    or v_revision<>p.placement_revision or p_capture->'fence'->>'homeId'<>p.home_id::text
    or (p_capture->'fence'->>'homeEpoch')::bigint<>p.home_epoch
    or p_capture->>'manifestSha256'<>p_home->>'manifestSha256'
    or not atum_private.cloud_agent_home_ref_valid(p_home,p_owner,p_agent,v_generation) then
    return jsonb_build_object('outcome','stale_revision');
  end if;
  select * into h from atum_private.cloud_agent_home
    where owner_principal=p_owner and agent_principal=p_agent for update;
  if not found or h.generation<>v_parent then return jsonb_build_object('outcome','stale_revision'); end if;
  select * into e from atum_private.agent_home_current_executor(p_owner,p_agent);
  insert into atum_private.cloud_agent_home_history select h.* on conflict(agent_principal,generation) do nothing;
  update atum_private.cloud_agent_home set generation=v_generation,manifest_key=p_home->>'manifestKey',
    manifest_sha256=p_home->>'manifestSha256',size_bytes=(p_home->>'sizeBytes')::bigint,
    image_digest=p_home->>'imageDigest',config_digest=p_home->>'configDigest',
    quiesced=(p_home->>'quiesced')::boolean,parent_generation=v_parent,
    committed_lease_generation=e.executor_term,committed_invocation=null,committed_at=clock_timestamp()
    where agent_principal=p_agent;
  insert into atum_private.agent_home_checkpoints(checkpoint_id,home_id,owner_principal,agent_principal,
    generation,parent_generation,producing_home_epoch,expected_placement_revision,move_id,
    manifest_sha256,upload_verified,state,committed_at)
  values(p_checkpoint,p.home_id,p_owner,p_agent,v_generation,v_parent,p.home_epoch,p.placement_revision,
    m.move_id,p_capture->>'manifestSha256',true,'committed',clock_timestamp()) returning * into c;
  update atum_private.agent_home_placements set selected_generation=v_generation,
    placement_revision=placement_revision+1,updated_at=clock_timestamp()
    where home_id=p.home_id returning * into p;
  update atum_private.agent_home_moves set status='ready_to_commit',checkpoint_generation=v_generation
    where move_id=m.move_id;
  return jsonb_build_object('_platformSequence',atum_private.agent_home_platform_sequence_next(p_owner,p_agent),
    'fence',p_capture->'fence','expectedHomeEpoch',c.producing_home_epoch,
    'expectedPlacementRevision',c.expected_placement_revision,'nextPlacementRevision',p.placement_revision,
    'generation',c.generation,'selectedGenerationBefore',c.parent_generation,'parentGeneration',c.parent_generation,
    'producingHomeEpoch',c.producing_home_epoch,'eraseEpoch',p.erase_epoch,'manifestSha256',c.manifest_sha256,
    'uploadVerified',true,'outcome','committed');
end $fn$;

create function atum_private.agent_home_response_signing_seed(
  p_owner uuid,p_agent uuid,p_request uuid
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare v_now bigint:=floor(extract(epoch from clock_timestamp())*1000)::bigint;
begin
  return jsonb_build_object('requestId',p_request,'commandId',gen_random_uuid(),
    'sequence',atum_private.agent_home_platform_sequence_next(p_owner,p_agent),
    'issuedAt',v_now,'expiresAt',v_now+15000,'nonce',atum_private.b64u(extensions.gen_random_bytes(32)));
end $fn$;

create function atum_private.agent_home_cloud_meta_seed(p_executor uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare v_now bigint:=floor(extract(epoch from clock_timestamp())*1000)::bigint;
begin
  return jsonb_build_object('requestId',gen_random_uuid(),'commandId',gen_random_uuid(),
    'deviceServiceId',p_executor,'sequence',nextval('atum_private.agent_home_cloud_signing_sequence'),
    'issuedAt',v_now,'expiresAt',v_now+7200000,'nonce',atum_private.b64u(extensions.gen_random_bytes(32)));
end $fn$;

create function atum.agent_home_cloud_export_admit(
  p_owner uuid,p_agent uuid,p_input jsonb,p_signature_valid boolean
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare p atum_private.agent_home_placements; m atum_private.agent_home_moves;
  prior atum_private.agent_home_archive_pipeline_messages; c atum_private.agent_home_checkpoints;
  admitted jsonb; v_hash text; v_replay text; payload jsonb; seed jsonb;
begin
  if p_input is null or p_signature_valid is not true or p_input->'meta'->>'signer'<>'cloud_workload'
    or not atum_private.json_uuid(p_input->'moveId') then raise exception 'agent_home_invalid' using errcode='22023'; end if;
  v_hash:=atum_private.agent_home_owner_effect_hash(p_input);
  select * into prior from atum_private.agent_home_archive_pipeline_messages
    where move_id=(p_input->>'moveId')::uuid and kind='export';
  if found then
    if prior.effect_hash<>v_hash then raise exception 'agent_home_idempotency_conflict' using errcode='PT409'; end if;
    return jsonb_build_object('payload',prior.result,'signing',prior.result_meta,'replay',true);
  end if;
  select * into p from atum_private.agent_home_placements where owner_principal=p_owner and agent_principal=p_agent for update;
  select * into m from atum_private.agent_home_moves where move_id=(p_input->>'moveId')::uuid and home_id=p.home_id for update;
  select * into c from atum_private.agent_home_checkpoints where home_id=p.home_id and generation=p.selected_generation
    and state='committed' and upload_verified for share;
  if not found or p.active_move_id is distinct from m.move_id or m.source_kind<>'cloud'
    or m.status<>'ready_to_commit' or p_input->>'expectedActiveMoveId'<>m.move_id::text
    or p_input->'lineage'->>'ownerUserId' is distinct from
      (select matrix_user from atum_private.human_matrix_users where principal=p_owner)
    or p_input->'lineage'->>'agentPrincipal'<>p_agent::text
    or p_input->'lineage'->>'homeId'<>p.home_id::text
    or p_input->'lineage'->'source'<>atum_private.agent_home_location(m.source_kind,m.source_device_service_id)
    or (p_input->'lineage'->>'homeEpoch')::bigint<>p.home_epoch
    or (p_input->'lineage'->>'placementRevision')::bigint<>p.placement_revision
    or (p_input->'lineage'->>'generation')::bigint<>p.selected_generation
    or (p_input->'lineage'->>'parentGeneration')::bigint<>c.parent_generation
    or p_input->'lineage'->>'manifestSha256'<>c.manifest_sha256 then
    raise exception 'agent_home_stale_cas' using errcode='PT409'; end if;
  admitted:=atum.agent_home_authority_admit(p_owner,p_agent,'checkpoint',p_input->'fence',
    p_input->'meta'->>'signerKeyId',p_signature_valid);
  if admitted->>'outcome'<>'accepted' then return jsonb_build_object('refusal',admitted); end if;
  v_replay:=atum_private.agent_home_replay_admit(null,p_input->'meta'->>'signerKeyId',jsonb_build_object(
    'commandId',p_input->'meta'->'commandId','sequence',p_input->'meta'->'sequence',
    'issuedAt',p_input->'meta'->'issuedAt','expiresAt',p_input->'meta'->'expiresAt','nonce',p_input->'meta'->'nonce'));
  if v_replay<>'accepted' then raise exception 'agent_home_idempotency_conflict' using errcode='PT409'; end if;
  payload:=jsonb_build_object('moveId',m.move_id,'sourceArchiveSha256',p_input->>'sourceArchiveSha256',
    'lineage',p_input->'lineage','outcome','exported','reason',null);
  seed:=atum_private.agent_home_response_signing_seed(p_owner,p_agent,(p_input->'meta'->>'requestId')::uuid);
  insert into atum_private.agent_home_archive_pipeline_messages(move_id,kind,effect_hash,message,result,result_meta)
    values(m.move_id,'export',v_hash,p_input,payload,seed);
  return jsonb_build_object('payload',payload,'signing',seed,'replay',false);
end $fn$;

create function atum.agent_home_archive_conversion_admit(
  p_owner uuid,p_agent uuid,p_input jsonb,p_signature_valid boolean
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare p atum_private.agent_home_placements; m atum_private.agent_home_moves;
  exported atum_private.agent_home_archive_pipeline_messages; prior atum_private.agent_home_archive_pipeline_messages;
  v_hash text; v_replay text; payload jsonb; seed jsonb;
begin
  if p_input is null or p_signature_valid is not true or p_input->'meta'->>'signer'<>'platform_controller'
    or not atum_private.json_uuid(p_input->'moveId') then raise exception 'agent_home_invalid' using errcode='22023'; end if;
  v_hash:=atum_private.agent_home_owner_effect_hash(p_input);
  select * into prior from atum_private.agent_home_archive_pipeline_messages
    where move_id=(p_input->>'moveId')::uuid and kind='conversion';
  if found then
    if prior.effect_hash<>v_hash then raise exception 'agent_home_idempotency_conflict' using errcode='PT409'; end if;
    return jsonb_build_object('payload',prior.result,'signing',prior.result_meta,'replay',true);
  end if;
  select * into p from atum_private.agent_home_placements where owner_principal=p_owner and agent_principal=p_agent for update;
  select * into m from atum_private.agent_home_moves where move_id=(p_input->>'moveId')::uuid and home_id=p.home_id for update;
  select * into exported from atum_private.agent_home_archive_pipeline_messages where move_id=m.move_id and kind='export';
  if not found or p.active_move_id is distinct from m.move_id or m.source_kind<>'cloud' or m.status<>'ready_to_commit'
    or p_input->'lineage'<>exported.message->'lineage'
    or p_input->>'sourceArchiveSha256'<>exported.message->>'sourceArchiveSha256'
    or p_input->>'portableManifestSha256'<>p_input->'lineage'->>'manifestSha256' then
    raise exception 'agent_home_stale_cas' using errcode='PT409'; end if;
  v_replay:=atum_private.agent_home_replay_admit(null,p_input->'meta'->>'signerKeyId',jsonb_build_object(
    'commandId',p_input->'meta'->'commandId','sequence',p_input->'meta'->'sequence',
    'issuedAt',p_input->'meta'->'issuedAt','expiresAt',p_input->'meta'->'expiresAt','nonce',p_input->'meta'->'nonce'));
  if v_replay<>'accepted' then raise exception 'agent_home_idempotency_conflict' using errcode='PT409'; end if;
  payload:=jsonb_build_object('moveId',m.move_id,'sourceArchiveSha256',p_input->>'sourceArchiveSha256',
    'portableArchiveSha256',p_input->>'portableArchiveSha256','lineage',p_input->'lineage',
    'outcome','converted','reason',null);
  seed:=atum_private.agent_home_response_signing_seed(p_owner,p_agent,(p_input->'meta'->>'requestId')::uuid);
  insert into atum_private.agent_home_archive_pipeline_messages(move_id,kind,effect_hash,message,result,result_meta)
    values(m.move_id,'conversion',v_hash,p_input,payload,seed);
  return jsonb_build_object('payload',payload,'signing',seed,'replay',false);
end $fn$;

create function atum.agent_home_archive_import_stage(
  p_owner uuid,p_agent uuid,p_input jsonb,p_signature_valid boolean
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare p atum_private.agent_home_placements; m atum_private.agent_home_moves;
  converted atum_private.agent_home_archive_pipeline_messages; prior atum_private.agent_home_archive_pipeline_messages;
  v_hash text; v_replay text;
begin
  if p_input is null or p_signature_valid is not true or p_input->'meta'->>'signer'<>'platform_controller'
    or not atum_private.json_uuid(p_input->'moveId') then raise exception 'agent_home_invalid' using errcode='22023'; end if;
  v_hash:=atum_private.agent_home_owner_effect_hash(p_input);
  select * into prior from atum_private.agent_home_archive_pipeline_messages
    where move_id=(p_input->>'moveId')::uuid and kind='import';
  if found then
    if prior.effect_hash<>v_hash then raise exception 'agent_home_idempotency_conflict' using errcode='PT409'; end if;
    return jsonb_build_object('outcome','replay');
  end if;
  select * into p from atum_private.agent_home_placements where owner_principal=p_owner and agent_principal=p_agent for update;
  select * into m from atum_private.agent_home_moves where move_id=(p_input->>'moveId')::uuid and home_id=p.home_id for update;
  if not found or p.active_move_id is distinct from m.move_id or m.status<>'ready_to_commit'
    or p_input->'target'<>atum_private.agent_home_location(m.target_kind,m.target_device_service_id)
    or p_input->'lineage'->>'homeId'<>p.home_id::text
    or (p_input->'lineage'->>'placementRevision')::bigint<>p.placement_revision
    or (p_input->'lineage'->>'generation')::bigint<>p.selected_generation then
    raise exception 'agent_home_stale_cas' using errcode='PT409'; end if;
  if m.source_kind='cloud' then
    select * into converted from atum_private.agent_home_archive_pipeline_messages
      where move_id=m.move_id and kind='conversion';
    if not found or converted.message->'lineage'<>p_input->'lineage'
      or converted.message->>'portableArchiveSha256'<>p_input->>'portableArchiveSha256'
      or converted.message->>'portableManifestSha256'<>p_input->>'portableManifestSha256' then
      raise exception 'agent_home_archive_required' using errcode='PT409'; end if;
    if not exists(select 1 from atum_private.agent_home_checkpoint_archives archive
        where archive.home_id=p.home_id and archive.generation=p.selected_generation and archive.state='ready'
          and archive.archive_sha256=p_input->>'portableArchiveSha256'
          and archive.manifest_sha256=p_input->>'portableManifestSha256') then
      raise exception 'agent_home_archive_required' using errcode='PT409'; end if;
  end if;
  v_replay:=atum_private.agent_home_replay_admit(null,p_input->'meta'->>'signerKeyId',jsonb_build_object(
    'commandId',p_input->'meta'->'commandId','sequence',p_input->'meta'->'sequence',
    'issuedAt',p_input->'meta'->'issuedAt','expiresAt',p_input->'meta'->'expiresAt','nonce',p_input->'meta'->'nonce'));
  if v_replay<>'accepted' then raise exception 'agent_home_idempotency_conflict' using errcode='PT409'; end if;
  insert into atum_private.agent_home_archive_pipeline_messages(move_id,kind,effect_hash,message)
    values(m.move_id,'import',v_hash,p_input);
  return jsonb_build_object('outcome','staged');
end $fn$;

create function atum.agent_home_archive_import_read(p_owner uuid,p_agent uuid,p_move uuid) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $fn$
declare p atum_private.agent_home_placements; m atum_private.agent_home_moves;
  imported atum_private.agent_home_archive_pipeline_messages;
begin
  select * into p from atum_private.agent_home_placements where owner_principal=p_owner and agent_principal=p_agent;
  select * into m from atum_private.agent_home_moves where move_id=p_move and home_id=p.home_id;
  select * into imported from atum_private.agent_home_archive_pipeline_messages where move_id=p_move and kind='import';
  if not found or p.active_move_id is distinct from p_move or m.status<>'ready_to_commit'
    or m.target_kind<>'mac' then raise exception 'agent_home_import_not_found' using errcode='PT404'; end if;
  return imported.message;
end $fn$;

create function atum.agent_home_archive_import_receipt_admit(
  p_owner uuid,p_agent uuid,p_input jsonb,p_signature_valid boolean,p_device uuid default null
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare p atum_private.agent_home_placements; m atum_private.agent_home_moves;
  imported atum_private.agent_home_archive_pipeline_messages; prior atum_private.agent_home_archive_pipeline_messages;
  v_hash text; v_replay text;
begin
  if p_input is null or p_signature_valid is not true or not atum_private.json_uuid(p_input->'moveId') then
    raise exception 'agent_home_invalid' using errcode='22023'; end if;
  v_hash:=atum_private.agent_home_owner_effect_hash(p_input);
  select * into prior from atum_private.agent_home_archive_pipeline_messages
    where move_id=(p_input->>'moveId')::uuid and kind='import_receipt';
  if found then
    if prior.effect_hash<>v_hash then raise exception 'agent_home_idempotency_conflict' using errcode='PT409'; end if;
    return prior.message;
  end if;
  select * into p from atum_private.agent_home_placements where owner_principal=p_owner and agent_principal=p_agent for update;
  select * into m from atum_private.agent_home_moves where move_id=(p_input->>'moveId')::uuid and home_id=p.home_id for update;
  select * into imported from atum_private.agent_home_archive_pipeline_messages where move_id=m.move_id and kind='import';
  if not found or p.active_move_id is distinct from m.move_id or m.status<>'ready_to_commit'
    or p_input->'target'<>imported.message->'target' or p_input->'lineage'<>imported.message->'lineage'
    or p_input->>'portableArchiveSha256'<>imported.message->>'portableArchiveSha256'
    or p_input->>'portableManifestSha256'<>imported.message->>'portableManifestSha256'
    or p_input->>'outcome' not in ('imported','replay') or p_input->'reason'<>'null'::jsonb
    or m.target_kind='mac' and p_device is distinct from m.target_device_service_id
    or m.target_kind='cloud' and p_device is not null then
    raise exception 'agent_home_stale_cas' using errcode='PT409'; end if;
  v_replay:=atum_private.agent_home_replay_admit(p_device,p_input->'meta'->>'signerKeyId',jsonb_build_object(
    'commandId',p_input->'meta'->'commandId','sequence',p_input->'meta'->'sequence',
    'issuedAt',p_input->'meta'->'issuedAt','expiresAt',p_input->'meta'->'expiresAt','nonce',p_input->'meta'->'nonce'));
  if v_replay<>'accepted' then raise exception 'agent_home_idempotency_conflict' using errcode='PT409'; end if;
  insert into atum_private.agent_home_archive_pipeline_messages(move_id,kind,effect_hash,message)
    values(m.move_id,'import_receipt',v_hash,p_input);
  update atum_private.agent_home_moves set owner_conversation_overrides_cleared=true where move_id=m.move_id;
  return p_input;
end $fn$;

create function atum.agent_home_archive_import_receipt_read(
  p_owner uuid,p_agent uuid,p_move uuid
) returns jsonb language sql stable security definer set search_path=pg_catalog,pg_temp as $fn$
  select message from atum_private.agent_home_archive_pipeline_messages
  where move_id=p_move and kind='import_receipt'
    and exists(select 1 from atum_private.agent_home_moves m
      where m.move_id=p_move and m.owner_principal=p_owner and m.agent_principal=p_agent)
$fn$;

create function atum.agent_home_cloud_archive_upload_begin(
  p_owner uuid,p_agent uuid,p_move uuid,p_generation bigint,p_byte_size bigint
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare p atum_private.agent_home_placements; m atum_private.agent_home_moves;
  c atum_private.agent_home_checkpoints; a atum_private.agent_home_checkpoint_archives;
  v_token uuid:=gen_random_uuid(); v_path text;
begin
  if p_move is null or p_generation is null or p_byte_size not between 1 and 2147483648 then
    raise exception 'agent_home_invalid' using errcode='22023'; end if;
  select * into p from atum_private.agent_home_placements where owner_principal=p_owner and agent_principal=p_agent for update;
  select * into m from atum_private.agent_home_moves where move_id=p_move and home_id=p.home_id for update;
  select * into c from atum_private.agent_home_checkpoints
    where home_id=p.home_id and generation=p_generation and state='committed' for update;
  if not found or p.active_move_id is distinct from p_move or m.source_kind<>'cloud'
    or m.target_kind<>'mac' or m.status<>'ready_to_commit' or c.checkpoint_id is null then
    raise exception 'agent_home_denied' using errcode='42501'; end if;
  select * into a from atum_private.agent_home_checkpoint_archives where checkpoint_id=c.checkpoint_id for update;
  if found and a.state='ready' then
    if a.byte_size<>p_byte_size then return jsonb_build_object('outcome','conflict'); end if;
    return jsonb_build_object('outcome','stored','homeId',a.home_id,'checkpointId',a.checkpoint_id,
      'generation',a.generation,'bucket',a.storage_bucket,'path',a.storage_path,
      'bytes',a.byte_size,'sha256',a.archive_sha256,'manifestSha256',a.manifest_sha256,'rootVersion',a.root_version);
  end if;
  if found and a.upload_expires_at>clock_timestamp() then
    return jsonb_build_object('outcome','busy','retryAfterSeconds',greatest(1,
      ceil(extract(epoch from a.upload_expires_at-clock_timestamp()))::integer)); end if;
  v_path:='agent-home/v2.1/'||p_owner::text||'/'||p_agent::text||'/'||p.home_id::text
    ||'/generations/'||p_generation::text||'/'||c.checkpoint_id::text||'.'||v_token::text||'.sealed';
  insert into atum_private.agent_home_checkpoint_archives(checkpoint_id,home_id,owner_principal,
    agent_principal,generation,storage_path,byte_size,root_version,state,upload_token,upload_expires_at)
  values(c.checkpoint_id,p.home_id,p_owner,p_agent,p_generation,v_path,p_byte_size,1,'uploading',v_token,
    clock_timestamp()+interval '90 seconds')
  on conflict(checkpoint_id) do update set storage_path=excluded.storage_path,byte_size=excluded.byte_size,
    root_version=excluded.root_version,state='uploading',archive_sha256=null,manifest_sha256=null,
    upload_token=excluded.upload_token,upload_expires_at=excluded.upload_expires_at,updated_at=clock_timestamp()
  returning * into a;
  return jsonb_build_object('outcome','upload','homeId',a.home_id,'checkpointId',a.checkpoint_id,
    'generation',a.generation,'bucket',a.storage_bucket,'path',a.storage_path,'uploadToken',a.upload_token,
    'uploadExpiresAt',floor(extract(epoch from a.upload_expires_at)*1000)::bigint,'rootVersion',a.root_version);
end $fn$;

create function atum.agent_home_cloud_archive_upload_check(
  p_owner uuid,p_agent uuid,p_move uuid,p_generation bigint,p_upload_token uuid,p_byte_size bigint
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare p atum_private.agent_home_placements; a atum_private.agent_home_checkpoint_archives;
begin
  select * into p from atum_private.agent_home_placements where owner_principal=p_owner and agent_principal=p_agent;
  select archive.* into a from atum_private.agent_home_checkpoint_archives archive
    join atum_private.agent_home_moves move on move.home_id=archive.home_id and move.move_id=p_move
    where archive.home_id=p.home_id and archive.generation=p_generation;
  if not found or p.active_move_id is distinct from p_move or a.byte_size<>p_byte_size then
    return jsonb_build_object('outcome','conflict'); end if;
  if a.state='ready' then return jsonb_build_object('outcome','stored','homeId',a.home_id,
    'checkpointId',a.checkpoint_id,'generation',a.generation,'bucket',a.storage_bucket,'path',a.storage_path,
    'bytes',a.byte_size,'sha256',a.archive_sha256,'manifestSha256',a.manifest_sha256,'rootVersion',a.root_version); end if;
  if a.upload_token is distinct from p_upload_token or a.upload_expires_at<=clock_timestamp() then
    return jsonb_build_object('outcome','conflict'); end if;
  return jsonb_build_object('outcome','upload','homeId',a.home_id,'checkpointId',a.checkpoint_id,
    'generation',a.generation,'bucket',a.storage_bucket,'path',a.storage_path,'uploadToken',a.upload_token,
    'uploadExpiresAt',floor(extract(epoch from a.upload_expires_at)*1000)::bigint,'rootVersion',a.root_version);
end $fn$;

create function atum.agent_home_cloud_archive_upload_complete(
  p_owner uuid,p_agent uuid,p_move uuid,p_generation bigint,p_upload_token uuid,p_byte_size bigint,
  p_archive_sha256 text
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare p atum_private.agent_home_placements; c atum_private.agent_home_checkpoints;
  a atum_private.agent_home_checkpoint_archives;
begin
  if p_upload_token is null or p_byte_size not between 1 and 2147483648
    or coalesce(p_archive_sha256,'') !~ '^[a-f0-9]{64}$' then
    raise exception 'agent_home_invalid' using errcode='22023'; end if;
  select * into p from atum_private.agent_home_placements where owner_principal=p_owner and agent_principal=p_agent for update;
  select archive.* into a from atum_private.agent_home_checkpoint_archives archive
    join atum_private.agent_home_moves move on move.home_id=archive.home_id and move.move_id=p_move
    where archive.home_id=p.home_id and archive.generation=p_generation for update of archive;
  select * into c from atum_private.agent_home_checkpoints where checkpoint_id=a.checkpoint_id for update;
  if not found or p.active_move_id is distinct from p_move or a.state<>'uploading'
    or a.upload_token is distinct from p_upload_token or a.upload_expires_at<=clock_timestamp()
    or a.byte_size<>p_byte_size then raise exception 'agent_home_archive_conflict' using errcode='PT409'; end if;
  update atum_private.agent_home_checkpoint_archives set state='ready',archive_sha256=p_archive_sha256,
    manifest_sha256=c.manifest_sha256,upload_token=null,upload_expires_at=null,updated_at=clock_timestamp()
    where checkpoint_id=a.checkpoint_id returning * into a;
  return jsonb_build_object('outcome','stored','bytes',a.byte_size,'sha256',a.archive_sha256,
    'manifestSha256',a.manifest_sha256,'rootVersion',a.root_version);
end $fn$;

create function atum.agent_home_cloud_archive_read(
  p_owner uuid,p_agent uuid,p_move uuid,p_generation bigint
) returns jsonb language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $fn$
declare p atum_private.agent_home_placements; m atum_private.agent_home_moves;
  a atum_private.agent_home_checkpoint_archives;
begin
  select * into p from atum_private.agent_home_placements where owner_principal=p_owner and agent_principal=p_agent;
  select * into m from atum_private.agent_home_moves where move_id=p_move and home_id=p.home_id;
  select archive.* into a from atum_private.agent_home_checkpoint_archives archive
    join atum_private.agent_home_checkpoints checkpoint on checkpoint.checkpoint_id=archive.checkpoint_id
    where archive.home_id=p.home_id and archive.generation=p_generation and archive.state='ready'
      and archive.manifest_sha256 is not null and checkpoint.state='committed';
  if not found or p.active_move_id is distinct from p_move or m.target_kind<>'cloud'
    or m.status<>'ready_to_commit' then raise exception 'agent_home_archive_not_found' using errcode='PT404'; end if;
  return jsonb_build_object('homeId',a.home_id,'checkpointId',a.checkpoint_id,'generation',a.generation,
    'bucket',a.storage_bucket,'path',a.storage_path,'bytes',a.byte_size,'sha256',a.archive_sha256,
    'manifestSha256',a.manifest_sha256,'rootVersion',a.root_version);
end $fn$;

create function atum.agent_home_cloud_key_binding(
  p_owner uuid,p_agent uuid,p_move uuid
) returns jsonb language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $fn$
declare p atum_private.agent_home_placements; m atum_private.agent_home_moves;
begin
  select * into p from atum_private.agent_home_placements where owner_principal=p_owner and agent_principal=p_agent;
  select * into m from atum_private.agent_home_moves where move_id=p_move and home_id=p.home_id;
  if not found or p.active_move_id is distinct from p_move or m.status not in ('requested','draining','ready_to_commit')
    or m.source_kind<>'cloud' and m.target_kind<>'cloud' then
    raise exception 'agent_home_denied' using errcode='42501'; end if;
  return jsonb_build_object('homeId',p.home_id,'homeEpoch',p.home_epoch,'moveId',m.move_id,
    'selectedGeneration',p.selected_generation);
end $fn$;

create function atum.agent_home_cloud_move_feed(
  p_controller uuid,p_credential_digest text,p_executor uuid,p_cursor text
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare e atum_private.cloud_enrollments; p atum_private.agent_home_placements;
  m atum_private.agent_home_moves; d atum_private.agent_home_cloud_dispatches;
  v_cursor bigint:=0; v_direction text; reach jsonb; observation jsonb;
begin
  if p_cursor is not null and p_cursor !~ '^c(0|[1-9][0-9]{0,15})$' then
    raise exception 'agent_home_invalid' using errcode='22023'; end if;
  if p_cursor is not null then v_cursor:=substr(p_cursor,2)::bigint; end if;
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest) then
    raise exception 'matrix_denied' using errcode='42501'; end if;
  select enrollment.* into e from atum_private.cloud_enrollments enrollment
    join atum.matrix_executors executor on executor.id=enrollment.executor
      and executor.owner=enrollment.owner and executor.agent=enrollment.agent
      and executor.state='active' and executor.expires_at>clock_timestamp()
    where enrollment.controller=p_controller and enrollment.executor=p_executor
      and enrollment.kind='cloud' and enrollment.state='active' and enrollment.trust='trusted'
    for share of enrollment,executor;
  if not found then raise exception 'matrix_denied' using errcode='42501'; end if;
  perform atum_private.agent_home_move_maintenance(e.owner,e.agent);
  p:=atum_private.agent_home_ensure(e.owner,e.agent);
  if p.active_move_id is null then
    return jsonb_build_object('cursor','c'||v_cursor::text,'pollAfterMs',5000,'observations','[]'::jsonb); end if;
  select * into m from atum_private.agent_home_moves where move_id=p.active_move_id for update;
  if not found or m.status not in ('requested','draining','ready_to_commit')
    or not (m.source_kind='cloud' or m.target_kind='cloud') then
    return jsonb_build_object('cursor','c'||v_cursor::text,'pollAfterMs',5000,'observations','[]'::jsonb); end if;
  -- The cloud source must see requested/draining work so it can quiesce and
  -- checkpoint. A cloud target has no legal work until the Mac source has
  -- produced the committed portable generation; do not dispatch a partial
  -- observation that cannot yet carry its import instruction or archive.
  if m.target_kind='cloud' and m.status<>'ready_to_commit' then
    return jsonb_build_object('cursor','c'||v_cursor::text,'pollAfterMs',5000,'observations','[]'::jsonb); end if;
  v_direction:=case when m.source_kind='cloud' then 'cloud_to_mac' else 'mac_to_cloud' end;
  insert into atum_private.agent_home_cloud_dispatches(move_id,controller,executor,portable_nonce)
    values(m.move_id,p_controller,p_executor,extensions.gen_random_bytes(12))
    on conflict(move_id) do update set controller=excluded.controller,executor=excluded.executor,
      updated_at=clock_timestamp() returning * into d;
  if d.meta_seeds is null or d.created_at<=clock_timestamp()-interval '110 minutes' then
    update atum_private.agent_home_cloud_dispatches set meta_seeds=jsonb_build_object(
      'checkpoint',atum_private.agent_home_cloud_meta_seed(p_executor),
      'drain',atum_private.agent_home_cloud_meta_seed(p_executor),
      'export',atum_private.agent_home_cloud_meta_seed(p_executor),
      'conversion',atum_private.agent_home_cloud_meta_seed(p_executor),
      'targetImport',atum_private.agent_home_cloud_meta_seed(p_executor),
      'receipt',atum_private.agent_home_cloud_meta_seed(p_executor),
      'readiness',atum_private.agent_home_cloud_meta_seed(p_executor),
      'features',atum_private.agent_home_cloud_meta_seed(p_executor)),updated_at=clock_timestamp()
      where move_id=d.move_id returning * into d;
  end if;
  if v_cursor>=d.cursor_sequence then
    return jsonb_build_object('cursor','c'||d.cursor_sequence::text,'pollAfterMs',5000,'observations','[]'::jsonb); end if;
  reach:=atum_private.agent_home_current_reachability(p);
  observation:=jsonb_build_object('direction',v_direction,'placement',atum_private.agent_home_placement_json(p),
    'clearConversationOverrides',coalesce(m.owner_conversation_override_count,0),
    'portableNonce',atum_private.b64u(d.portable_nonce),'meta',d.meta_seeds,
    'sourceReachability',reach->>'state')
    ||case when m.owner_forced_unreachable then jsonb_build_object('forcedUnreachable',jsonb_build_object(
      'intent',m.intent,'sourceUnreachable',true,'checkpointLossDisclosed',
      'changes_since_last_checkpoint_lost'=any(coalesce(m.owner_feature_losses,array[]::text[])),
      'acceptCheckpointLoss',coalesce(m.owner_accept_checkpoint_loss,false))) else '{}'::jsonb end;
  return jsonb_build_object('cursor','c'||d.cursor_sequence::text,'pollAfterMs',5000,
    'observations',jsonb_build_array(observation));
end $fn$;

create function atum.agent_home_archive_import_prepare(
  p_owner uuid,p_agent uuid,p_move uuid
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare p atum_private.agent_home_placements; m atum_private.agent_home_moves;
  c atum_private.agent_home_checkpoints; a atum_private.agent_home_checkpoint_archives;
  prior atum_private.agent_home_archive_pipeline_messages; payload jsonb; seed jsonb; v_hash text;
begin
  select * into prior from atum_private.agent_home_archive_pipeline_messages where move_id=p_move and kind='import';
  if found and prior.message ? 'meta' then return jsonb_build_object('message',prior.message); end if;
  select * into p from atum_private.agent_home_placements where owner_principal=p_owner and agent_principal=p_agent for update;
  select * into m from atum_private.agent_home_moves where move_id=p_move and home_id=p.home_id for update;
  select * into c from atum_private.agent_home_checkpoints where home_id=p.home_id and generation=p.selected_generation
    and state='committed' and upload_verified for share;
  select * into a from atum_private.agent_home_checkpoint_archives where checkpoint_id=c.checkpoint_id
    and state='ready' and manifest_sha256=c.manifest_sha256 for share;
  if not found or p.active_move_id is distinct from p_move or m.source_kind<>'mac' or m.target_kind<>'cloud'
    or m.status<>'ready_to_commit' or c.checkpoint_id is null or a.checkpoint_id is null then
    raise exception 'agent_home_archive_not_found' using errcode='PT404'; end if;
  payload:=jsonb_build_object('moveId',m.move_id,'lineage',jsonb_build_object(
    'ownerUserId',(select matrix_user from atum_private.human_matrix_users where principal=p_owner),
    'agentPrincipal',p_agent,'homeId',p.home_id,
    'source',atum_private.agent_home_location(m.source_kind,m.source_device_service_id),
    'homeEpoch',p.home_epoch,'placementRevision',p.placement_revision,'generation',p.selected_generation,
    'parentGeneration',c.parent_generation,'manifestSha256',c.manifest_sha256),
    'target',jsonb_build_object('kind','cloud'),'importAdapter','portable_home_import_v1',
    'portableArchiveSha256',a.archive_sha256,'portableManifestSha256',a.manifest_sha256,
    'outputSealing','cloud_home_store_controller_workload','credentialMaterialIncluded',false);
  seed:=atum_private.agent_home_response_signing_seed(p_owner,p_agent,gen_random_uuid());
  v_hash:=encode(extensions.digest(convert_to(payload::text,'utf8'),'sha256'),'hex');
  insert into atum_private.agent_home_archive_pipeline_messages(move_id,kind,effect_hash,message,result_meta)
    values(m.move_id,'import',v_hash,payload,seed)
    on conflict(move_id,kind) do update set updated_at=clock_timestamp() returning * into prior;
  return jsonb_build_object('payload',prior.message,'signing',prior.result_meta);
end $fn$;

create function atum.agent_home_archive_import_store(
  p_owner uuid,p_agent uuid,p_input jsonb,p_signature_valid boolean
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare prior atum_private.agent_home_archive_pipeline_messages; v_hash text;
begin
  if p_input is null or p_signature_valid is not true or p_input->'meta'->>'signer'<>'platform_controller'
    or not atum_private.json_uuid(p_input->'moveId') then raise exception 'agent_home_invalid' using errcode='22023'; end if;
  select * into prior from atum_private.agent_home_archive_pipeline_messages
    where move_id=(p_input->>'moveId')::uuid and kind='import' for update;
  v_hash:=encode(extensions.digest(convert_to((p_input-'meta')::text,'utf8'),'sha256'),'hex');
  if not found or prior.effect_hash<>v_hash then raise exception 'agent_home_idempotency_conflict' using errcode='PT409'; end if;
  if prior.message ? 'meta' then
    if prior.message<>p_input then raise exception 'agent_home_idempotency_conflict' using errcode='PT409'; end if;
    return prior.message;
  end if;
  update atum_private.agent_home_archive_pipeline_messages set message=p_input,updated_at=clock_timestamp()
    where move_id=prior.move_id and kind='import';
  return p_input;
end $fn$;

create function atum_private.agent_home_catalog_choice_available(
  p_owner uuid,p_agent uuid,p_device uuid,p_choice jsonb,p_now timestamptz default clock_timestamp()
) returns boolean language sql stable security definer set search_path=pg_catalog,pg_temp as $fn$
  select exists(
    select 1 from atum_private.agent_home_connection_catalogs c,
      jsonb_array_elements(c.connections) connection,
      jsonb_array_elements(connection->'models') model
    where c.owner_principal=p_owner and c.agent_principal=p_agent and c.device_service_id=p_device
      and (p_now='-infinity'::timestamptz or c.effective_fresh_until_platform>p_now)
      and connection->>'connectionRef'=p_choice->>'connectionRef'
      and connection->>'source'=p_choice->>'source' and connection->>'state'='available'
      and model->>'model'=p_choice->>'model'
      and model->'efforts' @> jsonb_build_array(p_choice->>'effort')
  )
$fn$;

create function atum_private.agent_home_cloud_choice_available(p_owner uuid,p_agent uuid,p_choice jsonb) returns boolean
language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $fn$
declare denial text;
begin
  if p_choice->>'destination'<>'cloud' or p_choice->>'source'<>'atum'
    or p_choice->>'connectionRef'<>'conn_atummanaged000001'
    or p_choice->>'effort' not in ('low','medium','high') then return false; end if;
  perform 1 from atum_private.matrix_model_catalog c
    join atum_private.cloud_dispatch_policy p on p.singleton and p.active
    where c.alias=p_choice->>'model' and c.active and c.efforts @> jsonb_build_array(p_choice->>'effort')
      and p.aliases @> jsonb_build_array(c.alias);
  if not found then return false; end if;
  denial:=atum_private.matrix_model_eligibility(p_owner,p_agent,p_choice->>'model',p_choice->>'model');
  return denial is null;
end $fn$;

create function atum_private.agent_home_feature_inventory(
  p_owner uuid,p_agent uuid,p_source_kind text,p_source_device uuid,p_target_kind text,p_target_device uuid
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare p atum_private.agent_home_placements; reach jsonb; losses text[]:=array[]::text[];
  v_checkpoint timestamptz; v_checkpoint_ms bigint; v_digest text; st atum_private.agent_home_feature_inventory_state;
  v_revision bigint; v_overrides integer:=0; report atum_private.agent_home_feature_reports;
begin
  select * into p from atum_private.agent_home_placements
    where owner_principal=p_owner and agent_principal=p_agent for share;
  if not found then raise exception 'agent_home_not_found' using errcode='PT404'; end if;
  reach:=atum_private.agent_home_current_reachability(p);
  select max(coalesce(committed_at,reserved_at)) into v_checkpoint
    from atum_private.agent_home_checkpoints where home_id=p.home_id and state in ('genesis','committed');
  v_checkpoint_ms:=case when v_checkpoint is null then null else floor(extract(epoch from v_checkpoint)*1000)::bigint end;
  select * into report from atum_private.agent_home_feature_reports r
    where r.owner_principal=p_owner and r.agent_principal=p_agent and r.home_id=p.home_id
      and r.home_epoch=p.home_epoch and r.location_kind=p_source_kind
      and r.location_device_service_id is not distinct from p_source_device;
  if found then
    losses:=losses||report.loss_codes;
    v_overrides:=report.conversation_override_count;
  end if;

  -- Browser profiles are intentionally outside portable checkpoints. A real admitted browser
  -- session is therefore an actual loss on cloud -> Mac; absent state produces no disclosure.
  if p_source_kind='cloud' and p_target_kind='mac' and exists(
      select 1 from atum_private.browser_import_admissions b
      where b.owner_principal=p_owner and b.agent_principal=p_agent and b.state in ('sealed','loading','delivered')
        and not exists(select 1 from atum_private.browser_erase_tombstones t
          where t.owner_principal=p_owner and t.agent_principal=p_agent)) then
    losses:=array_append(losses,'cloud_browser_session');
  end if;
  if p_source_kind='cloud' and p_target_kind='mac' and exists(
      select 1 from atum_private.google_connections g where g.owner=p_owner and g.state='ready') then
    losses:=array_append(losses,'google_protected_route');
  end if;
  if p_source_kind='cloud' and p_target_kind='mac' and exists(
      select 1 from atum.assistants a join atum_private.catalog_entitlements e
        on e.user_id=a.owner_user_id and e.assistant_id=a.id and e.kind='skill' and e.state='active'
      where a.owner_principal=p_owner and a.principal=p_agent and a.status='active') then
    losses:=array_append(losses,'protected_private_skill');
  end if;
  if p_source_kind='cloud' and p_target_kind='mac' and exists(
      select 1 from atum_private.agent_routines r
      where r.owner=p_owner and r.agent=p_agent and r.enabled) then
    losses:=array_append(losses,'routine_execution');
  end if;
  if p_source_kind='cloud' and p_target_kind='mac' and exists(
      select 1 from atum_private.drive_mappings d
      where d.principal=p_owner and d.state='active' and d.personal_space_id is not null) then
    losses:=array_append(losses,'drive_publication');
  end if;
  -- Credentials and machine-local data never cross into the cloud. These are concrete
  -- Mac -> cloud consequences, not a generic feature-warning list.
  if p_source_kind='mac' and p_target_kind='cloud' then
    losses:=losses||array['local_browser_sessions_unavailable','local_files_unavailable',
      'local_tools_unavailable','model_source_changes_to_atum'];
  end if;
  if p_source_kind='mac' and reach->>'state'<>'reachable' then
    losses:=array_append(losses,'changes_since_last_checkpoint_lost');
  end if;
  -- No platform room-model override store exists at this revision. A nonzero count can only
  -- arrive with the S2 controller integration that owns clearing those local legacy rows.
  if v_overrides>0 then losses:=array_append(losses,'conversation_overrides_cleared'); end if;
  select coalesce(array_agg(x order by x collate "C"),array[]::text[]) into losses
    from (select distinct unnest(losses) x) s;
  v_digest:=encode(extensions.digest(convert_to(jsonb_build_object('sourceKind',p_source_kind,
    'sourceDevice',p_source_device,'targetKind',p_target_kind,'targetDevice',p_target_device,
    'losses',to_jsonb(losses),'conversationOverrideCount',v_overrides,
    'checkpointAt',v_checkpoint_ms,'sourceReachability',reach)::text,'utf8'),'sha256'),'hex');
  select * into st from atum_private.agent_home_feature_inventory_state
    where owner_principal=p_owner and agent_principal=p_agent for update;
  if not found then
    insert into atum_private.agent_home_feature_inventory_state(owner_principal,agent_principal,revision,content_sha256)
      values(p_owner,p_agent,1,v_digest) returning revision into v_revision;
  elsif st.content_sha256<>v_digest then
    update atum_private.agent_home_feature_inventory_state set revision=revision+1,
      content_sha256=v_digest,updated_at=clock_timestamp()
      where owner_principal=p_owner and agent_principal=p_agent returning revision into v_revision;
  else v_revision:=st.revision; end if;
  return jsonb_build_object('featureInventoryRevision',v_revision,'featureLosses',to_jsonb(losses),
    'conversationOverrideCount',v_overrides,'sourceReachability',reach,
    'lastCheckpointAtPlatform',v_checkpoint_ms,'checkpointLoss',case
      when 'changes_since_last_checkpoint_lost'=any(losses) then jsonb_build_object('state','disclosed',
        'lossCode','changes_since_last_checkpoint_lost','lastCheckpointAtPlatform',v_checkpoint_ms)
      else jsonb_build_object('state','not_required') end);
end $fn$;

create function atum_private.agent_home_preflight_block(
  p_owner uuid,p_agent uuid,p atum_private.agent_home_placements,p_target_kind text,p_target_device uuid,
  p_choice jsonb,p_catalog_revision bigint,p_require_fresh boolean
) returns text language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $fn$
declare c atum_private.agent_home_connection_catalogs;
begin
  if p.location_kind=p_target_kind and p.location_device_service_id is not distinct from p_target_device then return 'not_eligible'; end if;
  if exists(select 1 from atum_private.agent_home_feature_reports r
      where r.owner_principal=p_owner and r.agent_principal=p_agent and r.home_id=p.home_id
        and r.home_epoch=p.home_epoch and r.location_kind=p.location_kind
        and r.location_device_service_id is not distinct from p.location_device_service_id
        and r.unknown_export_class) then return 'unknown_export_class'; end if;
  if p.location_kind='cloud' and not atum_private.agent_home_cloud_profile_ready(p_owner,p_agent) then
    return 'cloud_controller_version_unsupported';
  end if;
  if p.location_kind='mac' and not exists(
      select 1 from atum_private.agent_home_connection_catalogs source_catalog
      where source_catalog.owner_principal=p_owner and source_catalog.agent_principal=p_agent
        and source_catalog.device_service_id=p.location_device_service_id and source_catalog.home_id=p.home_id
        and source_catalog.home_epoch=p.home_epoch and source_catalog.active_move_id is null
    ) then return 'not_eligible'; end if;
  if p_target_kind='cloud' then
    if p_catalog_revision<>0 then return 'catalog_stale'; end if;
    if not atum_private.agent_home_cloud_profile_ready(p_owner,p_agent) then return 'cloud_controller_version_unsupported'; end if;
    if not atum_private.agent_home_cloud_choice_available(p_owner,p_agent,p_choice) then return 'connection_unavailable'; end if;
    return null;
  end if;
  perform 1 from atum_private.device_services d
    where d.device_service_id=p_target_device and d.owner_principal=p_owner and d.state='active'
      and exists(select 1 from atum.matrix_executors x where x.owner=p_owner and x.agent=p_agent
        and x.kind='local' and (x.host_device=d.matrix_device_id or x.device=d.matrix_device_id)
        and x.state in ('active','rotating') and x.expires_at>clock_timestamp());
  if not found then return 'target_unavailable'; end if;
  select * into c from atum_private.agent_home_connection_catalogs
    where owner_principal=p_owner and agent_principal=p_agent and device_service_id=p_target_device;
  if not found then return 'connection_unavailable'; end if;
  if c.home_id<>p.home_id or not (
      c.home_epoch=p.home_epoch and c.active_move_id is null
      or c.home_epoch=p.home_epoch+1 and c.active_move_id is not distinct from p.active_move_id and p.active_move_id is not null
    ) then return 'catalog_stale'; end if;
  if c.catalog_revision<>p_catalog_revision
    or p_require_fresh and c.effective_fresh_until_platform<=clock_timestamp() then return 'catalog_stale'; end if;
  if not atum_private.agent_home_catalog_choice_available(p_owner,p_agent,p_target_device,p_choice,
      case when p_require_fresh then clock_timestamp() else '-infinity'::timestamptz end) then
    return 'connection_unavailable';
  end if;
  return null;
end $fn$;

create function atum_private.agent_home_move_maintenance(p_owner uuid,p_agent uuid) returns void
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare p atum_private.agent_home_placements; m atum_private.agent_home_moves;
  c atum_private.agent_home_checkpoints; reach jsonb; v_reason text;
begin
  select * into p from atum_private.agent_home_placements
    where owner_principal=p_owner and agent_principal=p_agent for update;
  if not found or p.active_move_id is null then return; end if;
  select * into m from atum_private.agent_home_moves where move_id=p.active_move_id for update;
  if not found or m.status not in ('requested','draining','ready_to_commit') then return; end if;

  -- A manual move from an unreachable Mac can use only the exact disclosed,
  -- owner-accepted, already uploaded selected checkpoint. Automatic moves never
  -- gain this escape hatch.
  if m.owner_profile='atum.agent-home/2.4' and m.intent='manual' and m.source_kind='mac'
      and m.status='requested' then
    reach:=atum_private.agent_home_current_reachability(p);
    if reach->>'state'='offline' and coalesce(m.owner_accept_checkpoint_loss,false)
        and 'changes_since_last_checkpoint_lost'=any(coalesce(m.owner_feature_losses,array[]::text[])) then
      select checkpoint.* into c from atum_private.agent_home_checkpoints checkpoint
        join atum_private.agent_home_checkpoint_archives archive on archive.checkpoint_id=checkpoint.checkpoint_id
          and archive.state='ready' and archive.manifest_sha256=checkpoint.manifest_sha256
        where checkpoint.home_id=p.home_id and checkpoint.generation=p.selected_generation
          and checkpoint.state in ('genesis','committed') and checkpoint.upload_verified
        order by checkpoint.committed_at desc nulls last limit 1 for update of checkpoint;
      if found then
        update atum_private.agent_home_moves set status='ready_to_commit',drain_result='unreachable',
          drain_acked_at=clock_timestamp(),checkpoint_generation=p.selected_generation,
          owner_forced_unreachable=true where move_id=m.move_id;
        return;
      end if;
    end if;
  end if;

  if m.status='ready_to_commit'
      and coalesce(m.owner_ready_to_commit_at,m.drain_acked_at,m.requested_at)
        <=clock_timestamp()-interval '15 minutes' then
    v_reason:='target_unavailable';
  elsif m.intent='sleep_handoff' and m.requested_at<=clock_timestamp()-interval '15 minutes' then
    v_reason:='sleep_budget_elapsed';
  elsif m.owner_profile='atum.agent-home/2.4' and m.status='requested'
      and m.requested_at<=clock_timestamp()-interval '15 minutes'
      and atum_private.agent_home_current_reachability(p)->>'state'='offline' then
    v_reason:='source_unreachable';
  end if;
  if v_reason is null then return; end if;
  update atum_private.agent_home_moves set status='aborted',
    abort_reason=case when v_reason='sleep_budget_elapsed' then 'sleep_budget_elapsed'
      when v_reason='target_unavailable' then 'target_unavailable' else 'drain_failed' end,
    owner_failure_reason=v_reason,terminal_at=clock_timestamp() where move_id=m.move_id;
  update atum_private.agent_home_checkpoints set state='failed',failure_reason='move_aborted'
    where home_id=p.home_id and move_id=m.move_id and state='reserved';
  update atum_private.agent_home_placements set active_move_id=null,updated_at=clock_timestamp()
    where home_id=p.home_id;
end $fn$;

-- Placement is the execution authority for agents that have a home row. Keep
-- the pre-0302 policy machinery intact for legacy agents, but make the current
-- home the sole desired/acquirable/claimable destination once placement exists.
create function atum_private.agent_home_execution_destination(p_owner uuid,p_agent uuid) returns text
language sql stable security definer set search_path=pg_catalog,pg_temp as $fn$
  select case when p.location_kind='cloud' then 'cloud'
    else 'mac:'||p.location_device_service_id::text end
  from atum_private.agent_home_placements p
  where p.owner_principal=p_owner and p.agent_principal=p_agent and p.state='active'
    and not exists(select 1 from atum_private.agent_home_tombstones t where t.home_id=p.home_id)
$fn$;

create function atum_private.agent_home_executor_matches(
  p_owner uuid,p_agent uuid,p_executor uuid
) returns boolean language sql stable security definer set search_path=pg_catalog,pg_temp as $fn$
  select coalesce((select case p.location_kind
    when 'cloud' then x.kind='cloud' and exists(select 1 from atum_private.cloud_enrollments e
      where e.owner=p_owner and e.agent=p_agent and e.executor=x.id and e.kind='cloud'
        and e.state not in ('revoking','revoked'))
    else x.kind='local' and exists(select 1 from atum_private.device_services d
      where d.device_service_id=p.location_device_service_id and d.owner_principal=p_owner and d.state='active'
        and d.matrix_device_id in (x.device,x.host_device)) end
    from atum_private.agent_home_placements p join atum.matrix_executors x
      on x.id=p_executor and x.owner=p_owner and x.agent=p_agent
    where p.owner_principal=p_owner and p.agent_principal=p_agent and p.state='active'
      and x.state in ('active','rotating') and x.expires_at>clock_timestamp()),false)
$fn$;

alter function atum_private.matrix_execution_desired(uuid,uuid)
  rename to matrix_execution_desired_pre_0302;
create function atum_private.matrix_execution_desired(p_owner uuid,p_agent uuid)
returns table(destination text,executor uuid)
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare home_destination text;
begin
  home_destination:=atum_private.agent_home_execution_destination(p_owner,p_agent);
  if home_destination is null then
    return query select d.destination,d.executor
      from atum_private.matrix_execution_desired_pre_0302(p_owner,p_agent) d;
    return;
  end if;
  return query select home_destination,x.id from atum.matrix_executors x
    where x.owner=p_owner and x.agent=p_agent and atum_private.agent_home_executor_matches(p_owner,p_agent,x.id)
    order by x.updated_at desc,x.id limit 1;
end $fn$;

alter function atum_private.matrix_execution_policy_lease_gate(uuid,uuid,uuid,jsonb,jsonb)
  rename to matrix_execution_policy_lease_gate_pre_0302;
create function atum_private.matrix_execution_policy_lease_gate(
  p_owner uuid,p_agent uuid,p_executor uuid,p_input jsonb,p_readiness jsonb
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare home_destination text; destination text; l atum_private.matrix_executor_leases;
begin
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
end $fn$;

alter function atum_private.matrix_execution_policy_invocation_guard(uuid,jsonb,boolean)
  rename to matrix_execution_policy_invocation_guard_pre_0302;
create function atum_private.matrix_execution_policy_invocation_guard(
  p_owner uuid,p_input jsonb,p_cloud boolean
) returns void language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare ex uuid; v_agent uuid; home_destination text; destination text; op text:=p_input->>'operation';
begin
  if op not in ('claim','dispatch') or coalesce(p_input->>'executorId','')
      !~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$' then
    return;
  end if;
  ex:=(p_input->>'executorId')::uuid;
  select x.agent into v_agent from atum.matrix_executors x where x.id=ex and x.owner=p_owner;
  if v_agent is null then return; end if;
  home_destination:=atum_private.agent_home_execution_destination(p_owner,v_agent);
  if home_destination is null then
    perform atum_private.matrix_execution_policy_invocation_guard_pre_0302(p_owner,p_input,p_cloud);
    return;
  end if;
  perform pg_advisory_xact_lock_shared(hashtextextended('atum.answering:'||v_agent::text,0));
  destination:=atum_private.matrix_execution_destination(p_owner,v_agent,ex);
  if not atum_private.agent_home_executor_matches(p_owner,v_agent,ex) then
    raise exception 'matrix_denied' using detail='not_preferred';
  end if;
end $fn$;

create or replace function atum_private.matrix_answering_fenced(p_agent uuid) returns boolean
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
begin
  if p_agent is null then return false; end if;
  perform pg_advisory_xact_lock_shared(hashtextextended('atum.answering:'||p_agent::text,0));
  return exists(select 1 from atum.matrix_agents m where m.principal=p_agent and m.answering_mode='cloud'
    and not exists(select 1 from atum_private.matrix_execution_policies policy
      where policy.agent=m.principal and policy.owner=m.owner)
    and not exists(select 1 from atum_private.agent_home_placements home
      where home.agent_principal=m.principal and home.owner_principal=m.owner and home.state='active'));
end $fn$;

alter function atum.matrix_executor_lease(uuid,jsonb) set schema atum_private;
alter function atum_private.matrix_executor_lease(uuid,jsonb) rename to matrix_executor_lease_pre_0302;
create function atum.matrix_executor_lease(p_owner uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare ex uuid; v_agent uuid; gated jsonb; r jsonb; home_destination text;
begin
  if p_input is not null and jsonb_typeof(p_input)='object'
      and coalesce(p_input->>'executorId','') ~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$' then
    ex:=(p_input->>'executorId')::uuid;
    select x.agent into v_agent from atum.matrix_executors x where x.id=ex and x.owner=p_owner;
    if v_agent is not null then
      home_destination:=atum_private.agent_home_execution_destination(p_owner,v_agent);
      if home_destination is not null then
        perform pg_advisory_xact_lock_shared(hashtextextended('atum.answering:'||v_agent::text,0));
        if p_input->>'operation'='release' and not exists(select 1 from atum_private.matrix_executor_leases l
            where l.owner=p_owner and l.agent=v_agent and l.executor=ex) then
          return jsonb_build_object('held',false);
        end if;
        if p_input->>'operation'='acquire' and not (p_input ? 'protocol') then
          return jsonb_build_object('held',false,'reason','upgrade_required');
        end if;
        if p_input->>'operation'='acquire' and p_input->'protocol'='2'::jsonb
            and (not (p_input ? 'leaseToken') or coalesce(p_input->>'leaseToken','') ~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$')
            and not exists(select 1 from jsonb_object_keys(p_input) k
              where k not in ('operation','executorId','protocol','leaseToken')) then
          gated:=atum_private.matrix_execution_policy_lease_gate(p_owner,v_agent,ex,p_input,null);
          if gated is not null then return gated; end if;
        end if;
      end if;
    end if;
  end if;
  r:=atum_private.matrix_executor_lease_pre_0302(p_owner,p_input);
  if r->>'held'='true' and home_destination is not null then
    r:=r||jsonb_build_object('selection',jsonb_build_object('generation',
      coalesce((select generation from atum_private.cloud_lease_generations where agent=v_agent),1),
      'reason','owner_home','yield',false));
  end if;
  return r;
end $fn$;

alter function atum.cloud_controller_lease(uuid,jsonb) set schema atum_private;
alter function atum_private.cloud_controller_lease(uuid,jsonb) rename to cloud_controller_lease_pre_0302;
create function atum.cloud_controller_lease(p_controller uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare e atum_private.cloud_enrollments; ex uuid; gated jsonb; home_destination text;
begin
  if p_input is not null and jsonb_typeof(p_input)='object'
      and coalesce(p_input->>'executorId','') ~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$' then
    ex:=(p_input->>'executorId')::uuid;
    select * into e from atum_private.cloud_enrollments
      where executor=ex and controller=p_controller and kind='cloud';
    if found then
      home_destination:=atum_private.agent_home_execution_destination(e.owner,e.agent);
      if home_destination is not null then
        perform pg_advisory_xact_lock_shared(hashtextextended('atum.answering:'||e.agent::text,0));
        if p_input->>'operation'='release' and not exists(select 1 from atum_private.matrix_executor_leases l
            where l.owner=e.owner and l.agent=e.agent and l.executor=e.executor) then
          return jsonb_build_object('held',false);
        end if;
        if p_input->>'operation'='acquire' and p_input->'protocol'='3'::jsonb
            and jsonb_typeof(p_input->'readiness')='object'
            and (not (p_input ? 'leaseToken') or coalesce(p_input->>'leaseToken','') ~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$')
            and not exists(select 1 from jsonb_object_keys(p_input) k
              where k not in ('operation','executorId','protocol','readiness','leaseToken')) then
          gated:=atum_private.matrix_execution_policy_lease_gate(e.owner,e.agent,e.executor,p_input,p_input->'readiness');
          if gated is not null then return gated; end if;
        end if;
      end if;
    end if;
  end if;
  return atum_private.cloud_controller_lease_pre_0302(p_controller,p_input);
end $fn$;

create function atum.agent_home_owner_snapshot(p_owner uuid,p_agent uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare p atum_private.agent_home_placements; owner_user text; devices jsonb; reach jsonb; capability jsonb;
begin
  perform atum_private.agent_home_move_maintenance(p_owner,p_agent);
  p:=atum_private.agent_home_ensure(p_owner,p_agent);
  select * into p from atum_private.agent_home_placements where home_id=p.home_id for share;
  if p.state<>'active' or exists(select 1 from atum_private.agent_home_tombstones where home_id=p.home_id) then
    raise exception 'agent_home_tombstoned' using errcode='42501'; end if;
  select matrix_user into owner_user from atum_private.human_matrix_users where principal=p_owner;
  select coalesce(jsonb_agg(jsonb_build_object('deviceServiceId',d.device_service_id,'displayName',d.display_name,
      'eligibility',case when c.device_service_id is null then 'unavailable' else 'ready' end,
      'reason',case when c.device_service_id is null then 'catalog_unavailable' else null end)
      - case when c.device_service_id is null then 'never' else 'reason' end order by d.display_name,d.device_service_id),'[]'::jsonb)
    into devices from atum_private.device_services d
    left join atum_private.agent_home_connection_catalogs c on c.owner_principal=p_owner
      and c.agent_principal=p_agent and c.device_service_id=d.device_service_id
      and c.home_id=p.home_id and c.effective_fresh_until_platform>clock_timestamp()
      and (p.active_move_id is null and c.home_epoch=p.home_epoch and c.active_move_id is null
        or p.active_move_id is not null and exists(select 1 from atum_private.agent_home_moves m
          where m.move_id=p.active_move_id and m.target_kind='mac' and m.target_device_service_id=d.device_service_id
            and c.home_epoch=p.home_epoch+1 and c.active_move_id=m.move_id)
        or p.active_move_id is not null and not exists(select 1 from atum_private.agent_home_moves m
          where m.move_id=p.active_move_id and m.target_kind='mac' and m.target_device_service_id=d.device_service_id)
          and c.home_epoch=p.home_epoch and c.active_move_id is null)
      and jsonb_array_length(c.connections)>0
      and exists(select 1 from atum.matrix_executors x where x.owner=p_owner and x.agent=p_agent
        and x.kind='local' and (x.host_device=d.matrix_device_id or x.device=d.matrix_device_id)
        and x.state in ('active','rotating') and x.expires_at>clock_timestamp())
    where d.owner_principal=p_owner and d.state='active';
  reach:=atum_private.agent_home_current_reachability(p);
  capability:=case when p.location_kind='cloud' and not atum_private.agent_home_cloud_profile_ready(p_owner,p_agent)
      or p.location_kind='mac' and not exists(select 1 from atum_private.agent_home_connection_catalogs c
        where c.owner_principal=p_owner and c.agent_principal=p_agent
          and c.device_service_id=p.location_device_service_id and c.home_id=p.home_id
          and c.home_epoch=p.home_epoch and c.active_move_id is null
          and c.effective_fresh_until_platform>clock_timestamp())
    then jsonb_build_object('state','unavailable','reason','platform_not_ready')
    else jsonb_build_object('state','available','profile','atum.agent-home/2.4') end;
  return jsonb_build_object('_platformSequence',atum_private.agent_home_platform_sequence_next(p_owner,p_agent),
    'profile','atum.agent-home/2.4','ownerUserId',owner_user,'agentPrincipal',p_agent,
    'placement',jsonb_build_object('ownerUserId',owner_user,'agentPrincipal',p_agent,'homeId',p.home_id,
      'location',atum_private.agent_home_location(p.location_kind,p.location_device_service_id),
      'homeEpoch',p.home_epoch,'activeMove',case when p.active_move_id is null then null else
        (select jsonb_build_object('moveId',m.move_id,'status',m.status,'source',
          atum_private.agent_home_location(m.source_kind,m.source_device_service_id),'target',
          atum_private.agent_home_location(m.target_kind,m.target_device_service_id))
          from atum_private.agent_home_moves m where m.move_id=p.active_move_id) end),
    'currentHomeReachability',reach,'eligibleDevices',devices,'moveCapability',capability,
    'observedAtPlatform',floor(extract(epoch from clock_timestamp())*1000)::bigint);
end $fn$;

create function atum.agent_home_owner_preflight(p_owner uuid,p_agent uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare p atum_private.agent_home_placements; prior atum_private.agent_home_owner_preflights;
  v_hash text; v_key uuid; v_request uuid; v_target_kind text; v_target_device uuid; v_choice jsonb;
  v_catalog bigint; v_block text; inventory jsonb; common jsonb; v_result jsonb; v_id uuid; v_revision bigint;
  owner_user text; v_now timestamptz:=clock_timestamp(); v_expiry timestamptz:=v_now+interval '5 minutes';
begin
  if p_input is null or not atum_private.json_keys_exact(p_input,array['meta','idempotencyKey','agentPrincipal','target',
      'chosenModel','catalogRevision','expectedHomeEpoch','expectedActiveMoveId'])
    or not atum_private.json_uuid(p_input->'idempotencyKey') or p_input->>'agentPrincipal'<>p_agent::text
    or not atum_private.json_uuid(p_input->'meta'->'requestId') then raise exception 'agent_home_invalid' using errcode='22023'; end if;
  v_key:=(p_input->>'idempotencyKey')::uuid; v_request:=(p_input->'meta'->>'requestId')::uuid;
  v_hash:=atum_private.agent_home_owner_effect_hash(p_input);
  select * into prior from atum_private.agent_home_owner_preflights
    where owner_principal=p_owner and agent_principal=p_agent and idempotency_key=v_key;
  if found then
    if prior.request_hash<>v_hash then raise exception 'agent_home_idempotency_conflict' using errcode='PT409'; end if;
    return prior.result||jsonb_build_object('_platformSequence',atum_private.agent_home_platform_sequence_next(p_owner,p_agent));
  end if;
  perform atum_private.agent_home_move_maintenance(p_owner,p_agent);
  select * into p from atum_private.agent_home_placements where owner_principal=p_owner and agent_principal=p_agent for update;
  if not found then p:=atum_private.agent_home_ensure(p_owner,p_agent); end if;
  v_target_kind:=p_input->'target'->>'kind';
  if v_target_kind='mac' then v_target_device:=(p_input->'target'->>'deviceServiceId')::uuid; end if;
  v_choice:=p_input->'chosenModel'; v_catalog:=(p_input->>'catalogRevision')::bigint;
  inventory:=atum_private.agent_home_feature_inventory(p_owner,p_agent,p.location_kind,p.location_device_service_id,
    v_target_kind,v_target_device);
  v_block:=case
    when p.home_epoch<>(p_input->>'expectedHomeEpoch')::bigint
      or p.active_move_id is distinct from nullif(p_input->>'expectedActiveMoveId','')::uuid then 'not_eligible'
    else atum_private.agent_home_preflight_block(p_owner,p_agent,p,v_target_kind,v_target_device,v_choice,v_catalog,true) end;
  select matrix_user into owner_user from atum_private.human_matrix_users where principal=p_owner;
  insert into atum_private.agent_home_owner_preflights(owner_principal,agent_principal,idempotency_key,request_id,
      request_hash,result,outcome,expires_at)
    values(p_owner,p_agent,v_key,v_request,v_hash,'{}'::jsonb,case when v_block is null then 'ready' else 'blocked' end,v_expiry)
    returning preflight_id,preflight_revision into v_id,v_revision;
  common:=jsonb_build_object('requestId',v_request,'preflightId',v_id,'preflightRevision',v_revision,
    'ownerUserId',owner_user,'agentPrincipal',p_agent,
    'source',atum_private.agent_home_location(p.location_kind,p.location_device_service_id),'target',p_input->'target',
    'chosenModel',v_choice,'catalogRevision',v_catalog,'expectedHomeEpoch',(p_input->>'expectedHomeEpoch')::bigint,
    'expectedActiveMoveId',nullif(p_input->>'expectedActiveMoveId','')::uuid,
    'featureInventoryRevision',(inventory->>'featureInventoryRevision')::bigint,
    'evaluatedAtPlatform',floor(extract(epoch from v_now)*1000)::bigint,
    'expiresAtPlatform',floor(extract(epoch from v_expiry)*1000)::bigint,
    'sourceReachability',inventory->'sourceReachability','lastCheckpointAtPlatform',inventory->'lastCheckpointAtPlatform',
    'checkpointLoss',inventory->'checkpointLoss','conversationOverrideCount',(inventory->>'conversationOverrideCount')::integer,
    'featureLosses',inventory->'featureLosses');
  v_result:=jsonb_build_object('common',common,'outcome',case when v_block is null then 'ready' else 'blocked' end,
    'reason',v_block);
  update atum_private.agent_home_owner_preflights set result=v_result where preflight_id=v_id;
  return v_result||jsonb_build_object('_platformSequence',atum_private.agent_home_platform_sequence_next(p_owner,p_agent));
end $fn$;

create function atum_private.agent_home_owner_progress_json(
  p_owner uuid,p_agent uuid,m atum_private.agent_home_moves
) returns jsonb language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $fn$
declare owner_user text; p atum_private.agent_home_placements; ready boolean:=false; state text; reason text;
  base_status text; authoritative jsonb; old_resumed boolean; failure text; updated timestamptz;
begin
  select matrix_user into owner_user from atum_private.human_matrix_users where principal=p_owner;
  select * into p from atum_private.agent_home_placements where home_id=m.home_id;
  if m.status in ('requested','draining') then state:='finishing_current_work'; base_status:=m.status;
    authoritative:=atum_private.agent_home_location(m.source_kind,m.source_device_service_id);
  elsif m.status='ready_to_commit' then state:='moving'; base_status:='ready_to_commit';
    authoritative:=atum_private.agent_home_location(m.source_kind,m.source_device_service_id);
  elsif m.status='committed' then
    if m.target_kind='cloud' then
      ready:=atum_private.agent_home_cloud_profile_ready(p_owner,p_agent)
        and exists(select 1 from atum_private.agent_home_current_executor(p_owner,p_agent) e
          where e.executor is not null and e.location_kind='cloud' and e.lease_expires>clock_timestamp());
    else
      select exists(select 1 from atum_private.agent_home_readiness r where r.home_id=m.home_id
        and r.home_epoch=m.committed_home_epoch and r.location_kind=m.target_kind
        and r.location_device_service_id is not distinct from m.target_device_service_id
        and r.reachable and r.home_accessible and r.runtime_usable and r.matrix_intake_working) into ready;
    end if;
    state:=case when ready then 'ready' else 'waiting_for_destination' end; base_status:='committed';
    authoritative:=atum_private.agent_home_location(m.target_kind,m.target_device_service_id);
    reason:=case when ready then null else 'destination_not_serving' end;
  else
    state:='failed'; base_status:=m.status;
    failure:=case when m.status='superseded' then 'superseded'
      else coalesce(m.owner_failure_reason,m.abort_reason,'placement_conflict') end;
    reason:=failure; old_resumed:=m.status<>'committed';
    authoritative:=case when old_resumed then atum_private.agent_home_location(m.source_kind,m.source_device_service_id)
      else atum_private.agent_home_location(m.target_kind,m.target_device_service_id) end;
  end if;
  updated:=coalesce(m.committed_at,m.terminal_at,m.drain_acked_at,m.requested_at);
  return jsonb_build_object('profile','atum.agent-home/2.4','ownerUserId',owner_user,'agentPrincipal',p_agent,
    'moveId',m.move_id,'sequence',m.owner_progress_sequence,
    'source',atum_private.agent_home_location(m.source_kind,m.source_device_service_id),
    'target',atum_private.agent_home_location(m.target_kind,m.target_device_service_id),
    'updatedAtPlatform',floor(extract(epoch from updated)*1000)::bigint,'state',state,'baseMoveStatus',base_status,
    'reason',reason) || case
      when state in ('finishing_current_work','moving','waiting_for_destination') then
        jsonb_build_object('authoritativeHome',authoritative)
      when state='ready' then jsonb_build_object('authoritativeHome',authoritative,
        'servingSigner',case when m.target_kind='cloud' then 'cloud_workload' else 'mac_executor' end,
        'modelApplication',case when m.target_kind='cloud' then 'applied' else 'pending_next_turn' end,
        'conversationOverridesCleared',m.owner_conversation_overrides_cleared)
      else jsonb_build_object('currentAuthoritativeHome',authoritative,'oldHomeResumed',old_resumed) end;
end $fn$;

-- matrix_model_destination_state is the one agent-wide choice revision. Keep
-- every already-bound current-home reference on that same revision when the
-- legacy 0249 writer (or daily-cap writer) advances it, and mirror legacy
-- destination content without inventing a new connection reference.
create function atum_private.agent_home_model_ref_sync() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
begin
  update atum_private.agent_home_model_connection_refs
    set choice_revision=new.revision,updated_at=clock_timestamp()
    where owner_principal=new.owner and agent_principal=new.agent;
  update atum_private.agent_home_model_connection_refs r
    set choice=r.choice||jsonb_build_object('destination','cloud','source','atum',
      'model',c.model,'effort',c.effort),choice_revision=new.revision,updated_at=clock_timestamp()
    from atum_private.matrix_model_choices c
    where r.owner_principal=new.owner and r.agent_principal=new.agent and r.destination='cloud'
      and c.owner=new.owner and c.agent=new.agent;
  update atum_private.agent_home_model_connection_refs r
    set choice=r.choice||jsonb_build_object('destination',c.destination,'source',c.source,
      'model',c.model,'effort',c.effort),choice_revision=new.revision,updated_at=clock_timestamp()
    from atum_private.matrix_model_destination_choices c
    where r.owner_principal=new.owner and r.agent_principal=new.agent and r.destination=c.destination
      and c.owner=new.owner and c.agent=new.agent;
  return new;
end $fn$;
create trigger agent_home_model_ref_sync after insert or update of revision
  on atum_private.matrix_model_destination_state for each row
  execute function atum_private.agent_home_model_ref_sync();

create function atum_private.agent_home_owner_request_replay(
  p_owner uuid,p_agent uuid,p_operation text,p_key uuid,p_hash text
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare r atum_private.agent_home_owner_requests;
begin
  select * into r from atum_private.agent_home_owner_requests where owner_principal=p_owner
    and agent_principal=p_agent and operation=p_operation and idempotency_key=p_key;
  if not found then return null; end if;
  if r.request_hash<>p_hash then return jsonb_build_object('_conflict',true); end if;
  return r.result;
end $fn$;

create function atum.agent_home_owner_move_request(p_owner uuid,p_agent uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare p atum_private.agent_home_placements; m atum_private.agent_home_moves; active atum_private.agent_home_moves;
  pf atum_private.agent_home_owner_preflights; v_key uuid; v_move uuid; v_request uuid; v_hash text; replay jsonb;
  accepted jsonb; common jsonb; inventory jsonb; v_block text; result jsonb; v_target_kind text; v_target_device uuid;
  v_reason text; v_losses text[]; current_active uuid;
begin
  if p_input is null or not atum_private.json_uuid(p_input->'idempotencyKey')
    or not atum_private.json_uuid(p_input->'moveId') or not atum_private.json_uuid(p_input->'meta'->'requestId')
    or p_input->>'agentPrincipal'<>p_agent::text then raise exception 'agent_home_invalid' using errcode='22023'; end if;
  v_key:=(p_input->>'idempotencyKey')::uuid; v_move:=(p_input->>'moveId')::uuid;
  v_request:=(p_input->'meta'->>'requestId')::uuid;
  v_hash:=atum_private.agent_home_owner_effect_hash(p_input);
  replay:=atum_private.agent_home_owner_request_replay(p_owner,p_agent,'request',v_key,v_hash);
  if replay is not null then
    if replay ? '_conflict' then
      return atum_private.agent_home_owner_refusal(p_owner,p_agent,'request',v_request,v_move,'idempotency_conflict');
    end if;
    return replay||jsonb_build_object('_platformSequence',atum_private.agent_home_platform_sequence_next(p_owner,p_agent));
  end if;
  select * into p from atum_private.agent_home_placements where owner_principal=p_owner and agent_principal=p_agent for update;
  if not found then p:=atum_private.agent_home_ensure(p_owner,p_agent); end if;
  current_active:=p.active_move_id;
  if p.home_epoch<>(p_input->>'expectedHomeEpoch')::bigint then v_reason:='stale';
  elsif p.active_move_id is distinct from nullif(p_input->>'expectedActiveMoveId','')::uuid then
    v_reason:=case when nullif(p_input->>'expectedActiveMoveId','') is null and p.active_move_id is not null
      then 'another_move_in_progress' else 'stale' end;
  end if;
  if v_reason is null and exists(select 1 from atum_private.agent_home_moves existing
      where existing.move_id=v_move or existing.home_id=p.home_id and existing.idempotency_key=v_key) then
    v_reason:='idempotency_conflict';
  end if;
  if v_reason is not null then
    result:=atum_private.agent_home_owner_refusal(p_owner,p_agent,'request',v_request,v_move,v_reason)-'_platformSequence';
  else
    accepted:=p_input->'acceptedPreflight';
    select * into pf from atum_private.agent_home_owner_preflights where preflight_id=(accepted->>'preflightId')::uuid
      and owner_principal=p_owner and agent_principal=p_agent for share;
    if not found or pf.outcome<>'ready' then v_reason:='preflight_required';
    elsif clock_timestamp()>=pf.expires_at or (accepted->>'expiresAtPlatform')::bigint<=floor(extract(epoch from clock_timestamp())*1000) then
      v_reason:='preflight_expired';
    else
      common:=pf.result->'common'; v_target_kind:=p_input->'target'->>'kind';
      if v_target_kind='mac' then v_target_device:=(p_input->'target'->>'deviceServiceId')::uuid; end if;
      if common->'target'<>p_input->'target' or common->'chosenModel'<>accepted->'chosenModel'
        or (common->>'preflightRevision')::bigint<>(accepted->>'preflightRevision')::bigint
        or (common->>'expiresAtPlatform')::bigint<>(accepted->>'expiresAtPlatform')::bigint
        or (common->>'featureInventoryRevision')::bigint<>(accepted->>'featureInventoryRevision')::bigint
        or (common->>'catalogRevision')::bigint<>(accepted->>'catalogRevision')::bigint
        or common->'featureLosses'<>accepted->'featureLosses'
        or common->'checkpointLoss'<>accepted->'checkpointLoss'
        or common->'lastCheckpointAtPlatform' is distinct from accepted->'lastCheckpointAtPlatform'
        or common->'conversationOverrideCount'<>accepted->'conversationOverrideCount' then v_reason:='preflight_required';
      else
        inventory:=atum_private.agent_home_feature_inventory(p_owner,p_agent,p.location_kind,p.location_device_service_id,
          v_target_kind,v_target_device);
        v_block:=atum_private.agent_home_preflight_block(p_owner,p_agent,p,v_target_kind,v_target_device,
          accepted->'chosenModel',(accepted->>'catalogRevision')::bigint,true);
        if v_block='catalog_stale' then v_reason:='catalog_stale';
        elsif v_block='cloud_controller_version_unsupported' then v_reason:=v_block;
        elsif v_block in ('target_unavailable','connection_unavailable','unknown_export_class') then v_reason:='not_eligible';
        elsif v_block is not null then v_reason:='not_eligible';
        elsif (inventory->>'featureInventoryRevision')::bigint<>(accepted->>'featureInventoryRevision')::bigint
          or inventory->'featureLosses'<>accepted->'featureLosses'
          or inventory->'checkpointLoss'<>accepted->'checkpointLoss'
          or inventory->'lastCheckpointAtPlatform' is distinct from accepted->'lastCheckpointAtPlatform'
          or inventory->'conversationOverrideCount'<>accepted->'conversationOverrideCount' then v_reason:='feature_losses_changed';
        elsif accepted->'featureLosses' @> '["changes_since_last_checkpoint_lost"]'::jsonb
          and coalesce((p_input->>'acceptCheckpointLoss')::boolean,false) is not true then v_reason:='preflight_required';
        end if;
      end if;
    end if;
    if v_reason is not null then
      result:=atum_private.agent_home_owner_refusal(p_owner,p_agent,'request',v_request,v_move,v_reason)-'_platformSequence';
    else
      if current_active is not null then
        select * into active from atum_private.agent_home_moves where move_id=current_active for update;
        if active.status not in ('requested','draining') then
          result:=atum_private.agent_home_owner_refusal(p_owner,p_agent,'request',v_request,v_move,'another_move_in_progress')-'_platformSequence';
        else
          update atum_private.agent_home_moves set status='superseded',superseded_by=v_move,
            owner_failure_reason='superseded',terminal_at=clock_timestamp(),owner_progress_sequence=owner_progress_sequence+1
            where move_id=active.move_id;
        end if;
      end if;
      if result is null then
        v_target_kind:=p_input->'target'->>'kind';
        if v_target_kind='mac' then v_target_device:=(p_input->'target'->>'deviceServiceId')::uuid; end if;
        select array_agg(value order by value collate "C") into v_losses from jsonb_array_elements_text(accepted->'featureLosses');
        insert into atum_private.agent_home_moves(move_id,home_id,owner_principal,agent_principal,idempotency_key,intent,status,
          source_kind,source_device_service_id,target_kind,target_device_service_id,expected_home_epoch,expected_placement_revision,
          owner_profile,owner_preflight_id,owner_chosen_model,owner_catalog_revision,owner_feature_inventory_revision,
          owner_feature_losses,owner_accept_checkpoint_loss,owner_conversation_override_count,
          owner_conversation_overrides_cleared)
        values(v_move,p.home_id,p_owner,p_agent,v_key,'manual','requested',p.location_kind,p.location_device_service_id,
          v_target_kind,v_target_device,p.home_epoch,p.placement_revision,'atum.agent-home/2.4',pf.preflight_id,
          accepted->'chosenModel',(accepted->>'catalogRevision')::bigint,(accepted->>'featureInventoryRevision')::bigint,
          coalesce(v_losses,array[]::text[]),(p_input->>'acceptCheckpointLoss')::boolean,
          (accepted->>'conversationOverrideCount')::integer,
          (accepted->>'conversationOverrideCount')::integer=0) returning * into m;
        update atum_private.agent_home_placements set active_move_id=v_move,updated_at=clock_timestamp()
          where home_id=p.home_id;
        result:=jsonb_build_object('_kind','progress')||atum_private.agent_home_owner_progress_json(p_owner,p_agent,m);
      end if;
    end if;
  end if;
  insert into atum_private.agent_home_owner_requests(owner_principal,agent_principal,operation,idempotency_key,request_hash,result)
    values(p_owner,p_agent,'request',v_key,v_hash,result);
  return result||jsonb_build_object('_platformSequence',atum_private.agent_home_platform_sequence_next(p_owner,p_agent));
end $fn$;

create function atum.agent_home_owner_move_cancel(p_owner uuid,p_agent uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare p atum_private.agent_home_placements; m atum_private.agent_home_moves; v_key uuid; v_move uuid;
  v_request uuid; v_hash text; replay jsonb; result jsonb; v_reason text;
begin
  if p_input is null or not atum_private.json_uuid(p_input->'idempotencyKey')
    or not atum_private.json_uuid(p_input->'moveId') or not atum_private.json_uuid(p_input->'meta'->'requestId')
    or p_input->>'agentPrincipal'<>p_agent::text then raise exception 'agent_home_invalid' using errcode='22023'; end if;
  v_key:=(p_input->>'idempotencyKey')::uuid; v_move:=(p_input->>'moveId')::uuid;
  v_request:=(p_input->'meta'->>'requestId')::uuid;
  v_hash:=atum_private.agent_home_owner_effect_hash(p_input);
  replay:=atum_private.agent_home_owner_request_replay(p_owner,p_agent,'cancel',v_key,v_hash);
  if replay is not null then
    if replay ? '_conflict' then return atum_private.agent_home_owner_refusal(p_owner,p_agent,'cancel',v_request,v_move,'idempotency_conflict'); end if;
    return replay||jsonb_build_object('_platformSequence',atum_private.agent_home_platform_sequence_next(p_owner,p_agent));
  end if;
  select * into p from atum_private.agent_home_placements where owner_principal=p_owner and agent_principal=p_agent for update;
  select * into m from atum_private.agent_home_moves where move_id=v_move and home_id=p.home_id for update;
  if found and m.status='committed' then v_reason:='committed_epoch_preserved';
  elsif not found or p.home_epoch<>(p_input->>'expectedHomeEpoch')::bigint
    or p.active_move_id is distinct from (p_input->>'expectedActiveMoveId')::uuid then v_reason:='stale';
  elsif m.status not in ('requested','draining','ready_to_commit') then v_reason:='stale'; end if;
  if v_reason is not null then
    result:=atum_private.agent_home_owner_refusal(p_owner,p_agent,'cancel',v_request,v_move,v_reason)-'_platformSequence';
  else
    update atum_private.agent_home_moves set status='aborted',abort_reason='owner_cancelled',
      owner_failure_reason='owner_cancelled',terminal_at=clock_timestamp(),owner_progress_sequence=owner_progress_sequence+1
      where move_id=v_move returning * into m;
    update atum_private.agent_home_checkpoints set state='failed',failure_reason='move_aborted'
      where home_id=p.home_id and move_id=v_move and state='reserved';
    update atum_private.agent_home_placements set active_move_id=null,updated_at=clock_timestamp() where home_id=p.home_id;
    result:=jsonb_build_object('_kind','progress')||atum_private.agent_home_owner_progress_json(p_owner,p_agent,m);
  end if;
  insert into atum_private.agent_home_owner_requests(owner_principal,agent_principal,operation,idempotency_key,request_hash,result)
    values(p_owner,p_agent,'cancel',v_key,v_hash,result);
  return result||jsonb_build_object('_platformSequence',atum_private.agent_home_platform_sequence_next(p_owner,p_agent));
end $fn$;

create function atum.agent_home_owner_move_progress(p_owner uuid,p_agent uuid,p_move uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare m atum_private.agent_home_moves;
begin
  perform atum_private.agent_home_move_maintenance(p_owner,p_agent);
  select * into m from atum_private.agent_home_moves where owner_principal=p_owner and agent_principal=p_agent and move_id=p_move;
  if not found or m.owner_profile is null then raise exception 'agent_home_move_not_found' using errcode='PT404'; end if;
  return atum_private.agent_home_owner_progress_json(p_owner,p_agent,m);
end $fn$;

create function atum.agent_home_catalog_ingest(
  p_owner uuid,p_agent uuid,p_input jsonb,p_signature_valid boolean
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare p atum_private.agent_home_placements; c atum_private.agent_home_connection_catalogs;
  prior atum_private.agent_home_catalog_requests; d atum_private.device_services;
  v_key uuid; v_publish uuid; v_device uuid; v_hash text; v_previous bigint; v_revision bigint;
  v_client bigint; v_changed boolean; v_now timestamptz:=clock_timestamp(); v_generated timestamptz;
  v_fresh timestamptz; v_reason text; result jsonb; v_allowed_epoch bigint; v_active uuid; v_is_target boolean:=false;
begin
  if p_input is null or not atum_private.json_uuid(p_input->'idempotencyKey')
    or not atum_private.json_uuid(p_input->'publishId') or not atum_private.json_uuid(p_input->'deviceServiceId')
    or p_input->>'agentPrincipal'<>p_agent::text or p_signature_valid is not true then
    raise exception 'agent_home_invalid' using errcode='22023'; end if;
  v_key:=(p_input->>'idempotencyKey')::uuid; v_publish:=(p_input->>'publishId')::uuid;
  v_device:=(p_input->>'deviceServiceId')::uuid; v_client:=(p_input->>'clientCatalogRevision')::bigint;
  v_hash:=atum_private.agent_home_owner_effect_hash(p_input);
  select * into prior from atum_private.agent_home_catalog_requests where owner_principal=p_owner
    and agent_principal=p_agent and idempotency_key=v_key;
  if found then
    if prior.request_hash=v_hash then
      result:=(prior.result||jsonb_build_object('outcome','replay','contentChanged',false,
        'previousCatalogRevision',prior.result->'catalogRevision'));
    else
      select * into c from atum_private.agent_home_connection_catalogs where owner_principal=p_owner
        and agent_principal=p_agent and device_service_id=v_device;
      result:=jsonb_build_object('publishId',v_publish,'deviceServiceId',v_device,
        'previousCatalogRevision',coalesce(c.catalog_revision,1),'catalogRevision',coalesce(c.catalog_revision,1),
        'contentSha256',p_input->>'contentSha256','contentChanged',false,
        'receivedAtPlatform',floor(extract(epoch from coalesce(c.received_at_platform,v_now))*1000)::bigint,
        'effectiveGeneratedAtPlatform',floor(extract(epoch from coalesce(c.effective_generated_at_platform,v_now))*1000)::bigint,
        'effectiveFreshUntilPlatform',floor(extract(epoch from coalesce(c.effective_fresh_until_platform,v_now))*1000)::bigint,
        'outcome','refused','reason','idempotency_conflict');
    end if;
    return result||jsonb_build_object('_platformSequence',atum_private.agent_home_platform_sequence_next(p_owner,p_agent));
  end if;
  select * into prior from atum_private.agent_home_catalog_requests where owner_principal=p_owner
    and agent_principal=p_agent and publish_id=v_publish;
  if found then
    select * into c from atum_private.agent_home_connection_catalogs where owner_principal=p_owner
      and agent_principal=p_agent and device_service_id=v_device;
    result:=jsonb_build_object('publishId',v_publish,'deviceServiceId',v_device,
      'previousCatalogRevision',coalesce(c.catalog_revision,1),'catalogRevision',coalesce(c.catalog_revision,1),
      'contentSha256',p_input->>'contentSha256','contentChanged',false,
      'receivedAtPlatform',floor(extract(epoch from coalesce(c.received_at_platform,v_now))*1000)::bigint,
      'effectiveGeneratedAtPlatform',floor(extract(epoch from coalesce(c.effective_generated_at_platform,v_now))*1000)::bigint,
      'effectiveFreshUntilPlatform',floor(extract(epoch from coalesce(c.effective_fresh_until_platform,v_now))*1000)::bigint,
      'outcome','refused','reason','idempotency_conflict');
    return result||jsonb_build_object('_platformSequence',atum_private.agent_home_platform_sequence_next(p_owner,p_agent));
  end if;
  select * into p from atum_private.agent_home_placements where owner_principal=p_owner and agent_principal=p_agent for update;
  if not atum_private.agent_home_owned(p_owner,p_agent) or not found then
    raise exception 'agent_home_denied' using errcode='42501'; end if;
  select * into d from atum_private.device_services where device_service_id=v_device and owner_principal=p_owner and state='active';
  select * into c from atum_private.agent_home_connection_catalogs where owner_principal=p_owner
    and agent_principal=p_agent and device_service_id=v_device for update;
  v_previous:=coalesce(c.catalog_revision,1);
  if d.device_service_id is null or p.home_id::text<>p_input->>'homeId'
    or p_input->>'ownerUserId' is distinct from
      (select matrix_user from atum_private.human_matrix_users where principal=p_owner)
    or not exists(select 1 from atum.matrix_executors x
      where x.owner=p_owner and x.agent=p_agent and x.kind='local'
        and (x.host_device=d.matrix_device_id or x.device=d.matrix_device_id)
        and x.state in ('active','rotating') and x.expires_at>v_now) then v_reason:='stale_home';
  else
    v_active:=nullif(p_input->>'activeMoveId','')::uuid;
    v_allowed_epoch:=p.home_epoch;
    select exists(select 1 from atum_private.agent_home_moves m
      where m.move_id=p.active_move_id and m.home_id=p.home_id and m.target_kind='mac'
        and m.target_device_service_id=v_device and m.status in ('requested','draining','ready_to_commit')) into v_is_target;
    if v_is_target then v_allowed_epoch:=p.home_epoch+1; end if;
    if (p_input->>'homeEpoch')::bigint<>v_allowed_epoch then v_reason:='stale_home';
    elsif v_active is distinct from (case when v_is_target then p.active_move_id else null end) then
      v_reason:='active_move_changed';
    elsif c.device_service_id is not null and (v_client<c.client_catalog_revision
      or (v_client=c.client_catalog_revision and c.content_sha256<>p_input->>'contentSha256')) then
      v_reason:='stale_catalog_revision';
    end if;
  end if;
  v_changed:=v_reason is null and (c.device_service_id is null or c.content_sha256<>p_input->>'contentSha256');
  v_revision:=v_previous+case when v_changed then 1 else 0 end;
  v_generated:=greatest(v_now-interval '300 seconds',least(v_now+interval '300 seconds',
    to_timestamp((p_input->>'generatedAtPlatformEstimate')::numeric/1000.0)));
  v_fresh:=greatest(v_now,least(v_now+interval '300 seconds',to_timestamp((p_input->>'freshUntilPlatform')::numeric/1000.0)));
  if v_reason is null then
    insert into atum_private.agent_home_connection_catalogs(owner_principal,agent_principal,device_service_id,
      home_id,home_epoch,active_move_id,client_catalog_revision,catalog_revision,content_sha256,connections,
      received_at_platform,effective_generated_at_platform,effective_fresh_until_platform)
    values(p_owner,p_agent,v_device,p.home_id,(p_input->>'homeEpoch')::bigint,v_active,v_client,v_revision,
      p_input->>'contentSha256',p_input->'connections',v_now,v_generated,v_fresh)
    on conflict(owner_principal,agent_principal,device_service_id) do update set
      home_id=excluded.home_id,home_epoch=excluded.home_epoch,active_move_id=excluded.active_move_id,
      client_catalog_revision=greatest(atum_private.agent_home_connection_catalogs.client_catalog_revision,excluded.client_catalog_revision),
      catalog_revision=excluded.catalog_revision,content_sha256=excluded.content_sha256,connections=excluded.connections,
      received_at_platform=excluded.received_at_platform,effective_generated_at_platform=excluded.effective_generated_at_platform,
      effective_fresh_until_platform=excluded.effective_fresh_until_platform,updated_at=clock_timestamp();
  end if;
  result:=jsonb_build_object('publishId',v_publish,'deviceServiceId',v_device,'previousCatalogRevision',v_previous,
    'catalogRevision',case when v_reason is null then v_revision else v_previous end,
    'contentSha256',p_input->>'contentSha256','contentChanged',case when v_reason is null then v_changed else false end,
    'receivedAtPlatform',floor(extract(epoch from v_now)*1000)::bigint,
    'effectiveGeneratedAtPlatform',floor(extract(epoch from v_generated)*1000)::bigint,
    'effectiveFreshUntilPlatform',floor(extract(epoch from v_fresh)*1000)::bigint,
    'outcome',case when v_reason is null then 'accepted' else 'refused' end,'reason',v_reason);
  insert into atum_private.agent_home_catalog_requests(owner_principal,agent_principal,idempotency_key,publish_id,request_hash,result)
    values(p_owner,p_agent,v_key,v_publish,v_hash,result);
  return result||jsonb_build_object('_platformSequence',atum_private.agent_home_platform_sequence_next(p_owner,p_agent));
end $fn$;

create function atum.agent_home_catalog_read(p_owner uuid,p_agent uuid,p_device uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare p atum_private.agent_home_placements; c atum_private.agent_home_connection_catalogs; owner_user text;
  v_now timestamptz:=clock_timestamp(); v_freshness text; v_reason text; v_connections jsonb;
begin
  select * into p from atum_private.agent_home_placements where owner_principal=p_owner and agent_principal=p_agent;
  if not found then raise exception 'agent_home_not_found' using errcode='PT404'; end if;
  perform 1 from atum_private.device_services where device_service_id=p_device and owner_principal=p_owner;
  if not found then raise exception 'agent_home_not_found' using errcode='PT404'; end if;
  select matrix_user into owner_user from atum_private.human_matrix_users where principal=p_owner;
  select * into c from atum_private.agent_home_connection_catalogs where owner_principal=p_owner
    and agent_principal=p_agent and device_service_id=p_device;
  if not found then v_freshness:='unavailable'; v_reason:='catalog_not_published'; v_connections:='[]'::jsonb;
  elsif c.effective_fresh_until_platform<=v_now or c.home_id<>p.home_id or not (
      c.home_epoch=p.home_epoch and c.active_move_id is null
      or c.home_epoch=p.home_epoch+1 and c.active_move_id is not distinct from p.active_move_id and p.active_move_id is not null
    ) then
    v_freshness:='stale'; v_connections:=c.connections;
  elsif jsonb_array_length(c.connections)=0 then v_freshness:='unavailable'; v_reason:='catalog_unreachable'; v_connections:='[]'::jsonb;
  else v_freshness:='fresh'; v_connections:=c.connections; end if;
  return jsonb_build_object('profile','atum.agent-home/2.4','ownerUserId',owner_user,'agentPrincipal',p_agent,
    'deviceServiceId',p_device,'homeId',p.home_id,'homeEpoch',coalesce(c.home_epoch,p.home_epoch),
    'catalogRevision',coalesce(c.catalog_revision,1),
    'receivedAtPlatform',floor(extract(epoch from coalesce(c.received_at_platform,v_now))*1000)::bigint,
    'freshUntilPlatform',floor(extract(epoch from coalesce(c.effective_fresh_until_platform,v_now))*1000)::bigint,
    'freshness',v_freshness,'connections',v_connections)||case when v_reason is null then '{}'::jsonb
      else jsonb_build_object('reason',v_reason) end;
end $fn$;

create function atum_private.agent_home_choice_revision(p_owner uuid,p_agent uuid) returns bigint
language sql stable security definer set search_path=pg_catalog,pg_temp as $fn$
  select coalesce((select revision from atum_private.matrix_model_destination_state
    where owner=p_owner and agent=p_agent),0)
$fn$;

create function atum_private.agent_home_apply_choice(p_owner uuid,p_agent uuid,p_choice jsonb) returns bigint
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare mp atum_private.matrix_model_policy; candidate atum_private.matrix_model_catalog; v_revision bigint;
  v_dest text:=p_choice->>'destination'; v_source text:=p_choice->>'source';
begin
  select * into mp from atum_private.matrix_model_policy where singleton and active for share;
  if v_dest='cloud' then
    select * into candidate from atum_private.matrix_model_catalog where alias=p_choice->>'model' and active for share;
    insert into atum_private.matrix_model_choices(owner,agent,revision,model,effort,policy_digest)
      values(p_owner,p_agent,1,candidate.alias,p_choice->>'effort',mp.policy_digest)
    on conflict(owner,agent) do update set revision=atum_private.matrix_model_choices.revision+1,
      model=excluded.model,effort=excluded.effort,policy_digest=excluded.policy_digest,updated_at=clock_timestamp();
  else
    insert into atum_private.matrix_model_destination_choices(owner,agent,destination,source,model,effort,policy_digest)
      values(p_owner,p_agent,v_dest,v_source,p_choice->>'model',p_choice->>'effort',mp.policy_digest)
    on conflict(owner,agent,destination) do update set source=excluded.source,model=excluded.model,
      effort=excluded.effort,policy_digest=excluded.policy_digest,updated_at=clock_timestamp();
    insert into atum_private.matrix_model_destination_state(owner,agent,revision) values(p_owner,p_agent,1)
      on conflict(owner,agent) do update set revision=atum_private.matrix_model_destination_state.revision+1,
        updated_at=clock_timestamp();
  end if;
  v_revision:=atum_private.agent_home_choice_revision(p_owner,p_agent);
  insert into atum_private.agent_home_model_connection_refs(owner_principal,agent_principal,destination,
      connection_ref,choice,choice_revision)
    values(p_owner,p_agent,v_dest,p_choice->>'connectionRef',p_choice,v_revision)
  on conflict(owner_principal,agent_principal,destination) do update set connection_ref=excluded.connection_ref,
    choice=excluded.choice,choice_revision=excluded.choice_revision,updated_at=clock_timestamp();
  return v_revision;
end $fn$;

create function atum.agent_home_owner_model_choice_write(p_owner uuid,p_agent uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare p atum_private.agent_home_placements; v_key uuid; v_request uuid; v_hash text; replay jsonb;
  result jsonb; v_reason text; v_revision bigint; v_choice jsonb; v_destination text;
begin
  if p_input is null or not atum_private.json_uuid(p_input->'idempotencyKey')
    or not atum_private.json_uuid(p_input->'meta'->'requestId') or p_input->>'agentPrincipal'<>p_agent::text then
    raise exception 'agent_home_invalid' using errcode='22023'; end if;
  v_key:=(p_input->>'idempotencyKey')::uuid; v_request:=(p_input->'meta'->>'requestId')::uuid;
  v_hash:=atum_private.agent_home_owner_effect_hash(p_input);
  replay:=atum_private.agent_home_owner_request_replay(p_owner,p_agent,'model_choice',v_key,v_hash);
  if replay is not null then
    if replay ? '_conflict' then v_reason:='idempotency_conflict';
    else return (replay||jsonb_build_object('outcome','replay',
      '_platformSequence',atum_private.agent_home_platform_sequence_next(p_owner,p_agent))); end if;
  end if;
  select * into p from atum_private.agent_home_placements where owner_principal=p_owner and agent_principal=p_agent for update;
  if not atum_private.agent_home_owned(p_owner,p_agent) or not found then
    raise exception 'agent_home_denied' using errcode='42501'; end if;
  v_revision:=atum_private.agent_home_choice_revision(p_owner,p_agent); v_choice:=p_input->'choice';
  v_destination:=case when p.location_kind='cloud' then 'cloud' else 'mac:'||p.location_device_service_id::text end;
  if v_reason is null and (p.home_id::text<>p_input->>'expectedHomeId'
      or p.home_epoch<>(p_input->>'expectedHomeEpoch')::bigint) then v_reason:='stale_home'; end if;
  if v_reason is null and p.active_move_id is distinct from nullif(p_input->>'expectedActiveMoveId','')::uuid then
    v_reason:='active_move_changed'; end if;
  if v_reason is null and (p_input->'currentHome'<>atum_private.agent_home_location(p.location_kind,p.location_device_service_id)
      or v_choice->>'destination'<>v_destination) then v_reason:='destination_not_current'; end if;
  if v_reason is null and v_revision<>(p_input->>'expectedChoiceRevision')::bigint then v_reason:='stale_choice_revision'; end if;
  if v_reason is null and p.location_kind='cloud' and not atum_private.agent_home_cloud_choice_available(p_owner,p_agent,v_choice) then
    v_reason:='model_unavailable'; end if;
  if v_reason is null and p.location_kind='mac' then
    if not exists(select 1 from atum_private.agent_home_connection_catalogs c
        where c.owner_principal=p_owner and c.agent_principal=p_agent and c.device_service_id=p.location_device_service_id
          and c.home_id=p.home_id and c.home_epoch=p.home_epoch
          and (c.active_move_id is null or c.active_move_id is not distinct from p.active_move_id)
          and c.effective_fresh_until_platform>clock_timestamp()) then v_reason:='catalog_stale';
    elsif not atum_private.agent_home_catalog_choice_available(p_owner,p_agent,p.location_device_service_id,v_choice) then
      v_reason:='connection_unavailable'; end if;
  end if;
  if v_reason is null then
    v_revision:=atum_private.agent_home_apply_choice(p_owner,p_agent,v_choice);
    result:=jsonb_build_object('_kind','receipt','requestId',v_request,'idempotencyKey',v_key,
      'choiceRevision',v_revision,'choice',v_choice,'outcome','applied','applicationBoundary','next_turn_boundary');
  else
    result:=jsonb_build_object('_kind','model_refusal','requestId',v_request,'idempotencyKey',v_key,
      'outcome','refused','reason',v_reason,'currentHome',atum_private.agent_home_location(p.location_kind,p.location_device_service_id),
      'currentHomeEpoch',p.home_epoch,'currentActiveMoveId',p.active_move_id,'currentChoiceRevision',v_revision);
  end if;
  if not coalesce(replay ? '_conflict',false) then
    insert into atum_private.agent_home_owner_requests(owner_principal,agent_principal,operation,idempotency_key,request_hash,result)
      values(p_owner,p_agent,'model_choice',v_key,v_hash,result);
  end if;
  return result||jsonb_build_object('_platformSequence',atum_private.agent_home_platform_sequence_next(p_owner,p_agent));
end $fn$;

-- 0280's body assumed every readiness signer had a Mac device key. Cloud
-- readiness is signed by the current controller workload key and reuses the
-- same lease/home fence with controller-key replay state.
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
    or p.location_kind='mac' and not exists(select 1 from atum_private.agent_home_mac_executor_keys k
      where k.device_service_id=p.location_device_service_id and k.status='active' and k.key_id=p_input->>'signerKeyId')
    or p.location_kind='cloud' and not exists(select 1 from atum_private.cloud_controller_signing_keys k
      where k.state='active' and k.key_id=p_input->>'signerKeyId') then
    return jsonb_build_object('outcome','refused','reason','stale_authority');
  end if;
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
      last_ready_at_platform=case when excluded.reachable then excluded.received_at_platform
        else agent_home_readiness.last_ready_at_platform end,
      reachable=excluded.reachable,power_state=excluded.power_state,home_accessible=excluded.home_accessible,
      runtime_usable=excluded.runtime_usable,matrix_intake_working=excluded.matrix_intake_working;
  return jsonb_build_object('ownerUserId',(select matrix_user from atum_private.human_matrix_users where principal=p_owner),
    'agentPrincipal',p_agent,'homeId',p.home_id,'homeEpoch',p.home_epoch,
    'receivedAtPlatform',floor(extract(epoch from v_now)*1000),'lastReadyAtPlatform',
      case when v_ready then floor(extract(epoch from v_now)*1000) else null end,
    'reachable',v_ready,'powerState',v_power,'basis','authenticated_agent_service_readiness');
end $fn$;

-- Keep progress monotonic when existing participant RPCs move the base state.
create function atum_private.agent_home_owner_progress_bump() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
begin
  if old.owner_profile='atum.agent-home/2.4' and old.status<>'ready_to_commit'
    and new.status='ready_to_commit' and new.owner_ready_to_commit_at is null then
    new.owner_ready_to_commit_at:=clock_timestamp();
  end if;
  if old.owner_profile='atum.agent-home/2.4' and new.owner_progress_sequence=old.owner_progress_sequence
    and (new.status,new.drain_result,new.committed_home_epoch,new.owner_failure_reason) is distinct from
        (old.status,old.drain_result,old.committed_home_epoch,old.owner_failure_reason) then
    new.owner_progress_sequence:=old.owner_progress_sequence+1;
  end if;
  return new;
end $fn$;
create trigger agent_home_owner_progress_bump before update on atum_private.agent_home_moves
  for each row execute function atum_private.agent_home_owner_progress_bump();

create function atum_private.agent_home_owner_readiness_progress_bump() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
begin
  if (new.reachable and new.home_accessible and new.runtime_usable and new.matrix_intake_working) is distinct from
      (old.reachable and old.home_accessible and old.runtime_usable and old.matrix_intake_working) then
    update atum_private.agent_home_moves m set owner_progress_sequence=owner_progress_sequence+1
      where m.home_id=new.home_id and m.owner_profile='atum.agent-home/2.4' and m.status='committed'
        and m.committed_home_epoch=new.home_epoch and m.target_kind=new.location_kind
        and m.target_device_service_id is not distinct from new.location_device_service_id;
  end if;
  return new;
end $fn$;
create trigger agent_home_owner_readiness_progress_bump after insert or update on atum_private.agent_home_readiness
  for each row execute function atum_private.agent_home_owner_readiness_progress_bump();

-- 0284's commit wrapper is preserved for exact rollback. The 2.4 body below keeps its
-- publication gate and result, admits cloud targets, recomputes the accepted preflight at
-- commit, and atomically installs the staged destination choice.
alter function atum.agent_home_move_commit(uuid,uuid,jsonb) set schema atum_private;
alter function atum_private.agent_home_move_commit(uuid,uuid,jsonb) rename to agent_home_move_commit_pre_0302;

create function atum.agent_home_move_commit(p_owner uuid,p_agent uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare p atum_private.agent_home_placements; m atum_private.agent_home_moves; cp atum_private.agent_home_checkpoints;
  v_move uuid; v_key uuid; v_epoch bigint; v_revision bigint; v_failures jsonb; inventory jsonb; v_block text;
begin
  if p_input is null or not atum_private.json_keys_exact(p_input,
      array['moveId','idempotencyKey','expectedHomeEpoch','expectedPlacementRevision'])
    or not atum_private.json_uuid(p_input->'moveId') or not atum_private.json_uuid(p_input->'idempotencyKey')
    or atum_private.json_int(p_input->'expectedHomeEpoch',1,9007199254740991) is null
    or atum_private.json_int(p_input->'expectedPlacementRevision',1,9007199254740991) is null then
    raise exception 'agent_home_invalid' using errcode='22023'; end if;
  v_move:=(p_input->>'moveId')::uuid; v_key:=(p_input->>'idempotencyKey')::uuid;
  v_epoch:=(p_input->>'expectedHomeEpoch')::bigint; v_revision:=(p_input->>'expectedPlacementRevision')::bigint;
  select * into p from atum_private.agent_home_placements where owner_principal=p_owner and agent_principal=p_agent for update;
  select * into m from atum_private.agent_home_moves where move_id=v_move and home_id=p.home_id for update;
  if not found or m.idempotency_key<>v_key then raise exception 'agent_home_move_not_found' using errcode='PT409'; end if;
  if m.status='committed' then
    return jsonb_build_object('outcome','already_committed','homeEpoch',m.committed_home_epoch,
      'placementRevision',m.committed_placement_revision,'committedAtPlatform',floor(extract(epoch from m.committed_at)*1000));
  end if;
  if exists(select 1 from atum_private.agent_home_publication_outbox publication where publication.home_id=p.home_id
      and publication.home_epoch=p.home_epoch and publication.state in ('queued','admitted','sending')) then
    raise exception 'agent_home_publication_in_flight' using errcode='PT409'; end if;
  if p.state<>'active' or p.active_move_id is distinct from v_move or m.status<>'ready_to_commit'
    or p.home_epoch<>v_epoch or p.placement_revision<>v_revision or m.expected_home_epoch<>v_epoch
    or m.expected_placement_revision>v_revision then raise exception 'agent_home_stale_cas' using errcode='PT409'; end if;
  if m.owner_profile='atum.agent-home/2.4' then
    inventory:=atum_private.agent_home_feature_inventory(p_owner,p_agent,m.source_kind,m.source_device_service_id,
      m.target_kind,m.target_device_service_id);
    v_block:=atum_private.agent_home_preflight_block(p_owner,p_agent,p,m.target_kind,m.target_device_service_id,
      m.owner_chosen_model,m.owner_catalog_revision,false);
    if v_block is not null
      or array(select jsonb_array_elements_text(inventory->'featureLosses')) is distinct from m.owner_feature_losses
      or (inventory->>'conversationOverrideCount')::integer<>m.owner_conversation_override_count then
      update atum_private.agent_home_moves set status='aborted',abort_reason='target_unavailable',
        owner_failure_reason=case when v_block is null then 'preflight_stale' else 'target_unavailable' end,
        terminal_at=clock_timestamp() where move_id=m.move_id;
      update atum_private.agent_home_placements set active_move_id=null,updated_at=clock_timestamp() where home_id=p.home_id;
      return jsonb_build_object('outcome','refused','reason',case when v_block is null then 'feature_losses_changed' else v_block end);
    end if;
    if (m.source_kind='cloud' or m.target_kind='cloud') and (
        not exists(select 1 from atum_private.agent_home_archive_pipeline_messages x
          where x.move_id=m.move_id and x.kind='import')
        or not exists(select 1 from atum_private.agent_home_archive_pipeline_messages x
          where x.move_id=m.move_id and x.kind='import_receipt'
            and x.message->>'outcome' in ('imported','replay') and x.message->'reason'='null'::jsonb)
        or m.source_kind='cloud' and not exists(select 1 from atum_private.agent_home_archive_pipeline_messages x
          where x.move_id=m.move_id and x.kind='export')
        or m.source_kind='cloud' and not exists(select 1 from atum_private.agent_home_archive_pipeline_messages x
          where x.move_id=m.move_id and x.kind='conversion')) then
      return jsonb_build_object('outcome','refused','reason','archive_import_required');
    end if;
    if not m.owner_conversation_overrides_cleared then
      return jsonb_build_object('outcome','refused','reason','conversation_overrides_not_cleared');
    end if;
  end if;
  select * into cp from atum_private.agent_home_checkpoints where home_id=p.home_id
    and generation=m.checkpoint_generation and state='committed' and upload_verified for share;
  if not found or cp.generation<>p.selected_generation then raise exception 'agent_home_checkpoint_required' using errcode='PT409'; end if;
  if m.target_kind='mac' then
    perform 1 from atum_private.device_services where device_service_id=m.target_device_service_id
      and owner_principal=p_owner and state='active' for share;
  else
    perform 1 from atum_private.cloud_enrollments e join atum.matrix_executors x on x.id=e.executor
      where e.owner=p_owner and e.agent=p_agent and e.kind='cloud' and e.state='active' and e.trust='trusted'
        and x.state='active' and x.expires_at>clock_timestamp() for share of e,x;
  end if;
  if not found then raise exception 'agent_home_target_unavailable' using errcode='PT409'; end if;
  select coalesce(jsonb_agg(jsonb_build_object('outboxId',publication.outbox_id,'state',publication.state,
      'reason',publication.refusal_reason) order by publication.created_at,publication.outbox_id),'[]'::jsonb)
    into v_failures from atum_private.agent_home_publication_outbox publication
    where publication.home_id=p.home_id and publication.home_epoch=m.expected_home_epoch
      and publication.state in ('refused','uncertain','partial')
      and (publication.source_move_id=v_move or publication.updated_at>=m.requested_at);
  update atum_private.agent_home_checkpoints set state='failed',failure_reason='stale_epoch'
    where home_id=p.home_id and state='reserved';
  update atum_private.agent_home_placements set location_kind=m.target_kind,
    location_device_service_id=m.target_device_service_id,home_epoch=home_epoch+1,
    placement_revision=placement_revision+1,active_move_id=null,epoch_committed_at=clock_timestamp(),updated_at=clock_timestamp()
    where home_id=p.home_id returning * into p;
  delete from atum_private.matrix_executor_leases l where l.agent=p_agent
    and not atum_private.agent_home_executor_matches(p_owner,p_agent,l.executor);
  update atum.matrix_agents set answering_mode=case when m.target_kind='cloud' then 'cloud' else 'local' end,
    answering_mode_changed_at=clock_timestamp() where owner=p_owner and principal=p_agent;
  update atum_private.agent_home_moves set status='committed',committed_home_epoch=p.home_epoch,
    committed_placement_revision=p.placement_revision,committed_at=clock_timestamp(),terminal_at=clock_timestamp()
    where move_id=m.move_id returning * into m;
  update atum_private.agent_home_publication_outbox set state='refused',refusal_reason='stale_authority',updated_at=clock_timestamp()
    where home_id=p.home_id and state in ('queued','admitted');
  if m.owner_chosen_model is not null then perform atum_private.agent_home_apply_choice(p_owner,p_agent,m.owner_chosen_model); end if;
  return jsonb_build_object('outcome','committed','homeEpoch',p.home_epoch,'placementRevision',p.placement_revision,
    'selectedGeneration',p.selected_generation,'rollbackFloorGeneration',p.rollback_floor_generation,
    'committedAtPlatform',floor(extract(epoch from m.committed_at)*1000),'placement',atum_private.agent_home_placement_json(p),
    'publicationFailures',v_failures);
end $fn$;

create function atum.agent_home_cloud_move_commit(p_owner uuid,p_agent uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare m atum_private.agent_home_moves; r jsonb; payload jsonb; seed jsonb;
begin
  if p_input is null or not atum_private.json_keys_exact(p_input,
      array['moveId','idempotencyKey','expectedHomeEpoch','expectedPlacementRevision'])
    or not atum_private.json_uuid(p_input->'moveId') or not atum_private.json_uuid(p_input->'idempotencyKey') then
    raise exception 'agent_home_invalid' using errcode='22023'; end if;
  select * into m from atum_private.agent_home_moves
    where owner_principal=p_owner and agent_principal=p_agent and move_id=(p_input->>'moveId')::uuid for update;
  if not found or m.source_kind<>'cloud' and m.target_kind<>'cloud' then
    raise exception 'agent_home_move_not_found' using errcode='PT409'; end if;
  if m.owner_controller_commit_result is not null then
    if m.idempotency_key<>(p_input->>'idempotencyKey')::uuid then
      raise exception 'agent_home_idempotency_conflict' using errcode='PT409'; end if;
    return jsonb_build_object('payload',m.owner_controller_commit_result,
      'signing',m.owner_controller_commit_meta,'replay',true);
  end if;
  r:=atum.agent_home_move_commit(p_owner,p_agent,p_input);
  if r->>'outcome' not in ('committed','already_committed') then return jsonb_build_object('refusal',r); end if;
  payload:=jsonb_build_object('moveId',m.move_id,'idempotencyKey',m.idempotency_key,
    'source',atum_private.agent_home_location(m.source_kind,m.source_device_service_id),
    'target',atum_private.agent_home_location(m.target_kind,m.target_device_service_id),
    'expectedHomeEpoch',m.expected_home_epoch,'nextHomeEpoch',(r->>'homeEpoch')::bigint,
    'expectedPlacementRevision',(p_input->>'expectedPlacementRevision')::bigint,
    'nextPlacementRevision',(r->>'placementRevision')::bigint,'selectedGeneration',(r->>'selectedGeneration')::bigint,
    'rollbackFloorGeneration',(r->>'rollbackFloorGeneration')::bigint,'outcome',r->>'outcome',
    'committedAtPlatform',(r->>'committedAtPlatform')::bigint);
  seed:=atum_private.agent_home_response_signing_seed(p_owner,p_agent,gen_random_uuid());
  update atum_private.agent_home_moves set owner_controller_commit_result=payload,
    owner_controller_commit_meta=seed where move_id=m.move_id;
  return jsonb_build_object('payload',payload,'signing',seed,'replay',false);
end $fn$;

revoke all on function
  atum.agent_home_owner_snapshot(uuid,uuid),
  atum.agent_home_owner_preflight(uuid,uuid,jsonb),
  atum.agent_home_owner_move_request(uuid,uuid,jsonb),
  atum.agent_home_owner_move_cancel(uuid,uuid,jsonb),
  atum.agent_home_owner_move_progress(uuid,uuid,uuid),
  atum.agent_home_catalog_ingest(uuid,uuid,jsonb,boolean),
  atum.agent_home_catalog_read(uuid,uuid,uuid),
  atum.agent_home_owner_model_choice_write(uuid,uuid,jsonb),
  atum.agent_home_cloud_participant_context(uuid,text,uuid),
  atum.agent_home_cloud_context(uuid,text,uuid,text),
  atum.agent_home_feature_report(uuid,uuid,jsonb,boolean),
  atum.agent_home_cloud_checkpoint_commit(uuid,uuid,uuid,jsonb,jsonb,boolean),
  atum.agent_home_cloud_export_admit(uuid,uuid,jsonb,boolean),
  atum.agent_home_archive_conversion_admit(uuid,uuid,jsonb,boolean),
  atum.agent_home_archive_import_stage(uuid,uuid,jsonb,boolean),
  atum.agent_home_archive_import_read(uuid,uuid,uuid),
  atum.agent_home_archive_import_receipt_admit(uuid,uuid,jsonb,boolean,uuid),
  atum.agent_home_archive_import_receipt_read(uuid,uuid,uuid),
  atum.agent_home_cloud_archive_upload_begin(uuid,uuid,uuid,bigint,bigint),
  atum.agent_home_cloud_archive_upload_check(uuid,uuid,uuid,bigint,uuid,bigint),
  atum.agent_home_cloud_archive_upload_complete(uuid,uuid,uuid,bigint,uuid,bigint,text),
  atum.agent_home_cloud_archive_read(uuid,uuid,uuid,bigint),
  atum.agent_home_cloud_key_binding(uuid,uuid,uuid),
  atum.agent_home_cloud_move_feed(uuid,text,uuid,text),
  atum.agent_home_archive_import_prepare(uuid,uuid,uuid),
  atum.agent_home_archive_import_store(uuid,uuid,jsonb,boolean),
  atum.agent_home_move_commit(uuid,uuid,jsonb),
  atum.agent_home_cloud_move_commit(uuid,uuid,jsonb),
  atum.matrix_executor_lease(uuid,jsonb),
  atum.cloud_controller_lease(uuid,jsonb)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function
  atum.agent_home_owner_snapshot(uuid,uuid),
  atum.agent_home_owner_preflight(uuid,uuid,jsonb),
  atum.agent_home_owner_move_request(uuid,uuid,jsonb),
  atum.agent_home_owner_move_cancel(uuid,uuid,jsonb),
  atum.agent_home_owner_move_progress(uuid,uuid,uuid),
  atum.agent_home_catalog_ingest(uuid,uuid,jsonb,boolean),
  atum.agent_home_catalog_read(uuid,uuid,uuid),
  atum.agent_home_owner_model_choice_write(uuid,uuid,jsonb),
  atum.agent_home_cloud_participant_context(uuid,text,uuid),
  atum.agent_home_cloud_context(uuid,text,uuid,text),
  atum.agent_home_feature_report(uuid,uuid,jsonb,boolean),
  atum.agent_home_cloud_checkpoint_commit(uuid,uuid,uuid,jsonb,jsonb,boolean),
  atum.agent_home_cloud_export_admit(uuid,uuid,jsonb,boolean),
  atum.agent_home_archive_conversion_admit(uuid,uuid,jsonb,boolean),
  atum.agent_home_archive_import_stage(uuid,uuid,jsonb,boolean),
  atum.agent_home_archive_import_read(uuid,uuid,uuid),
  atum.agent_home_archive_import_receipt_admit(uuid,uuid,jsonb,boolean,uuid),
  atum.agent_home_archive_import_receipt_read(uuid,uuid,uuid),
  atum.agent_home_cloud_archive_upload_begin(uuid,uuid,uuid,bigint,bigint),
  atum.agent_home_cloud_archive_upload_check(uuid,uuid,uuid,bigint,uuid,bigint),
  atum.agent_home_cloud_archive_upload_complete(uuid,uuid,uuid,bigint,uuid,bigint,text),
  atum.agent_home_cloud_archive_read(uuid,uuid,uuid,bigint),
  atum.agent_home_cloud_key_binding(uuid,uuid,uuid),
  atum.agent_home_cloud_move_feed(uuid,text,uuid,text),
  atum.agent_home_archive_import_prepare(uuid,uuid,uuid),
  atum.agent_home_archive_import_store(uuid,uuid,jsonb,boolean),
  atum.agent_home_move_commit(uuid,uuid,jsonb),
  atum.agent_home_cloud_move_commit(uuid,uuid,jsonb),
  atum.matrix_executor_lease(uuid,jsonb),
  atum.cloud_controller_lease(uuid,jsonb)
  to service_role;

revoke all on function
  atum_private.agent_home_platform_sequence_next(uuid,uuid),
  atum_private.agent_home_owner_effect_hash(jsonb),
  atum_private.agent_home_response_signing_seed(uuid,uuid,uuid),
  atum_private.agent_home_cloud_meta_seed(uuid),
  atum_private.agent_home_owner_refusal(uuid,uuid,text,uuid,uuid,text),
  atum_private.agent_home_current_reachability(atum_private.agent_home_placements),
  atum_private.agent_home_cloud_profile_ready(uuid,uuid),
  atum_private.agent_home_catalog_choice_available(uuid,uuid,uuid,jsonb,timestamp with time zone),
  atum_private.agent_home_cloud_choice_available(uuid,uuid,jsonb),
  atum_private.agent_home_feature_inventory(uuid,uuid,text,uuid,text,uuid),
  atum_private.agent_home_preflight_block(uuid,uuid,atum_private.agent_home_placements,text,uuid,jsonb,bigint,boolean),
  atum_private.agent_home_move_maintenance(uuid,uuid),
  atum_private.agent_home_execution_destination(uuid,uuid),
  atum_private.agent_home_executor_matches(uuid,uuid,uuid),
  atum_private.matrix_execution_desired(uuid,uuid),
  atum_private.matrix_execution_desired_pre_0302(uuid,uuid),
  atum_private.matrix_execution_policy_lease_gate(uuid,uuid,uuid,jsonb,jsonb),
  atum_private.matrix_execution_policy_lease_gate_pre_0302(uuid,uuid,uuid,jsonb,jsonb),
  atum_private.matrix_execution_policy_invocation_guard(uuid,jsonb,boolean),
  atum_private.matrix_execution_policy_invocation_guard_pre_0302(uuid,jsonb,boolean),
  atum_private.matrix_executor_lease_pre_0302(uuid,jsonb),
  atum_private.cloud_controller_lease_pre_0302(uuid,jsonb),
  atum_private.agent_home_owner_progress_json(uuid,uuid,atum_private.agent_home_moves),
  atum_private.agent_home_owner_request_replay(uuid,uuid,text,uuid,text),
  atum_private.agent_home_choice_revision(uuid,uuid),
  atum_private.agent_home_apply_choice(uuid,uuid,jsonb),
  atum_private.agent_home_model_ref_sync(),
  atum_private.agent_home_owner_progress_bump(),
  atum_private.agent_home_owner_readiness_progress_bump(),
  atum_private.agent_home_move_commit_pre_0302(uuid,uuid,jsonb)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

commit;
