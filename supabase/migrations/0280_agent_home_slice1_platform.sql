-- Agent home 2.1, slice 1: one manually movable Mac home per agent.
--
-- The platform owns placement, epochs, policy, readiness time and tombstones. Existing
-- short Matrix executor leases remain the liveness authority below a home epoch. A move
-- advances home_epoch once; a verified checkpoint advances placement_revision once.
-- Every model-side protected operation is admitted through one fence. Matrix publication
-- additionally enters a private outbox so a stale writer cannot race a direct send.
--
-- This is additive platform authority only. The desktop capture/restore implementation and
-- the Synapse delivery worker for the fenced outbox are separate consumers.
-- Rollback: supabase/rollbacks/0280_agent_home_slice1_platform.down.sql.
begin;
set local lock_timeout = '10s';

do $guard$
begin
  if to_regclass('atum_private.agent_home_placements') is not null then
    raise exception '0280 apply refused: agent-home placement already exists';
  end if;
  if to_regclass('atum_private.device_services') is null
    or to_regclass('atum_private.matrix_executor_leases') is null
    or to_regclass('atum_private.cloud_lease_generations') is null
    or to_regclass('atum.matrix_invocations') is null
    or to_regclass('atum_private.cloud_occurrences') is null
    or to_regclass('atum_private.human_matrix_users') is null then
    raise exception '0280 refused: apply 0148, 0159, 0177, 0180 and 0181 first';
  end if;
end $guard$;

create table atum_private.agent_home_policies (
  agent_principal uuid primary key references atum.principals(id) on delete restrict,
  owner_principal uuid not null references atum.principals(id) on delete restrict,
  revision bigint not null default 1 check (revision between 1 and 9007199254740991),
  backup_enabled boolean not null default true,
  never_run_in_cloud boolean not null default false,
  checkpoint_cadence_ms bigint not null default 900000 check (checkpoint_cadence_ms between 60000 and 86400000),
  failover_delay_ms bigint not null default 900000 check (failover_delay_ms between 60000 and 86400000),
  eligibility_sweep_ms bigint not null default 60000 check (eligibility_sweep_ms between 30000 and 300000),
  fallback_order jsonb not null default '[]'::jsonb check (jsonb_typeof(fallback_order)='array'),
  return_mode text not null default 'stay_put' check (return_mode in ('stay_put','go_home_when_idle')),
  updated_at timestamptz not null default clock_timestamp(),
  unique(owner_principal,agent_principal)
);

create table atum_private.agent_home_placements (
  home_id uuid primary key,
  owner_principal uuid not null references atum.principals(id) on delete restrict,
  agent_principal uuid not null unique references atum.principals(id) on delete restrict,
  location_kind text not null check (location_kind in ('cloud','mac')),
  location_device_service_id uuid references atum_private.device_services(device_service_id) on delete restrict,
  home_epoch bigint not null check (home_epoch between 1 and 9007199254740991),
  placement_revision bigint not null check (placement_revision between 1 and 9007199254740991),
  selected_generation bigint not null check (selected_generation between 1 and 9007199254740991),
  rollback_floor_generation bigint not null check (rollback_floor_generation between 1 and 9007199254740991),
  policy_revision bigint not null default 1 check (policy_revision between 1 and 9007199254740991),
  active_move_id uuid,
  erase_epoch bigint not null default 1 check (erase_epoch between 1 and 9007199254740991),
  state text not null default 'active' check (state in ('active','erased')),
  epoch_committed_at timestamptz not null default clock_timestamp(),
  created_at timestamptz not null default clock_timestamp(),
  updated_at timestamptz not null default clock_timestamp(),
  check ((location_kind='cloud')=(location_device_service_id is null)),
  check (selected_generation>=rollback_floor_generation),
  unique(owner_principal,agent_principal,home_id)
);

create table atum_private.agent_home_moves (
  move_id uuid primary key,
  home_id uuid not null references atum_private.agent_home_placements(home_id) on delete restrict,
  owner_principal uuid not null references atum.principals(id) on delete restrict,
  agent_principal uuid not null references atum.principals(id) on delete restrict,
  idempotency_key uuid not null,
  intent text not null check (intent in ('manual','automatic_failover','sleep_handoff','go_home_when_idle')),
  status text not null check (status in ('requested','draining','ready_to_commit','committed','aborted','superseded')),
  source_kind text not null check (source_kind in ('cloud','mac')),
  source_device_service_id uuid references atum_private.device_services(device_service_id) on delete restrict,
  target_kind text not null check (target_kind in ('cloud','mac')),
  target_device_service_id uuid references atum_private.device_services(device_service_id) on delete restrict,
  expected_home_epoch bigint not null check (expected_home_epoch between 1 and 9007199254740991),
  expected_placement_revision bigint not null check (expected_placement_revision between 1 and 9007199254740991),
  requested_at timestamptz not null default clock_timestamp(),
  drain_result text check (drain_result in ('quiesced','timed_out','unreachable')),
  drain_acked_at timestamptz,
  drain_operation_kind text check (drain_operation_kind in ('invocation','job')),
  drain_operation_id uuid,
  checkpoint_generation bigint,
  committed_home_epoch bigint,
  committed_placement_revision bigint,
  committed_at timestamptz,
  abort_reason text check (abort_reason in ('drain_failed','target_unavailable','owner_cancelled','sleep_budget_elapsed')),
  superseded_by uuid references atum_private.agent_home_moves(move_id) on delete restrict deferrable initially deferred,
  terminal_at timestamptz,
  unique(home_id,idempotency_key),
  unique(home_id,move_id),
  check ((source_kind='cloud')=(source_device_service_id is null)),
  check ((target_kind='cloud')=(target_device_service_id is null)),
  check (not (source_kind=target_kind and source_device_service_id is not distinct from target_device_service_id)),
  check ((status='committed')=(committed_at is not null)),
  check ((drain_operation_kind is null)=(drain_operation_id is null)),
  check (status<>'superseded' or superseded_by is not null),
  check (status not in ('committed','aborted','superseded') or terminal_at is not null)
);
alter table atum_private.agent_home_placements add constraint agent_home_active_move_fk
  foreign key (home_id,active_move_id) references atum_private.agent_home_moves(home_id,move_id) on delete restrict;
create unique index agent_home_one_active_move on atum_private.agent_home_moves(home_id)
  where status in ('requested','draining','ready_to_commit');

create table atum_private.agent_home_checkpoints (
  checkpoint_id uuid primary key,
  home_id uuid not null references atum_private.agent_home_placements(home_id) on delete restrict,
  owner_principal uuid not null references atum.principals(id) on delete restrict,
  agent_principal uuid not null references atum.principals(id) on delete restrict,
  generation bigint not null check (generation between 1 and 9007199254740991),
  parent_generation bigint check (parent_generation between 1 and 9007199254740991),
  producing_home_epoch bigint not null check (producing_home_epoch between 1 and 9007199254740991),
  expected_placement_revision bigint not null check (expected_placement_revision between 1 and 9007199254740991),
  move_id uuid,
  manifest_sha256 text check (manifest_sha256 ~ '^[a-f0-9]{64}$'),
  upload_verified boolean not null default false,
  state text not null check (state in ('genesis','reserved','committed','failed')),
  failure_reason text check (failure_reason in ('quiesce_failed','sqlite_backup_failed','staging_failed','upload_failed',
    'verification_failed','stale_epoch','reservation_expired','move_started','move_aborted')),
  reserved_at timestamptz not null default clock_timestamp(),
  committed_at timestamptz,
  check (state='genesis' or parent_generation is not null and parent_generation<generation),
  check (state<>'committed' or upload_verified and manifest_sha256 is not null and committed_at is not null),
  check (state<>'failed' or failure_reason is not null),
  foreign key(home_id,move_id) references atum_private.agent_home_moves(home_id,move_id) on delete restrict
);
create unique index agent_home_checkpoint_live_generation on atum_private.agent_home_checkpoints(home_id,generation)
  where state in ('genesis','reserved','committed');

create table atum_private.agent_home_tombstones (
  home_id uuid primary key,
  erasure_id uuid not null unique,
  owner_principal uuid not null references atum.principals(id) on delete restrict,
  agent_principal uuid not null references atum.principals(id) on delete restrict,
  erase_epoch bigint not null check (erase_epoch between 1 and 9007199254740991),
  requested_locations jsonb not null check (jsonb_typeof(requested_locations)='array'),
  erased_locations jsonb not null default '[]'::jsonb check (jsonb_typeof(erased_locations)='array'),
  status text not null check (status in ('pending_offline','complete')),
  committed_at timestamptz not null default clock_timestamp()
);

create table atum_private.agent_home_mac_executor_keys (
  device_service_id uuid not null references atum_private.device_services(device_service_id) on delete restrict,
  key_epoch bigint not null check (key_epoch between 1 and 9007199254740991),
  key_id text not null check (key_id ~ '^[A-Za-z0-9_-]{43}$'),
  public_key bytea not null check (octet_length(public_key)=91),
  status text not null check (status in ('active','retired')),
  activated_at timestamptz not null,
  retired_at timestamptz,
  primary key(device_service_id,key_epoch),
  unique(device_service_id,key_id),
  check ((status='retired')=(retired_at is not null))
);
create unique index agent_home_one_active_mac_key on atum_private.agent_home_mac_executor_keys(device_service_id)
  where status='active';

-- Signed executor requests live for at most two hours. Expired rows are pruned on admission,
-- bounding replay state while keeping nonce, command and sequence uniqueness atomic with effects.
create table atum_private.agent_home_executor_replays (
  device_service_id uuid not null references atum_private.device_services(device_service_id) on delete restrict,
  signer_key_id text not null check (signer_key_id ~ '^[A-Za-z0-9_-]{43}$'),
  command_id uuid not null,
  sequence bigint not null check (sequence between 1 and 9007199254740991),
  nonce text not null check (nonce ~ '^[A-Za-z0-9_-]{43}$'),
  expires_at timestamptz not null,
  recorded_at timestamptz not null default clock_timestamp(),
  primary key(device_service_id,nonce),
  unique(device_service_id,command_id),
  unique(device_service_id,sequence),
  foreign key(device_service_id,signer_key_id)
    references atum_private.agent_home_mac_executor_keys(device_service_id,key_id) on delete restrict
);
create index agent_home_executor_replay_expiry on atum_private.agent_home_executor_replays(expires_at);

create table atum_private.agent_home_readiness (
  id bigint generated always as identity primary key,
  home_id uuid not null references atum_private.agent_home_placements(home_id) on delete restrict,
  location_kind text not null check (location_kind in ('cloud','mac')),
  location_device_service_id uuid references atum_private.device_services(device_service_id) on delete restrict,
  home_epoch bigint not null check (home_epoch between 1 and 9007199254740991),
  received_at_platform timestamptz not null,
  reported_at_local_ms bigint not null check (reported_at_local_ms between 0 and 9007199254740991),
  last_ready_at_platform timestamptz,
  reachable boolean not null,
  power_state text not null check (power_state in ('awake','asleep_wakeable','asleep_not_wakeable','unknown')),
  home_accessible boolean not null,
  runtime_usable boolean not null,
  matrix_intake_working boolean not null,
  check ((location_kind='cloud')=(location_device_service_id is null)),
  check (not reachable or power_state<>'asleep_not_wakeable'),
  check (last_ready_at_platform is null or last_ready_at_platform<=received_at_platform)
);
create unique index agent_home_readiness_location on atum_private.agent_home_readiness(
  home_id,location_kind,coalesce(location_device_service_id,'00000000-0000-0000-0000-000000000000'::uuid));

create table atum_private.agent_home_publication_outbox (
  outbox_id uuid primary key,
  home_id uuid not null references atum_private.agent_home_placements(home_id) on delete restrict,
  owner_principal uuid not null references atum.principals(id) on delete restrict,
  agent_principal uuid not null references atum.principals(id) on delete restrict,
  home_epoch bigint not null check (home_epoch between 1 and 9007199254740991),
  executor_term bigint not null check (executor_term between 1 and 9007199254740991),
  lease_id uuid not null,
  operation_kind text not null check (operation_kind in ('invocation','job')),
  operation_id uuid not null,
  placement_revision bigint not null check (placement_revision between 1 and 9007199254740991),
  room_id text not null check (room_id ~ '^![!-~]+$' and length(room_id)<=1024),
  transaction_id text not null check (length(transaction_id) between 1 and 255),
  payload_sha256 text not null check (payload_sha256 ~ '^[a-f0-9]{64}$'),
  state text not null default 'queued' check (state in ('queued','admitted','sending','published','refused','uncertain')),
  event_id text check (event_id ~ '^\$[!-~]+$' and length(event_id)<=1024),
  refusal_reason text check (refusal_reason in ('stale_authority','move_in_progress','matrix_error','effect_unknown')),
  created_at timestamptz not null default clock_timestamp(),
  updated_at timestamptz not null default clock_timestamp(),
  unique(agent_principal,transaction_id),
  check (state<>'published' or event_id is not null and refusal_reason is null),
  check (state<>'refused' or event_id is null)
);
create index agent_home_publication_pending on atum_private.agent_home_publication_outbox(created_at)
  where state in ('queued','admitted','sending');

alter table atum_private.agent_home_policies enable row level security;
alter table atum_private.agent_home_placements enable row level security;
alter table atum_private.agent_home_moves enable row level security;
alter table atum_private.agent_home_checkpoints enable row level security;
alter table atum_private.agent_home_tombstones enable row level security;
alter table atum_private.agent_home_mac_executor_keys enable row level security;
alter table atum_private.agent_home_executor_replays enable row level security;
alter table atum_private.agent_home_readiness enable row level security;
alter table atum_private.agent_home_publication_outbox enable row level security;
revoke all on atum_private.agent_home_policies,atum_private.agent_home_placements,
  atum_private.agent_home_moves,atum_private.agent_home_checkpoints,atum_private.agent_home_tombstones,
  atum_private.agent_home_mac_executor_keys,atum_private.agent_home_executor_replays,atum_private.agent_home_readiness,
  atum_private.agent_home_publication_outbox
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

create function atum_private.agent_home_location(p_kind text,p_device uuid) returns jsonb
language sql immutable set search_path=pg_catalog,pg_temp as $fn$
  select case when p_kind='cloud' then jsonb_build_object('kind','cloud')
    else jsonb_build_object('kind','mac','deviceServiceId',p_device) end
$fn$;

create function atum_private.agent_home_move_json(m atum_private.agent_home_moves) returns jsonb
language sql stable security definer set search_path=pg_catalog,pg_temp as $fn$
  select jsonb_build_object('moveId',m.move_id,'idempotencyKey',m.idempotency_key,'intent',m.intent,
    'status',m.status,'source',atum_private.agent_home_location(m.source_kind,m.source_device_service_id),
    'target',atum_private.agent_home_location(m.target_kind,m.target_device_service_id),
    'expectedHomeEpoch',m.expected_home_epoch,'expectedPlacementRevision',m.expected_placement_revision,
    'requestedAtPlatform',floor(extract(epoch from m.requested_at)*1000))
$fn$;

create function atum_private.agent_home_placement_json(p atum_private.agent_home_placements) returns jsonb
language sql stable security definer set search_path=pg_catalog,pg_temp as $fn$
  select jsonb_build_object('ownerUserId',h.matrix_user,'agentPrincipal',p.agent_principal,'homeId',p.home_id,
    'location',atum_private.agent_home_location(p.location_kind,p.location_device_service_id),
    'homeEpoch',p.home_epoch,'placementRevision',p.placement_revision,
    'selectedGeneration',p.selected_generation,'rollbackFloorGeneration',p.rollback_floor_generation,
    'activeMove',case when m.move_id is null then null else atum_private.agent_home_move_json(m) end,
    'policyRevision',p.policy_revision)
  from atum_private.human_matrix_users h
  left join atum_private.agent_home_moves m on m.move_id=p.active_move_id
  where h.principal=p.owner_principal
$fn$;

create function atum_private.agent_home_mac_key_sync() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
begin
  update atum_private.agent_home_mac_executor_keys set status='retired',retired_at=clock_timestamp()
    where device_service_id=new.device_service_id and status='active'
      and (new.state<>'active' or key_id<>new.identity_key_id);
  if new.state='active' then
    -- A Mac that enrolls again with the same identity key (a new epoch, or reactivation) keeps its key row.
    update atum_private.agent_home_mac_executor_keys
      set status='active',retired_at=null,
        activated_at=case when status='active' then activated_at else coalesce(new.rotated_at,new.created_at) end
      where device_service_id=new.device_service_id and key_id=new.identity_key_id;
    if found then return new; end if;
    insert into atum_private.agent_home_mac_executor_keys(device_service_id,key_epoch,key_id,public_key,status,activated_at)
      values(new.device_service_id,new.enrollment_epoch,new.identity_key_id,new.identity_key_spki,'active',coalesce(new.rotated_at,new.created_at))
      on conflict(device_service_id,key_epoch) do update set key_id=excluded.key_id,public_key=excluded.public_key,
        status='active',activated_at=excluded.activated_at,retired_at=null;
  end if;
  return new;
end $fn$;
revoke all on function atum_private.agent_home_mac_key_sync() from public,anon,authenticated,service_role;
create trigger agent_home_mac_key_sync after insert or update of identity_key_spki,identity_key_id,enrollment_epoch,state
  on atum_private.device_services for each row execute function atum_private.agent_home_mac_key_sync();
insert into atum_private.agent_home_mac_executor_keys(device_service_id,key_epoch,key_id,public_key,status,activated_at,retired_at)
select device_service_id,enrollment_epoch,identity_key_id,identity_key_spki,
  case state when 'active' then 'active' else 'retired' end,coalesce(rotated_at,created_at),
  case when state='active' then null else coalesce(revoked_at,clock_timestamp()) end
from atum_private.device_services;

create function atum_private.agent_home_owned(p_owner uuid,p_agent uuid) returns boolean
language sql stable security definer set search_path=pg_catalog,pg_temp as $fn$
  select exists(select 1 from atum.matrix_agents m join atum.assistants a
    on a.principal=m.principal and a.owner_principal=m.owner
    join atum.principals op on op.id=m.owner and op.kind='human' and op.state='active'
    join atum.principals ap on ap.id=m.principal and ap.kind='agent' and ap.state='active'
    where m.owner=p_owner and m.principal=p_agent and m.app_id is null and a.status='active')
$fn$;

create function atum_private.agent_home_current_executor(p_owner uuid,p_agent uuid) returns table(
  executor uuid,device text,device_service uuid,location_kind text,lease_id uuid,lease_expires timestamptz,executor_term bigint
) language sql stable security definer set search_path=pg_catalog,pg_temp as $fn$
  select l.executor,x.device,d.device_service_id,case when x.kind='cloud' then 'cloud' else 'mac' end,
    l.token,l.expires_at,g.generation
  from atum_private.matrix_executor_leases l
  join atum.matrix_executors x on x.id=l.executor and x.owner=l.owner and x.agent=l.agent
  join atum_private.cloud_lease_generations g on g.agent=l.agent
  left join atum_private.device_services d on d.owner_principal=l.owner and d.matrix_device_id=x.device and d.state='active'
  where l.owner=p_owner and l.agent=p_agent and l.expires_at>clock_timestamp()
    and x.state in ('active','rotating') and x.expires_at>clock_timestamp()
    and (x.kind='cloud' or d.device_service_id is not null)
$fn$;

create function atum_private.agent_home_replay_admit(p_device uuid,p_signer_key_id text,p_replay jsonb) returns text
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare v_now timestamptz:=clock_timestamp(); v_now_ms bigint; v_issued bigint; v_expires bigint; v_inserted boolean;
begin
  if p_device is null or coalesce(p_signer_key_id,'') !~ '^[A-Za-z0-9_-]{43}$'
    or p_replay is null or not atum_private.json_keys_exact(p_replay,array['commandId','sequence','issuedAt','expiresAt','nonce'])
    or not atum_private.json_uuid(p_replay->'commandId') or coalesce(p_replay->>'nonce','') !~ '^[A-Za-z0-9_-]{43}$' then
    raise exception 'agent_home_invalid' using errcode='22023';
  end if;
  v_now_ms:=floor(extract(epoch from v_now)*1000)::bigint;
  v_issued:=atum_private.json_int(p_replay->'issuedAt',0,9007199254740991);
  v_expires:=atum_private.json_int(p_replay->'expiresAt',0,9007199254740991);
  if atum_private.json_int(p_replay->'sequence',1,9007199254740991) is null or v_issued is null or v_expires is null
    or v_issued>v_now_ms or v_expires<=v_now_ms or v_expires>v_issued+7200000 then
    return 'signature_expired';
  end if;
  delete from atum_private.agent_home_executor_replays where expires_at<=v_now;
  insert into atum_private.agent_home_executor_replays(device_service_id,signer_key_id,command_id,sequence,nonce,expires_at)
    values(p_device,p_signer_key_id,(p_replay->>'commandId')::uuid,(p_replay->>'sequence')::bigint,
      p_replay->>'nonce',to_timestamp(v_expires/1000.0))
    on conflict do nothing returning true into v_inserted;
  return case when coalesce(v_inserted,false) then 'accepted' else 'replayed' end;
end $fn$;

create function atum_private.agent_home_ensure(p_owner uuid,p_agent uuid) returns atum_private.agent_home_placements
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

create function atum.matrix_agent_home_read(p_owner uuid,p_agent uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare p atum_private.agent_home_placements;
begin
  p:=atum_private.agent_home_ensure(p_owner,p_agent);
  if p.state='erased' or exists(select 1 from atum_private.agent_home_tombstones where home_id=p.home_id) then
    raise exception 'agent_home_tombstoned' using errcode='42501';
  end if;
  return atum_private.agent_home_placement_json(p);
end $fn$;

create function atum.agent_home_move_request(p_owner uuid,p_agent uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare p atum_private.agent_home_placements; existing atum_private.agent_home_moves; active atum_private.agent_home_moves;
  m atum_private.agent_home_moves; v_move uuid; v_key uuid; v_intent text; v_target_kind text; v_target_device uuid;
  v_epoch bigint; v_revision bigint;
begin
  if p_input is null or not atum_private.json_keys_exact(p_input,
      array['moveId','idempotencyKey','intent','target','expectedHomeEpoch','expectedPlacementRevision'])
    or not atum_private.json_uuid(p_input->'moveId') or not atum_private.json_uuid(p_input->'idempotencyKey')
    or p_input->>'intent'<>'manual' or jsonb_typeof(p_input->'target')<>'object'
    or atum_private.json_int(p_input->'expectedHomeEpoch',1,9007199254740991) is null
    or atum_private.json_int(p_input->'expectedPlacementRevision',1,9007199254740991) is null then
    raise exception 'agent_home_invalid' using errcode='22023';
  end if;
  v_move:=(p_input->>'moveId')::uuid; v_key:=(p_input->>'idempotencyKey')::uuid; v_intent:=p_input->>'intent';
  v_epoch:=atum_private.json_int(p_input->'expectedHomeEpoch',1,9007199254740991);
  v_revision:=atum_private.json_int(p_input->'expectedPlacementRevision',1,9007199254740991);
  v_target_kind:=p_input->'target'->>'kind';
  if v_target_kind='cloud' then
    raise exception 'agent_home_cloud_out_of_scope' using errcode='22023';
  elsif v_target_kind='mac' then
    if not atum_private.json_keys_exact(p_input->'target',array['kind','deviceServiceId'])
      or not atum_private.json_uuid(p_input->'target'->'deviceServiceId') then raise exception 'agent_home_invalid' using errcode='22023'; end if;
    v_target_device:=(p_input->'target'->>'deviceServiceId')::uuid;
    perform 1 from atum_private.device_services where device_service_id=v_target_device and owner_principal=p_owner and state='active' for share;
    if not found then raise exception 'agent_home_denied' using errcode='42501'; end if;
  else raise exception 'agent_home_invalid' using errcode='22023'; end if;
  p:=atum_private.agent_home_ensure(p_owner,p_agent);
  select * into p from atum_private.agent_home_placements where home_id=p.home_id for update;
  if p.state<>'active' or exists(select 1 from atum_private.agent_home_tombstones where home_id=p.home_id) then
    raise exception 'agent_home_tombstoned' using errcode='42501';
  end if;
  if p.location_kind='cloud' then
    raise exception 'agent_home_cloud_source_out_of_scope' using errcode='22023';
  end if;
  select * into existing from atum_private.agent_home_moves where home_id=p.home_id and idempotency_key=v_key;
  if found then
    if existing.move_id<>v_move or existing.intent<>v_intent or existing.target_kind<>v_target_kind
      or existing.target_device_service_id is distinct from v_target_device
      or existing.expected_home_epoch<>v_epoch or existing.expected_placement_revision<>v_revision then
      raise exception 'agent_home_idempotency_conflict' using errcode='PT409';
    end if;
    return jsonb_build_object('outcome','replay','move',atum_private.agent_home_move_json(existing),
      'placement',atum_private.agent_home_placement_json(p));
  end if;
  if p.home_epoch<>v_epoch or p.placement_revision<>v_revision then
    raise exception 'agent_home_stale_cas' using errcode='PT409';
  end if;
  if p.location_kind=v_target_kind and p.location_device_service_id is not distinct from v_target_device then
    raise exception 'agent_home_same_location' using errcode='22023';
  end if;
  if p.active_move_id is not null then
    select * into active from atum_private.agent_home_moves where move_id=p.active_move_id for update;
    if active.status not in ('requested','draining','ready_to_commit') then
      raise exception 'agent_home_state_conflict' using errcode='PT409';
    end if;
    update atum_private.agent_home_moves set status='superseded',superseded_by=v_move,
      terminal_at=clock_timestamp() where move_id=active.move_id;
    update atum_private.agent_home_checkpoints set state='failed',failure_reason='move_aborted'
      where home_id=p.home_id and move_id=active.move_id and state='reserved';
  end if;
  insert into atum_private.agent_home_moves(move_id,home_id,owner_principal,agent_principal,idempotency_key,intent,status,
      source_kind,source_device_service_id,target_kind,target_device_service_id,expected_home_epoch,expected_placement_revision)
    values(v_move,p.home_id,p_owner,p_agent,v_key,v_intent,'requested',p.location_kind,p.location_device_service_id,
      v_target_kind,v_target_device,v_epoch,v_revision) returning * into m;
  update atum_private.agent_home_placements set active_move_id=v_move,updated_at=clock_timestamp() where home_id=p.home_id returning * into p;
  return jsonb_build_object('outcome',case when active.move_id is null then 'requested' else 'superseded_previous' end,
    'move',atum_private.agent_home_move_json(m),'placement',atum_private.agent_home_placement_json(p));
end $fn$;

create function atum.agent_home_move_drain_ack(p_owner uuid,p_agent uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare p atum_private.agent_home_placements; m atum_private.agent_home_moves; admitted jsonb; v_result text; v_replay text;
begin
  if p_input is null or not atum_private.json_keys_exact(p_input,array['moveId','result','fence','replay','signerKeyId','signatureValid'])
    or not atum_private.json_uuid(p_input->'moveId') or p_input->>'result' not in ('quiesced','timed_out','unreachable')
    or coalesce(p_input->>'signerKeyId','') !~ '^[A-Za-z0-9_-]{43}$'
    or jsonb_typeof(p_input->'signatureValid')<>'boolean' then
    raise exception 'agent_home_invalid' using errcode='22023';
  end if;
  select * into p from atum_private.agent_home_placements where owner_principal=p_owner and agent_principal=p_agent for update;
  if not found or p.state<>'active' or exists(select 1 from atum_private.agent_home_tombstones where home_id=p.home_id) then
    raise exception 'agent_home_tombstoned' using errcode='42501';
  end if;
  select * into m from atum_private.agent_home_moves where move_id=(p_input->>'moveId')::uuid and home_id=p.home_id for update;
  if not found or p.active_move_id is distinct from m.move_id then raise exception 'agent_home_move_not_active' using errcode='PT409'; end if;
  admitted:=atum.agent_home_authority_admit(p_owner,p_agent,'checkpoint',p_input->'fence',
    p_input->>'signerKeyId',(p_input->>'signatureValid')::boolean);
  if admitted->>'outcome'<>'accepted' then return admitted; end if;
  v_replay:=atum_private.agent_home_replay_admit(p.location_device_service_id,p_input->>'signerKeyId',p_input->'replay');
  if v_replay<>'accepted' then return jsonb_build_object('outcome','refused','reason',v_replay); end if;
  if m.status in ('draining','ready_to_commit') and m.drain_result='quiesced' then
    return jsonb_build_object('outcome','replay','move',atum_private.agent_home_move_json(m));
  end if;
  if m.status not in ('requested','draining') then raise exception 'agent_home_state_conflict' using errcode='PT409'; end if;
  v_result:=p_input->>'result';
  update atum_private.agent_home_moves set status=case when v_result='quiesced' then 'draining' else 'aborted' end,
    drain_result=v_result,drain_acked_at=clock_timestamp(),
    drain_operation_kind=p_input->'fence'->'operation'->>'kind',drain_operation_id=(p_input->'fence'->'operation'->>'id')::uuid,
    abort_reason=case when v_result='quiesced' then null else 'drain_failed' end,
    terminal_at=case when v_result='quiesced' then null else clock_timestamp() end
    where move_id=m.move_id returning * into m;
  update atum_private.agent_home_checkpoints set state='failed',
    failure_reason=case when v_result='quiesced' then 'move_started' else 'move_aborted' end
    where home_id=p.home_id and state='reserved';
  if v_result<>'quiesced' then update atum_private.agent_home_placements set active_move_id=null where home_id=p.home_id; end if;
  return jsonb_build_object('outcome',case when v_result='quiesced' then 'draining' else 'aborted' end,
    'move',atum_private.agent_home_move_json(m));
end $fn$;

create function atum.agent_home_move_commit(p_owner uuid,p_agent uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare p atum_private.agent_home_placements; m atum_private.agent_home_moves; cp atum_private.agent_home_checkpoints;
  v_move uuid; v_key uuid; v_epoch bigint; v_revision bigint;
begin
  if p_input is null or not atum_private.json_keys_exact(p_input,
      array['moveId','idempotencyKey','expectedHomeEpoch','expectedPlacementRevision'])
    or not atum_private.json_uuid(p_input->'moveId') or not atum_private.json_uuid(p_input->'idempotencyKey')
    or atum_private.json_int(p_input->'expectedHomeEpoch',1,9007199254740991) is null
    or atum_private.json_int(p_input->'expectedPlacementRevision',1,9007199254740991) is null then
    raise exception 'agent_home_invalid' using errcode='22023';
  end if;
  v_move:=(p_input->>'moveId')::uuid; v_key:=(p_input->>'idempotencyKey')::uuid;
  v_epoch:=atum_private.json_int(p_input->'expectedHomeEpoch',1,9007199254740991);
  v_revision:=atum_private.json_int(p_input->'expectedPlacementRevision',1,9007199254740991);
  select * into p from atum_private.agent_home_placements where owner_principal=p_owner and agent_principal=p_agent for update;
  select * into m from atum_private.agent_home_moves where move_id=v_move and home_id=p.home_id for update;
  if not found or m.idempotency_key<>v_key then raise exception 'agent_home_move_not_found' using errcode='PT409'; end if;
  if m.status='committed' then
    return jsonb_build_object('outcome','already_committed','homeEpoch',m.committed_home_epoch,
      'placementRevision',m.committed_placement_revision,'committedAtPlatform',floor(extract(epoch from m.committed_at)*1000));
  end if;
  if p.state<>'active' or exists(select 1 from atum_private.agent_home_tombstones where home_id=p.home_id) then
    raise exception 'agent_home_tombstoned' using errcode='42501';
  end if;
  if p.active_move_id is distinct from v_move or m.status<>'ready_to_commit'
    or p.home_epoch<>v_epoch or p.placement_revision<>v_revision
    or m.expected_home_epoch<>v_epoch or m.expected_placement_revision>v_revision then
    raise exception 'agent_home_stale_cas' using errcode='PT409';
  end if;
  select * into cp from atum_private.agent_home_checkpoints where home_id=p.home_id
    and generation=m.checkpoint_generation and state='committed' and upload_verified for share;
  if not found or cp.generation<>p.selected_generation then raise exception 'agent_home_checkpoint_required' using errcode='PT409'; end if;
  perform 1 from atum_private.device_services where device_service_id=m.target_device_service_id
    and owner_principal=p_owner and state='active' for share;
  if not found then raise exception 'agent_home_target_unavailable' using errcode='PT409'; end if;
  update atum_private.agent_home_checkpoints set state='failed',failure_reason='stale_epoch'
    where home_id=p.home_id and state='reserved';
  update atum_private.agent_home_placements set location_kind=m.target_kind,
    location_device_service_id=m.target_device_service_id,home_epoch=home_epoch+1,
    placement_revision=placement_revision+1,active_move_id=null,epoch_committed_at=clock_timestamp(),updated_at=clock_timestamp()
    where home_id=p.home_id returning * into p;
  update atum_private.agent_home_moves set status='committed',committed_home_epoch=p.home_epoch,
    committed_placement_revision=p.placement_revision,committed_at=clock_timestamp(),terminal_at=clock_timestamp()
    where move_id=m.move_id returning * into m;
  update atum_private.agent_home_publication_outbox set state='refused',refusal_reason='stale_authority',updated_at=clock_timestamp()
    where home_id=p.home_id and state in ('queued','admitted');
  return jsonb_build_object('outcome','committed','homeEpoch',p.home_epoch,'placementRevision',p.placement_revision,
    'selectedGeneration',p.selected_generation,'rollbackFloorGeneration',p.rollback_floor_generation,
    'committedAtPlatform',floor(extract(epoch from m.committed_at)*1000),'placement',atum_private.agent_home_placement_json(p));
end $fn$;

create function atum.agent_home_move_abort(p_owner uuid,p_agent uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare p atum_private.agent_home_placements; m atum_private.agent_home_moves; v_move uuid; v_key uuid; v_reason text;
begin
  if p_input is null or not atum_private.json_keys_exact(p_input,
      array['moveId','idempotencyKey','expectedHomeEpoch','expectedPlacementRevision','reason'])
    or not atum_private.json_uuid(p_input->'moveId') or not atum_private.json_uuid(p_input->'idempotencyKey')
    or p_input->>'reason' not in ('drain_failed','target_unavailable','owner_cancelled','sleep_budget_elapsed') then
    raise exception 'agent_home_invalid' using errcode='22023';
  end if;
  v_move:=(p_input->>'moveId')::uuid; v_key:=(p_input->>'idempotencyKey')::uuid; v_reason:=p_input->>'reason';
  select * into p from atum_private.agent_home_placements where owner_principal=p_owner and agent_principal=p_agent for update;
  select * into m from atum_private.agent_home_moves where move_id=v_move and home_id=p.home_id for update;
  if not found or m.idempotency_key<>v_key then raise exception 'agent_home_move_not_found' using errcode='PT409'; end if;
  if m.status='committed' then return jsonb_build_object('outcome','committed_epoch_preserved'); end if;
  if m.status='aborted' then return jsonb_build_object('outcome','already_aborted'); end if;
  if p.home_epoch<>atum_private.json_int(p_input->'expectedHomeEpoch',1,9007199254740991)
    or p.placement_revision<>atum_private.json_int(p_input->'expectedPlacementRevision',1,9007199254740991)
    or p.active_move_id is distinct from v_move then return jsonb_build_object('outcome','stale_cas'); end if;
  update atum_private.agent_home_moves set status='aborted',abort_reason=v_reason,terminal_at=clock_timestamp() where move_id=v_move;
  update atum_private.agent_home_checkpoints set state='failed',failure_reason='move_aborted'
    where home_id=p.home_id and state='reserved';
  update atum_private.agent_home_placements set active_move_id=null,updated_at=clock_timestamp() where home_id=p.home_id;
  return jsonb_build_object('outcome','aborted');
end $fn$;

create function atum.agent_home_move_supersede(p_owner uuid,p_agent uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare p atum_private.agent_home_placements; losing atum_private.agent_home_moves; winning atum_private.agent_home_moves;
begin
  if p_input is null or not atum_private.json_keys_exact(p_input,array['winningMoveId','supersededMoveId','expectedHomeEpoch','expectedPlacementRevision'])
    or not atum_private.json_uuid(p_input->'winningMoveId') or not atum_private.json_uuid(p_input->'supersededMoveId') then
    raise exception 'agent_home_invalid' using errcode='22023';
  end if;
  select * into p from atum_private.agent_home_placements where owner_principal=p_owner and agent_principal=p_agent for update;
  select * into losing from atum_private.agent_home_moves where move_id=(p_input->>'supersededMoveId')::uuid and home_id=p.home_id for update;
  select * into winning from atum_private.agent_home_moves where move_id=(p_input->>'winningMoveId')::uuid and home_id=p.home_id for update;
  if losing.status='committed' then return jsonb_build_object('outcome','committed_epoch_preserved'); end if;
  if losing.status='superseded' and losing.superseded_by=winning.move_id then return jsonb_build_object('outcome','already_superseded'); end if;
  if winning.intent<>'manual' or p.active_move_id is distinct from winning.move_id or losing.status not in ('requested','draining','ready_to_commit')
    or p.home_epoch<>atum_private.json_int(p_input->'expectedHomeEpoch',1,9007199254740991)
    or p.placement_revision<>atum_private.json_int(p_input->'expectedPlacementRevision',1,9007199254740991) then
    raise exception 'agent_home_state_conflict' using errcode='PT409';
  end if;
  update atum_private.agent_home_moves set status='superseded',superseded_by=winning.move_id,terminal_at=clock_timestamp()
    where move_id=losing.move_id;
  return jsonb_build_object('outcome','superseded');
end $fn$;

create function atum.agent_home_authority_admit(p_owner uuid,p_agent uuid,p_kind text,p_fence jsonb,
  p_signer_key_id text,p_signature_valid boolean)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare p atum_private.agent_home_placements; m atum_private.agent_home_moves; e record; k atum_private.agent_home_mac_executor_keys;
  v_operation_kind text; v_operation_id uuid; v_home uuid; v_epoch bigint; v_term bigint; v_lease uuid; v_expiry bigint;
begin
  if p_kind not in ('work_admission','checkpoint','connector_effect','device_effect','matrix_publication')
    or p_fence is null or not atum_private.json_keys_exact(p_fence,
      array['ownerUserId','agentPrincipal','homeId','homeEpoch','executorTerm','leaseId','leaseExpiresAtPlatform','operation'])
    or not atum_private.json_uuid(p_fence->'agentPrincipal') or not atum_private.json_uuid(p_fence->'homeId')
    or not atum_private.json_uuid(p_fence->'leaseId') or jsonb_typeof(p_fence->'operation')<>'object'
    or not atum_private.json_keys_exact(p_fence->'operation',array['kind','id'])
    or p_fence->'operation'->>'kind' not in ('invocation','job') or not atum_private.json_uuid(p_fence->'operation'->'id') then
    return jsonb_build_object('outcome','refused','reason','wrong_operation');
  end if;
  select * into p from atum_private.agent_home_placements where owner_principal=p_owner and agent_principal=p_agent;
  if not found or p.state<>'active' then return jsonb_build_object('outcome','refused','reason','wrong_agent'); end if;
  if exists(select 1 from atum_private.agent_home_tombstones where home_id=p.home_id) then
    return jsonb_build_object('outcome','refused','reason','wrong_home');
  end if;
  if p_fence->>'ownerUserId' is distinct from (select matrix_user from atum_private.human_matrix_users where principal=p_owner) then
    return jsonb_build_object('outcome','refused','reason','wrong_owner');
  end if;
  if (p_fence->>'agentPrincipal')::uuid<>p_agent then return jsonb_build_object('outcome','refused','reason','wrong_agent'); end if;
  v_home:=(p_fence->>'homeId')::uuid; if v_home<>p.home_id then return jsonb_build_object('outcome','refused','reason','wrong_home'); end if;
  v_epoch:=atum_private.json_int(p_fence->'homeEpoch',1,9007199254740991);
  if v_epoch is null or v_epoch<>p.home_epoch then return jsonb_build_object('outcome','refused','reason','stale_home_epoch'); end if;
  select * into e from atum_private.agent_home_current_executor(p_owner,p_agent);
  v_term:=atum_private.json_int(p_fence->'executorTerm',1,9007199254740991);
  if e.executor is null or v_term is null or v_term<>e.executor_term then return jsonb_build_object('outcome','refused','reason','stale_executor_term'); end if;
  v_lease:=(p_fence->>'leaseId')::uuid; if v_lease<>e.lease_id then return jsonb_build_object('outcome','refused','reason','wrong_lease'); end if;
  v_expiry:=atum_private.json_int(p_fence->'leaseExpiresAtPlatform',0,9007199254740991);
  if v_expiry is null or v_expiry<>floor(extract(epoch from e.lease_expires)*1000)::bigint
    or e.lease_expires<=clock_timestamp() then return jsonb_build_object('outcome','refused','reason','lease_expired'); end if;
  if p.location_kind<>e.location_kind or p.location_device_service_id is distinct from
      (case when e.location_kind='mac' then e.device_service else null end) then
    return jsonb_build_object('outcome','refused','reason','wrong_signer_location');
  end if;
  if not coalesce(p_signature_valid,false) then return jsonb_build_object('outcome','refused','reason','bad_signature'); end if;
  if p.location_kind='mac' then
    select * into k from atum_private.agent_home_mac_executor_keys where device_service_id=p.location_device_service_id and status='active';
    if not found or k.key_id is distinct from p_signer_key_id then
      return jsonb_build_object('outcome','refused','reason','unpinned_signer_key');
    end if;
  elsif not exists(select 1 from atum_private.cloud_controller_signing_keys
      where key_id=p_signer_key_id and state='active') then
    return jsonb_build_object('outcome','refused','reason','unpinned_signer_key');
  end if;
  v_operation_kind:=p_fence->'operation'->>'kind'; v_operation_id:=(p_fence->'operation'->>'id')::uuid;
  if p.active_move_id is not null then
    select * into m from atum_private.agent_home_moves where move_id=p.active_move_id;
    if m.status in ('draining','ready_to_commit') then
      if p_kind in ('work_admission','connector_effect','device_effect') then
        return jsonb_build_object('outcome','refused','reason','move_in_progress');
      end if;
      if p_kind='checkpoint' and (m.drain_operation_kind is distinct from v_operation_kind
          or m.drain_operation_id is distinct from v_operation_id) then
        return jsonb_build_object('outcome','refused','reason','wrong_operation');
      end if;
    end if;
  end if;
  -- Manual drains and idle/restarted checkpoints are fenced by the current executor lease and
  -- home epoch. They deliberately do not require a live invocation or routine occurrence.
  if p_kind='checkpoint' then return jsonb_build_object('outcome','accepted','reason','current_authority'); end if;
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

create function atum.agent_home_checkpoint_reserve(p_owner uuid,p_agent uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare p atum_private.agent_home_placements; c atum_private.agent_home_checkpoints; m atum_private.agent_home_moves;
  admitted jsonb; v_id uuid; v_move uuid; v_replay text;
begin
  if p_input is null or not atum_private.json_keys_exact(p_input,array['checkpointId','expectedPlacementRevision','fence','replay','signerKeyId','signatureValid'])
    or not atum_private.json_uuid(p_input->'checkpointId') then raise exception 'agent_home_invalid' using errcode='22023'; end if;
  admitted:=atum.agent_home_authority_admit(p_owner,p_agent,'checkpoint',p_input->'fence',
    p_input->>'signerKeyId',(p_input->>'signatureValid')::boolean);
  if admitted->>'outcome'<>'accepted' then return admitted; end if;
  select * into p from atum_private.agent_home_placements where owner_principal=p_owner and agent_principal=p_agent for update;
  if p.state<>'active' or exists(select 1 from atum_private.agent_home_tombstones where home_id=p.home_id) then
    raise exception 'agent_home_tombstoned' using errcode='42501'; end if;
  if p.placement_revision<>atum_private.json_int(p_input->'expectedPlacementRevision',1,9007199254740991) then
    return jsonb_build_object('outcome','stale_revision','placementRevision',p.placement_revision);
  end if;
  v_replay:=atum_private.agent_home_replay_admit(p.location_device_service_id,p_input->>'signerKeyId',p_input->'replay');
  if v_replay<>'accepted' then return jsonb_build_object('outcome','refused','reason',v_replay); end if;
  update atum_private.agent_home_checkpoints set state='failed',failure_reason='reservation_expired'
    where home_id=p.home_id and state='reserved' and reserved_at<=clock_timestamp()-interval '15 minutes';
  v_id:=(p_input->>'checkpointId')::uuid;
  select * into c from atum_private.agent_home_checkpoints where checkpoint_id=v_id;
  if found then
    if c.home_id<>p.home_id or c.generation<>p.selected_generation+1 or c.parent_generation<>p.selected_generation then
      raise exception 'agent_home_idempotency_conflict' using errcode='PT409'; end if;
    if c.state<>'reserved' then raise exception 'agent_home_checkpoint_terminal' using errcode='PT409'; end if;
    return jsonb_build_object('outcome','reserved','replayed',true,'checkpointId',c.checkpoint_id,
      'generation',c.generation,'parentGeneration',c.parent_generation,'homeEpoch',c.producing_home_epoch,
      'placementRevision',c.expected_placement_revision);
  end if;
  if exists(select 1 from atum_private.agent_home_checkpoints where home_id=p.home_id and state='reserved') then
    raise exception 'agent_home_checkpoint_busy' using errcode='PT409'; end if;
  if p.active_move_id is not null then
    select * into m from atum_private.agent_home_moves where move_id=p.active_move_id;
    if m.status in ('draining','ready_to_commit') then v_move:=m.move_id; end if;
  end if;
  insert into atum_private.agent_home_checkpoints(checkpoint_id,home_id,owner_principal,agent_principal,generation,parent_generation,
      producing_home_epoch,expected_placement_revision,move_id,state)
    values(v_id,p.home_id,p_owner,p_agent,p.selected_generation+1,p.selected_generation,p.home_epoch,p.placement_revision,v_move,'reserved') returning * into c;
  return jsonb_build_object('outcome','reserved','replayed',false,'checkpointId',c.checkpoint_id,
    'generation',c.generation,'parentGeneration',c.parent_generation,'homeEpoch',c.producing_home_epoch,
    'placementRevision',c.expected_placement_revision);
end $fn$;

create function atum.agent_home_checkpoint_commit(p_owner uuid,p_agent uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare p atum_private.agent_home_placements; c atum_private.agent_home_checkpoints; m atum_private.agent_home_moves; admitted jsonb;
  v_manifest text; v_verified boolean; v_replay text;
begin
  if p_input is null or not atum_private.json_keys_exact(p_input,
      array['checkpointId','generation','parentGeneration','expectedHomeEpoch','expectedPlacementRevision','manifestSha256','uploadVerified','fence','replay','signerKeyId','signatureValid'])
    or not atum_private.json_uuid(p_input->'checkpointId') or coalesce(p_input->>'manifestSha256','') !~ '^[a-f0-9]{64}$'
    or jsonb_typeof(p_input->'uploadVerified')<>'boolean' then raise exception 'agent_home_invalid' using errcode='22023'; end if;
  admitted:=atum.agent_home_authority_admit(p_owner,p_agent,'checkpoint',p_input->'fence',
    p_input->>'signerKeyId',(p_input->>'signatureValid')::boolean);
  if admitted->>'outcome'<>'accepted' then return admitted; end if;
  select * into p from atum_private.agent_home_placements where owner_principal=p_owner and agent_principal=p_agent for update;
  if p.state<>'active' or exists(select 1 from atum_private.agent_home_tombstones where home_id=p.home_id) then
    raise exception 'agent_home_tombstoned' using errcode='42501'; end if;
  v_replay:=atum_private.agent_home_replay_admit(p.location_device_service_id,p_input->>'signerKeyId',p_input->'replay');
  if v_replay<>'accepted' then return jsonb_build_object('outcome','refused','reason',v_replay); end if;
  select * into c from atum_private.agent_home_checkpoints where checkpoint_id=(p_input->>'checkpointId')::uuid and home_id=p.home_id for update;
  if not found then raise exception 'agent_home_checkpoint_not_found' using errcode='PT409'; end if;
  if c.state='reserved' and c.reserved_at<=clock_timestamp()-interval '15 minutes' then
    update atum_private.agent_home_checkpoints set state='failed',failure_reason='reservation_expired' where checkpoint_id=c.checkpoint_id;
    return jsonb_build_object('outcome','reservation_expired','selectedGeneration',p.selected_generation,'placementRevision',p.placement_revision);
  end if;
  v_manifest:=p_input->>'manifestSha256'; v_verified:=(p_input->>'uploadVerified')::boolean;
  if c.state='committed' then
    if c.manifest_sha256<>v_manifest or not v_verified then raise exception 'agent_home_idempotency_conflict' using errcode='PT409'; end if;
    return jsonb_build_object('outcome','already_committed','checkpointId',c.checkpoint_id,'generation',c.generation,
      'selectedGeneration',p.selected_generation,'placementRevision',p.placement_revision,'manifestSha256',c.manifest_sha256);
  end if;
  if c.state<>'reserved' or c.generation<>p.selected_generation+1 or c.parent_generation<>p.selected_generation
    or c.generation<>atum_private.json_int(p_input->'generation',1,9007199254740991)
    or c.parent_generation<>atum_private.json_int(p_input->'parentGeneration',1,9007199254740991)
    or p.home_epoch<>atum_private.json_int(p_input->'expectedHomeEpoch',1,9007199254740991)
    or p.placement_revision<>atum_private.json_int(p_input->'expectedPlacementRevision',1,9007199254740991) then
    return jsonb_build_object('outcome','stale_cas','selectedGeneration',p.selected_generation,'placementRevision',p.placement_revision);
  end if;
  if not v_verified then
    update atum_private.agent_home_checkpoints set state='failed',failure_reason='verification_failed',manifest_sha256=v_manifest where checkpoint_id=c.checkpoint_id;
    return jsonb_build_object('outcome','verification_failed','selectedGeneration',p.selected_generation,'placementRevision',p.placement_revision);
  end if;
  update atum_private.agent_home_checkpoints set state='committed',manifest_sha256=v_manifest,upload_verified=true,
    committed_at=clock_timestamp() where checkpoint_id=c.checkpoint_id returning * into c;
  update atum_private.agent_home_placements set selected_generation=c.generation,
    placement_revision=placement_revision+1,updated_at=clock_timestamp() where home_id=p.home_id returning * into p;
  if p.active_move_id is not null then
    select * into m from atum_private.agent_home_moves where move_id=p.active_move_id for update;
    if m.status='draining' and m.drain_result='quiesced' and c.move_id=m.move_id and c.reserved_at>=m.drain_acked_at then
      update atum_private.agent_home_moves set status='ready_to_commit',checkpoint_generation=c.generation
        where move_id=m.move_id;
    end if;
  end if;
  return jsonb_build_object('outcome','committed','checkpointId',c.checkpoint_id,'generation',c.generation,
    'selectedGeneration',p.selected_generation,'placementRevision',p.placement_revision,'manifestSha256',c.manifest_sha256);
end $fn$;

create function atum.agent_home_readiness_report(p_owner uuid,p_agent uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare p atum_private.agent_home_placements; e record; v_ready boolean; v_power text; v_local bigint;
  v_now timestamptz:=clock_timestamp(); v_replay text;
begin
  if p_input is null or not atum_private.json_keys_exact(p_input,array['fence','reportedAtLocal','powerState','checks','replay','signerKeyId','signatureValid'])
    or jsonb_typeof(p_input->'checks')<>'object' or not atum_private.json_keys_exact(p_input->'checks',array['homeAccessible','runtimeUsable','matrixIntakeWorking'])
    or p_input->>'powerState' not in ('awake','asleep_wakeable','asleep_not_wakeable','unknown') then
    raise exception 'agent_home_invalid' using errcode='22023';
  end if;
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
    do update set home_epoch=excluded.home_epoch,
      received_at_platform=excluded.received_at_platform,reported_at_local_ms=excluded.reported_at_local_ms,
      last_ready_at_platform=case when excluded.reachable then excluded.received_at_platform else agent_home_readiness.last_ready_at_platform end,
      reachable=excluded.reachable,power_state=excluded.power_state,home_accessible=excluded.home_accessible,
      runtime_usable=excluded.runtime_usable,matrix_intake_working=excluded.matrix_intake_working;
  return jsonb_build_object('ownerUserId',(select matrix_user from atum_private.human_matrix_users where principal=p_owner),
    'agentPrincipal',p_agent,'homeId',p.home_id,'homeEpoch',p.home_epoch,
    'receivedAtPlatform',floor(extract(epoch from v_now)*1000),'lastReadyAtPlatform',case when v_ready then floor(extract(epoch from v_now)*1000) else null end,
    'reachable',v_ready,'powerState',v_power,'basis','authenticated_agent_service_readiness');
end $fn$;

create function atum.agent_home_restore(p_owner uuid,p_agent uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare p atum_private.agent_home_placements; c atum_private.agent_home_checkpoints; v_generation bigint;
begin
  if p_input is null or not atum_private.json_keys_exact(p_input,array['homeId','sourceGeneration','observedEraseEpoch'])
    or not atum_private.json_uuid(p_input->'homeId') then raise exception 'agent_home_invalid' using errcode='22023'; end if;
  select * into p from atum_private.agent_home_placements where owner_principal=p_owner and agent_principal=p_agent and home_id=(p_input->>'homeId')::uuid for share;
  if not found or p.state<>'active' or exists(select 1 from atum_private.agent_home_tombstones where home_id=p.home_id)
    or atum_private.json_int(p_input->'observedEraseEpoch',0,9007199254740991)<>p.erase_epoch then
    raise exception 'agent_home_tombstoned' using errcode='42501'; end if;
  v_generation:=atum_private.json_int(p_input->'sourceGeneration',1,9007199254740991);
  select * into c from atum_private.agent_home_checkpoints where home_id=p.home_id and generation=v_generation and state in ('genesis','committed') for share;
  if not found or v_generation<p.rollback_floor_generation or v_generation>p.selected_generation then
    raise exception 'agent_home_restore_refused' using errcode='42501'; end if;
  return jsonb_build_object('ownerUserId',(select matrix_user from atum_private.human_matrix_users where principal=p_owner),
    'agentPrincipal',p_agent,'homeId',p.home_id,'sourceGeneration',v_generation,'checkedEraseEpoch',p.erase_epoch,
    'browserSessionsOnRestore','excluded','freshBrowserSignInRequired',true);
end $fn$;

create function atum.agent_home_erase(p_owner uuid,p_agent uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare p atum_private.agent_home_placements; t atum_private.agent_home_tombstones; v_erasure uuid; v_epoch bigint;
  v_locations jsonb; v_status text;
begin
  if p_input is null or not atum_private.json_keys_exact(p_input,array['erasureId','homeId','expectedPlacementRevision','locations'])
    or not atum_private.json_uuid(p_input->'erasureId') or not atum_private.json_uuid(p_input->'homeId')
    or jsonb_typeof(p_input->'locations')<>'array' or jsonb_array_length(p_input->'locations')<1
    or jsonb_array_length(p_input->'locations')>32 then raise exception 'agent_home_invalid' using errcode='22023'; end if;
  select * into p from atum_private.agent_home_placements where owner_principal=p_owner and agent_principal=p_agent and home_id=(p_input->>'homeId')::uuid for update;
  if not found then raise exception 'agent_home_denied' using errcode='42501'; end if;
  v_erasure:=(p_input->>'erasureId')::uuid;
  select * into t from atum_private.agent_home_tombstones where home_id=p.home_id;
  if found then
    if t.erasure_id<>v_erasure then raise exception 'agent_home_idempotency_conflict' using errcode='PT409'; end if;
    return jsonb_build_object('erasureId',t.erasure_id,'homeId',t.home_id,'eraseEpoch',t.erase_epoch,
      'requestedLocations',t.requested_locations,'erasedLocations',t.erased_locations,'status',t.status,
      'committedAtPlatform',floor(extract(epoch from t.committed_at)*1000));
  end if;
  if p.placement_revision<>atum_private.json_int(p_input->'expectedPlacementRevision',1,9007199254740991) then
    raise exception 'agent_home_stale_cas' using errcode='PT409'; end if;
  v_locations:=p_input->'locations'; v_epoch:=p.erase_epoch+1;
  v_status:=case when exists(select 1 from jsonb_array_elements(v_locations) x
    where x->>'kind'='mac' and not exists(select 1 from atum_private.agent_home_readiness r
      where r.home_id=p.home_id and r.location_kind='mac' and r.location_device_service_id=(x->>'deviceServiceId')::uuid
        and r.reachable and r.received_at_platform>clock_timestamp()-interval '2 minutes')) then 'pending_offline' else 'complete' end;
  insert into atum_private.agent_home_tombstones(home_id,erasure_id,owner_principal,agent_principal,erase_epoch,
      requested_locations,erased_locations,status)
    values(p.home_id,v_erasure,p_owner,p_agent,v_epoch,v_locations,
      case when v_status='complete' then v_locations else '[]'::jsonb end,v_status) returning * into t;
  update atum_private.agent_home_moves set status='aborted',abort_reason='owner_cancelled',terminal_at=clock_timestamp()
    where move_id=p.active_move_id and status in ('requested','draining','ready_to_commit');
  update atum_private.agent_home_checkpoints set state='failed',failure_reason='stale_epoch'
    where home_id=p.home_id and state='reserved';
  update atum_private.agent_home_placements set state='erased',erase_epoch=v_epoch,active_move_id=null,updated_at=clock_timestamp()
    where home_id=p.home_id;
  update atum_private.agent_home_publication_outbox set state='refused',refusal_reason='stale_authority',updated_at=clock_timestamp()
    where home_id=p.home_id and state in ('queued','admitted');
  return jsonb_build_object('erasureId',t.erasure_id,'homeId',t.home_id,'eraseEpoch',t.erase_epoch,
    'requestedLocations',t.requested_locations,'erasedLocations',t.erased_locations,'status',t.status,
    'committedAtPlatform',floor(extract(epoch from t.committed_at)*1000));
end $fn$;

create function atum.agent_home_publication_enqueue(p_owner uuid,p_agent uuid,p_input jsonb,
  p_signer_key_id text,p_signature_valid boolean) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare p atum_private.agent_home_placements; o atum_private.agent_home_publication_outbox; admitted jsonb;
begin
  if p_input is null or not atum_private.json_keys_exact(p_input,
      array['fence','expectedPlacementRevision','moveSerializationRevision','outboxId','roomId','transactionId','payloadSha256'])
    or not atum_private.json_uuid(p_input->'outboxId') or coalesce(p_input->>'roomId','') !~ '^![!-~]+$'
    or length(p_input->>'roomId')>1024 or length(coalesce(p_input->>'transactionId','')) not between 1 and 255
    or coalesce(p_input->>'payloadSha256','') !~ '^[a-f0-9]{64}$' then raise exception 'agent_home_invalid' using errcode='22023'; end if;
  admitted:=atum.agent_home_authority_admit(p_owner,p_agent,'matrix_publication',p_input->'fence',p_signer_key_id,p_signature_valid);
  if admitted->>'outcome'<>'accepted' then return jsonb_build_object('outcome','refused','reason','stale_authority'); end if;
  select * into p from atum_private.agent_home_placements where owner_principal=p_owner and agent_principal=p_agent for update;
  if p.active_move_id is not null then return jsonb_build_object('outcome','refused','reason','move_in_progress'); end if;
  if p.placement_revision<>atum_private.json_int(p_input->'expectedPlacementRevision',1,9007199254740991)
    or p.placement_revision<>atum_private.json_int(p_input->'moveSerializationRevision',1,9007199254740991) then
    return jsonb_build_object('outcome','refused','reason','stale_authority'); end if;
  select * into o from atum_private.agent_home_publication_outbox where outbox_id=(p_input->>'outboxId')::uuid;
  if found then
    if o.agent_principal<>p_agent or o.transaction_id<>p_input->>'transactionId' or o.payload_sha256<>p_input->>'payloadSha256' then
      raise exception 'agent_home_idempotency_conflict' using errcode='PT409'; end if;
  else
    insert into atum_private.agent_home_publication_outbox(outbox_id,home_id,owner_principal,agent_principal,home_epoch,
      executor_term,lease_id,operation_kind,operation_id,placement_revision,room_id,transaction_id,payload_sha256)
    values((p_input->>'outboxId')::uuid,p.home_id,p_owner,p_agent,(p_input->'fence'->>'homeEpoch')::bigint,
      (p_input->'fence'->>'executorTerm')::bigint,(p_input->'fence'->>'leaseId')::uuid,
      p_input->'fence'->'operation'->>'kind',(p_input->'fence'->'operation'->>'id')::uuid,p.placement_revision,
      p_input->>'roomId',p_input->>'transactionId',p_input->>'payloadSha256') returning * into o;
  end if;
  return jsonb_build_object('outboxId',o.outbox_id,'fence',p_input->'fence','moveSerializationRevision',o.placement_revision,
    'state',o.state,'eventId',o.event_id,'reason',o.refusal_reason);
end $fn$;

create function atum.agent_home_mac_executor_key(p_owner uuid,p_device_service uuid,p_key_id text) returns jsonb
language sql stable security definer set search_path=pg_catalog,pg_temp as $fn$
  select jsonb_build_object('deviceServiceId',k.device_service_id,'keyEpoch',k.key_epoch,'keyId',k.key_id,
    'publicKey',atum_private.b64u(k.public_key),'status',k.status,
    'activatedAtPlatform',floor(extract(epoch from k.activated_at)*1000),'retiredAtPlatform',
      case when k.retired_at is null then null else floor(extract(epoch from k.retired_at)*1000) end)
  from atum_private.agent_home_mac_executor_keys k join atum_private.device_services d on d.device_service_id=k.device_service_id
  where d.owner_principal=p_owner and k.device_service_id=p_device_service and k.key_id=p_key_id and k.status='active'
$fn$;

revoke all on function
  atum_private.agent_home_location(text,uuid),
  atum_private.agent_home_move_json(atum_private.agent_home_moves),
  atum_private.agent_home_placement_json(atum_private.agent_home_placements),
  atum_private.agent_home_owned(uuid,uuid),
  atum_private.agent_home_current_executor(uuid,uuid),
  atum_private.agent_home_replay_admit(uuid,text,jsonb),
  atum_private.agent_home_ensure(uuid,uuid)
  from public,anon,authenticated,service_role;

revoke all on function
  atum.matrix_agent_home_read(uuid,uuid),
  atum.agent_home_move_request(uuid,uuid,jsonb),
  atum.agent_home_move_drain_ack(uuid,uuid,jsonb),
  atum.agent_home_move_commit(uuid,uuid,jsonb),
  atum.agent_home_move_abort(uuid,uuid,jsonb),
  atum.agent_home_move_supersede(uuid,uuid,jsonb),
  atum.agent_home_authority_admit(uuid,uuid,text,jsonb,text,boolean),
  atum.agent_home_checkpoint_reserve(uuid,uuid,jsonb),
  atum.agent_home_checkpoint_commit(uuid,uuid,jsonb),
  atum.agent_home_readiness_report(uuid,uuid,jsonb),
  atum.agent_home_restore(uuid,uuid,jsonb),
  atum.agent_home_erase(uuid,uuid,jsonb),
  atum.agent_home_publication_enqueue(uuid,uuid,jsonb,text,boolean),
  atum.agent_home_mac_executor_key(uuid,uuid,text)
  from public,anon,authenticated,service_role;
grant execute on function
  atum.matrix_agent_home_read(uuid,uuid),
  atum.agent_home_move_request(uuid,uuid,jsonb),
  atum.agent_home_move_drain_ack(uuid,uuid,jsonb),
  atum.agent_home_move_commit(uuid,uuid,jsonb),
  atum.agent_home_move_abort(uuid,uuid,jsonb),
  atum.agent_home_move_supersede(uuid,uuid,jsonb),
  atum.agent_home_authority_admit(uuid,uuid,text,jsonb,text,boolean),
  atum.agent_home_checkpoint_reserve(uuid,uuid,jsonb),
  atum.agent_home_checkpoint_commit(uuid,uuid,jsonb),
  atum.agent_home_readiness_report(uuid,uuid,jsonb),
  atum.agent_home_restore(uuid,uuid,jsonb),
  atum.agent_home_erase(uuid,uuid,jsonb),
  atum.agent_home_publication_enqueue(uuid,uuid,jsonb,text,boolean),
  atum.agent_home_mac_executor_key(uuid,uuid,text)
  to service_role;

commit;
