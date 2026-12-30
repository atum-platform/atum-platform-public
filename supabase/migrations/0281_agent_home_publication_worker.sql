-- Agent home 2.1 publication worker authority.
--
-- A signed executor publication is persisted with its exact Matrix event bytes, claimed by a
-- short server-side lease and moved to `sending` only after one final home-epoch, executor-lease
-- and signing-key check. The placement lock orders that transition against move/erase: a live send
-- blocks placement change, while retries reuse one transaction_id on one pinned Matrix device.
--
-- Rollback: supabase/rollbacks/0281_agent_home_publication_worker.down.sql.
begin;
set local lock_timeout = '10s';

do $guard$
begin
  if to_regclass('atum_private.agent_home_publication_payloads') is not null
    or to_regclass('atum_private.agent_home_publication_publishers') is not null then
    raise exception '0281 apply refused: publication worker schema already exists';
  end if;
  if to_regclass('atum_private.agent_home_publication_outbox') is null
    or to_regclass('atum_private.agent_home_placements') is null
    or to_regclass('atum_private.agent_home_tombstones') is null
    or to_regprocedure('atum.agent_home_publication_enqueue(uuid,uuid,jsonb,text,boolean)') is null
    or to_regprocedure('atum.matrix_agent_executor_begin(uuid,uuid,uuid,text)') is null
    or to_regprocedure('atum.matrix_executor_finish(uuid,uuid,uuid,text,timestamp with time zone)') is null then
    raise exception '0281 refused: apply 0146 and 0280 first';
  end if;
end $guard$;

alter table atum_private.agent_home_publication_outbox
  add column lease_token uuid,
  add column lease_owner text check (lease_owner ~ '^[A-Za-z0-9_.:-]{1,128}$'),
  add column lease_expires_at timestamptz,
  add column attempt_count integer not null default 0 check (attempt_count between 0 and 1000000),
  add column next_attempt_at timestamptz not null default clock_timestamp(),
  add column published_at timestamptz,
  add column last_failure text check (last_failure in ('matrix_retryable','matrix_permanent','effect_unknown')),
  add column part_index integer not null default 0 check (part_index between 0 and 1023),
  add column part_count integer not null default 1 check (part_count between 1 and 1024),
  add column signer_key_id text check (signer_key_id ~ '^[A-Za-z0-9_-]{43}$'),
  add constraint agent_home_publication_lease_shape check (
    (lease_token is null and lease_owner is null and lease_expires_at is null)
    or (lease_token is not null and lease_owner is not null and lease_expires_at is not null)
  ),
  add constraint agent_home_publication_published_at_shape check ((state='published')=(published_at is not null));
alter table atum_private.agent_home_publication_outbox
  drop constraint agent_home_publication_outbox_state_check,
  add constraint agent_home_publication_outbox_state_check
    check (state in ('queued','admitted','sending','published','refused','uncertain','partial')),
  add constraint agent_home_publication_part_shape check (part_index<part_count);

create table atum_private.agent_home_publication_payloads (
  outbox_id uuid primary key references atum_private.agent_home_publication_outbox(outbox_id) on delete restrict,
  event_type text not null check (event_type in ('m.room.message','m.room.encrypted')),
  payload_bytes bytea not null check (octet_length(payload_bytes) between 2 and 131072),
  payload_sha256 text not null check (payload_sha256 ~ '^[a-f0-9]{64}$'),
  created_at timestamptz not null default clock_timestamp(),
  check (encode(extensions.digest(payload_bytes,'sha256'),'hex')=payload_sha256)
);

-- 0280 could admit only the signed frame, not the exact event bytes. Such rows cannot be safely
-- published by this worker and must not remain claimable after 0281 is applied.
update atum_private.agent_home_publication_outbox set state='refused',refusal_reason='matrix_error',
  updated_at=clock_timestamp() where state in ('queued','admitted','sending');

-- The worker receives a fresh, short MAS token on every sweep and never persists it. The pinned
-- Matrix device keeps Synapse transaction-id dedupe stable; only a session id awaiting revocation
-- may survive a sweep.
create table atum_private.agent_home_publication_publishers (
  agent_principal uuid primary key references atum.principals(id) on delete restrict,
  owner_principal uuid not null references atum.principals(id) on delete restrict,
  publisher_id uuid not null unique,
  device_id text not null check (device_id ~ '^[!-~]{1,255}$'),
  session_id text check (session_id ~ '^[A-Za-z0-9]{1,255}$'),
  created_at timestamptz not null default clock_timestamp(),
  unique(owner_principal,agent_principal)
);

create unique index agent_home_publication_part_once
  on atum_private.agent_home_publication_outbox(
    agent_principal,operation_kind,operation_id,home_epoch,part_index
  ) where state in ('queued','admitted','sending','published');

create index agent_home_publication_claimable
  on atum_private.agent_home_publication_outbox(next_attempt_at,created_at,outbox_id)
  where state in ('queued','admitted','sending');

alter table atum_private.agent_home_publication_payloads enable row level security;
alter table atum_private.agent_home_publication_publishers enable row level security;
revoke all on atum_private.agent_home_publication_payloads,
  atum_private.agent_home_publication_publishers
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

-- The transport envelope carries the frozen matrix.publication.enqueue frame plus exact event
-- bytes. The frame signs payloadSha256; SQL verifies those bytes before making the row claimable.
create function atum.agent_home_publication_enqueue(
  p_owner uuid,
  p_agent uuid,
  p_input jsonb,
  p_signer_key_id text,
  p_signature_valid boolean,
  p_event_type text,
  p_payload_base64 text,
  p_part_index integer,
  p_part_count integer
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare receipt jsonb; o atum_private.agent_home_publication_outbox;
  p atum_private.agent_home_placements; existing atum_private.agent_home_publication_payloads;
  v_payload bytea; v_json jsonb; v_replay text; v_had_payload boolean; v_base jsonb;
begin
  if p_input is null or not atum_private.json_keys_exact(p_input,
      array['fence','expectedPlacementRevision','moveSerializationRevision','outboxId','roomId',
        'transactionId','payloadSha256','replay'])
    or p_event_type not in ('m.room.message','m.room.encrypted')
    or p_payload_base64 is null or length(p_payload_base64) not between 4 and 174764
    or p_payload_base64 !~ '^[A-Za-z0-9+/]*={0,2}$'
    or p_part_index not between 0 and 1023 or p_part_count not between 1 and 1024
    or p_part_index>=p_part_count then
    raise exception 'agent_home_invalid' using errcode='22023';
  end if;
  begin
    v_payload:=decode(p_payload_base64,'base64');
    v_json:=convert_from(v_payload,'UTF8')::jsonb;
  exception when others then
    raise exception 'agent_home_invalid' using errcode='22023';
  end;
  if octet_length(v_payload) not between 2 and 131072 or jsonb_typeof(v_json)<>'object'
    or encode(extensions.digest(v_payload,'sha256'),'hex') is distinct from p_input->>'payloadSha256' then
    raise exception 'agent_home_invalid' using errcode='22023';
  end if;

  v_base:=p_input-'replay';
  receipt:=atum.agent_home_publication_enqueue(
    p_owner,p_agent,v_base,p_signer_key_id,p_signature_valid
  );
  if receipt->>'state'='refused' then return receipt; end if;

  select * into o from atum_private.agent_home_publication_outbox
    where outbox_id=(v_base->>'outboxId')::uuid for update;
  if not found or o.owner_principal<>p_owner or o.agent_principal<>p_agent
    or o.payload_sha256<>v_base->>'payloadSha256' then
    raise exception 'agent_home_idempotency_conflict' using errcode='PT409';
  end if;
  select exists(select 1 from atum_private.agent_home_publication_payloads prior
    where prior.outbox_id=o.outbox_id) into v_had_payload;

  select * into p from atum_private.agent_home_placements
    where home_id=o.home_id and owner_principal=p_owner and agent_principal=p_agent for update;
  v_replay:=atum_private.agent_home_replay_admit(
    p.location_device_service_id,p_signer_key_id,p_input->'replay'
  );
  if v_replay<>'accepted' then
    if not v_had_payload and o.state in ('queued','admitted') then
      update atum_private.agent_home_publication_outbox set state='refused',
        refusal_reason='stale_authority',updated_at=clock_timestamp()
        where outbox_id=o.outbox_id;
    end if;
    return jsonb_build_object('outcome','refused','reason',v_replay);
  end if;

  if o.state='published' then return receipt; end if;
  if o.state in ('refused','uncertain','partial') then
    return receipt||jsonb_build_object('state','refused','eventId',null,
      'reason',coalesce(o.refusal_reason,'matrix_error'));
  end if;

  if not v_had_payload and (select count(*) from atum_private.agent_home_publication_outbox queued
      where queued.agent_principal=p_agent and queued.state in ('queued','admitted','sending'))>500 then
    raise exception 'agent_home_publication_queue_full' using errcode='PT429',detail='60';
  end if;
  if exists(select 1 from atum_private.agent_home_publication_outbox sibling
      where sibling.agent_principal=o.agent_principal and sibling.operation_kind=o.operation_kind
        and sibling.operation_id=o.operation_id and sibling.outbox_id<>o.outbox_id
        and (sibling.home_epoch<>o.home_epoch or sibling.part_count<>p_part_count
          or sibling.part_index=p_part_index)) then
    raise exception 'agent_home_idempotency_conflict' using errcode='PT409';
  end if;
  if v_had_payload and (o.part_index<>p_part_index or o.part_count<>p_part_count
      or o.signer_key_id is distinct from p_signer_key_id) then
    raise exception 'agent_home_idempotency_conflict' using errcode='PT409';
  end if;
  update atum_private.agent_home_publication_outbox set
    part_index=p_part_index,part_count=p_part_count,signer_key_id=p_signer_key_id
    where outbox_id=o.outbox_id returning * into o;
  select * into existing from atum_private.agent_home_publication_payloads where outbox_id=o.outbox_id;
  if found then
    if existing.event_type<>p_event_type or existing.payload_sha256<>o.payload_sha256
      or existing.payload_bytes<>v_payload then
      raise exception 'agent_home_idempotency_conflict' using errcode='PT409';
    end if;
  else
    insert into atum_private.agent_home_publication_payloads(outbox_id,event_type,payload_bytes,payload_sha256)
      values(o.outbox_id,p_event_type,v_payload,o.payload_sha256);
  end if;
  if exists(select 1 from atum_private.agent_home_publication_outbox terminal
      where terminal.agent_principal=o.agent_principal and terminal.operation_kind=o.operation_kind
        and terminal.operation_id=o.operation_id and terminal.outbox_id<>o.outbox_id
        and terminal.state in ('refused','uncertain','partial')) then
    update atum_private.agent_home_publication_outbox set state='partial',refusal_reason='matrix_error',
      lease_token=null,lease_owner=null,lease_expires_at=null,updated_at=clock_timestamp()
      where outbox_id=o.outbox_id;
    delete from atum_private.agent_home_publication_payloads where outbox_id=o.outbox_id;
    return receipt||jsonb_build_object('state','refused','eventId',null,'reason','matrix_error');
  end if;
  return receipt||jsonb_build_object('state',o.state,'eventId',o.event_id,'reason',o.refusal_reason);
end $fn$;

create function atum.agent_home_publication_publisher_binding(
  p_owner uuid,
  p_agent uuid,
  p_publisher uuid
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare publisher atum_private.agent_home_publication_publishers; agent atum.matrix_agents;
begin
  select * into publisher from atum_private.agent_home_publication_publishers
    where owner_principal=p_owner and agent_principal=p_agent and publisher_id=p_publisher for share;
  if not found or not atum_private.agent_home_owned(p_owner,p_agent) then
    raise exception 'agent_home_denied' using errcode='42501';
  end if;
  select * into agent from atum.matrix_agents
    where owner=p_owner and principal=p_agent and app_id is null for share;
  if not found then raise exception 'agent_home_denied' using errcode='42501'; end if;
  return jsonb_build_object('issuer',agent.issuer,'masUser',agent.mas_user,
    'agentPrincipal',p_agent,'publisherId',publisher.publisher_id,
    'deviceId',publisher.device_id,'sessionId',publisher.session_id);
end $fn$;

create function atum.agent_home_publication_publisher_session(
  p_owner uuid,
  p_agent uuid,
  p_publisher uuid,
  p_session text
) returns boolean
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare publisher atum_private.agent_home_publication_publishers;
begin
  if p_session is null or p_session !~ '^[A-Za-z0-9]{1,255}$' then
    raise exception 'agent_home_invalid' using errcode='22023';
  end if;
  select * into publisher from atum_private.agent_home_publication_publishers
    where owner_principal=p_owner and agent_principal=p_agent and publisher_id=p_publisher for update;
  if not found then raise exception 'agent_home_denied' using errcode='42501'; end if;
  if publisher.session_id is not null and publisher.session_id<>p_session then
    raise exception 'agent_home_publication_session_busy' using errcode='PT409';
  end if;
  update atum_private.agent_home_publication_publishers set session_id=p_session
    where agent_principal=p_agent;
  return true;
end $fn$;

create function atum.agent_home_publication_publisher_session_clear(
  p_owner uuid,
  p_agent uuid,
  p_publisher uuid,
  p_session text
) returns boolean
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
begin
  if p_session is null or p_session !~ '^[A-Za-z0-9]{1,255}$' then
    raise exception 'agent_home_invalid' using errcode='22023';
  end if;
  update atum_private.agent_home_publication_publishers set session_id=null
    where owner_principal=p_owner and agent_principal=p_agent and publisher_id=p_publisher
      and session_id=p_session;
  return found;
end $fn$;

create function atum.agent_home_publication_claim(
  p_worker text,
  p_limit integer default 8,
  p_lease_seconds integer default 45
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare p atum_private.agent_home_placements; o atum_private.agent_home_publication_outbox;
  e record; v_rows jsonb:='[]'::jsonb; v_count integer:=0; v_token uuid;
  v_publisher uuid; v_device text; v_reason text;
begin
  if p_worker is null or p_worker !~ '^[A-Za-z0-9_.:-]{1,128}$'
    or p_limit not between 1 and 32 or p_lease_seconds not between 15 and 300 then
    raise exception 'agent_home_invalid' using errcode='22023';
  end if;

  -- Placement before outbox is the same lock order as move commit. SKIP LOCKED lets another
  -- worker continue with a different home instead of waiting on the one currently serialized.
  for p in
    select placement.* from atum_private.agent_home_placements placement
    where exists (
      select 1 from atum_private.agent_home_publication_outbox candidate
      join atum_private.agent_home_publication_payloads payload using(outbox_id)
      where candidate.home_id=placement.home_id
        and candidate.state in ('queued','admitted','sending')
        and (
          candidate.state in ('queued','admitted') and (
            candidate.created_at<=clock_timestamp()-interval '24 hours' or candidate.attempt_count>=12
          )
          or candidate.state='sending' and (
            candidate.created_at<=clock_timestamp()-interval '60 minutes' or candidate.attempt_count>=12
          )
          or candidate.attempt_count<12 and candidate.next_attempt_at<=clock_timestamp()
            and (candidate.lease_expires_at is null or candidate.lease_expires_at<=clock_timestamp())
        )
    )
    and not exists(
      select 1 from atum_private.agent_home_publication_outbox active_lease
      where active_lease.home_id=placement.home_id and active_lease.lease_expires_at>clock_timestamp()
    )
    order by (
      select min(candidate.next_attempt_at) from atum_private.agent_home_publication_outbox candidate
      where candidate.home_id=placement.home_id and candidate.state in ('queued','admitted','sending')
    ),placement.home_id
    for update skip locked
  loop
    for o in
      select candidate.* from atum_private.agent_home_publication_outbox candidate
      join atum_private.agent_home_publication_payloads payload using(outbox_id)
      where candidate.home_id=p.home_id
        and candidate.state in ('queued','admitted','sending')
        and (
          candidate.state in ('queued','admitted') and (
            candidate.created_at<=clock_timestamp()-interval '24 hours' or candidate.attempt_count>=12
          )
          or candidate.state='sending' and (
            candidate.created_at<=clock_timestamp()-interval '60 minutes' or candidate.attempt_count>=12
          )
          or candidate.attempt_count<12 and candidate.next_attempt_at<=clock_timestamp()
            and (candidate.lease_expires_at is null or candidate.lease_expires_at<=clock_timestamp())
        )
      order by candidate.created_at,candidate.outbox_id
      for update of candidate skip locked
    loop
      if o.state in ('queued','admitted') and
          (o.created_at<=clock_timestamp()-interval '24 hours' or o.attempt_count>=12) then
        update atum_private.agent_home_publication_outbox set state='refused',refusal_reason='matrix_error',
          last_failure='matrix_permanent',lease_token=null,lease_owner=null,lease_expires_at=null,
          updated_at=clock_timestamp() where outbox_id=o.outbox_id;
        delete from atum_private.agent_home_publication_payloads where outbox_id=o.outbox_id;
        continue;
      end if;
      if o.state='sending' and o.created_at<=clock_timestamp()-interval '60 minutes' then
        update atum_private.agent_home_publication_outbox set state='uncertain',refusal_reason='effect_unknown',
          last_failure='effect_unknown',lease_token=null,lease_owner=null,lease_expires_at=null,
          updated_at=clock_timestamp() where outbox_id=o.outbox_id;
        delete from atum_private.agent_home_publication_payloads where outbox_id=o.outbox_id;
        continue;
      end if;
      if o.state='sending' and o.attempt_count>=12 then
        update atum_private.agent_home_publication_outbox set
          next_attempt_at=greatest(next_attempt_at,created_at+interval '60 minutes'),
          lease_token=null,lease_owner=null,lease_expires_at=null,updated_at=clock_timestamp()
          where outbox_id=o.outbox_id;
        continue;
      end if;
      exit when v_count>=p_limit;
      v_reason:=case
        when p.state<>'active' or exists(select 1 from atum_private.agent_home_tombstones t where t.home_id=p.home_id)
          or p.home_epoch<>o.home_epoch then 'stale_authority'
        when p.active_move_id is not null then 'move_in_progress'
        else null end;
      if v_reason is not null then
        update atum_private.agent_home_publication_outbox set
          state='refused',refusal_reason=v_reason,last_failure=null,
          lease_token=null,lease_owner=null,lease_expires_at=null,updated_at=clock_timestamp()
          where outbox_id=o.outbox_id;
        delete from atum_private.agent_home_publication_payloads where outbox_id=o.outbox_id;
        continue;
      end if;
      select * into e from atum_private.agent_home_current_executor(o.owner_principal,o.agent_principal);
      v_device:=e.device;
      if v_device is null then
        select x.device into v_device from atum.matrix_executors x
          where x.owner=o.owner_principal and x.agent=o.agent_principal
          order by (x.state in ('active','rotating')) desc,x.updated_at desc,x.id limit 1;
      end if;
      v_device:=coalesce(v_device,upper('ATUM_HOME_PUBLISHER_'||replace(gen_random_uuid()::text,'-','')));
      insert into atum_private.agent_home_publication_publishers(
          agent_principal,owner_principal,publisher_id,device_id)
        values(o.agent_principal,o.owner_principal,gen_random_uuid(),v_device)
        on conflict(agent_principal) do nothing;
      select publisher_id,device_id into v_publisher,v_device from atum_private.agent_home_publication_publishers
        where agent_principal=o.agent_principal and owner_principal=o.owner_principal;
      if v_publisher is null then raise exception 'agent_home_denied' using errcode='42501'; end if;
      v_token:=gen_random_uuid();
      update atum_private.agent_home_publication_outbox set
        state=case when state='queued' then 'admitted' else state end,
        lease_token=v_token,lease_owner=p_worker,
        lease_expires_at=clock_timestamp()+make_interval(secs=>p_lease_seconds),
        attempt_count=attempt_count+1,last_failure=null,updated_at=clock_timestamp()
        where outbox_id=o.outbox_id returning * into o;
      v_rows:=v_rows||jsonb_build_array(jsonb_build_object(
        'outboxId',o.outbox_id,'ownerPrincipal',o.owner_principal,'agentPrincipal',o.agent_principal,
        'homeEpoch',o.home_epoch,'placementRevision',o.placement_revision,
        'transactionId',o.transaction_id,'leaseToken',v_token,'publisherId',v_publisher,
        'publisherDeviceId',v_device,
        'attempt',o.attempt_count,'state',o.state
      ));
      v_count:=v_count+1;
    end loop;
    exit when v_count>=p_limit;
  end loop;
  return jsonb_build_object('rows',v_rows);
end $fn$;

-- Renew the worker lease and cross admitted -> sending under the placement lock. This is the
-- worker's mandatory final check immediately before the Matrix Client-Server PUT.
create function atum.agent_home_publication_lease(
  p_outbox uuid,
  p_worker text,
  p_lease uuid,
  p_lease_seconds integer default 45
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare v_home uuid; p atum_private.agent_home_placements; o atum_private.agent_home_publication_outbox;
  payload atum_private.agent_home_publication_payloads; publisher atum_private.agent_home_publication_publishers;
  e record; v_reason text;
begin
  if p_outbox is null or p_lease is null or p_worker is null or p_worker !~ '^[A-Za-z0-9_.:-]{1,128}$'
    or p_lease_seconds not between 15 and 300 then raise exception 'agent_home_invalid' using errcode='22023'; end if;
  select home_id into v_home from atum_private.agent_home_publication_outbox where outbox_id=p_outbox;
  if v_home is null then raise exception 'agent_home_publication_not_found' using errcode='PT404'; end if;
  select * into p from atum_private.agent_home_placements where home_id=v_home for update;
  select * into o from atum_private.agent_home_publication_outbox where outbox_id=p_outbox for update;
  if o.state in ('refused','partial') and o.lease_token is not distinct from p_lease
    and o.lease_owner is not distinct from p_worker then
    update atum_private.agent_home_publication_outbox set lease_token=null,lease_owner=null,lease_expires_at=null,
      updated_at=clock_timestamp() where outbox_id=o.outbox_id;
    return jsonb_build_object('outcome','refused','reason',coalesce(o.refusal_reason,'matrix_error'));
  end if;
  if o.lease_token is distinct from p_lease or o.lease_owner is distinct from p_worker
    or o.lease_expires_at is null or o.lease_expires_at<=clock_timestamp()
    or o.state not in ('admitted','sending') then
    raise exception 'agent_home_publication_lease_lost' using errcode='PT409';
  end if;
  v_reason:=case
    when p.state<>'active' or exists(select 1 from atum_private.agent_home_tombstones t where t.home_id=p.home_id)
      or p.home_epoch<>o.home_epoch then 'stale_authority'
    when p.active_move_id is not null then 'move_in_progress'
    else null end;
  if v_reason is null then
    select * into e from atum_private.agent_home_current_executor(o.owner_principal,o.agent_principal);
    if e.executor is null or e.executor_term is distinct from o.executor_term
      or e.lease_id is distinct from o.lease_id
      or e.location_kind<>p.location_kind
      or e.device_service is distinct from
        (case when p.location_kind='mac' then p.location_device_service_id else null end) then
      v_reason:='stale_authority';
    elsif p.location_kind='mac' and not exists(
      select 1 from atum_private.agent_home_mac_executor_keys key
      where key.device_service_id=p.location_device_service_id
        and key.key_id=o.signer_key_id and key.status='active'
    ) then
      v_reason:='stale_authority';
    end if;
  end if;
  if v_reason is not null then
    update atum_private.agent_home_publication_outbox set
      state='refused',refusal_reason=v_reason,last_failure=null,
      lease_token=null,lease_owner=null,lease_expires_at=null,updated_at=clock_timestamp()
      where outbox_id=o.outbox_id;
    delete from atum_private.agent_home_publication_payloads where outbox_id=o.outbox_id;
    return jsonb_build_object('outcome','refused','reason',v_reason);
  end if;
  select * into payload from atum_private.agent_home_publication_payloads where outbox_id=o.outbox_id;
  select * into publisher from atum_private.agent_home_publication_publishers
    where agent_principal=o.agent_principal and owner_principal=o.owner_principal;
  if payload.outbox_id is null or publisher.agent_principal is null then
    raise exception 'agent_home_publication_payload_missing' using errcode='PT409';
  end if;
  update atum_private.agent_home_publication_outbox set state='sending',
    lease_expires_at=clock_timestamp()+make_interval(secs=>p_lease_seconds),updated_at=clock_timestamp()
    where outbox_id=o.outbox_id returning * into o;
  return jsonb_build_object('outcome','sending','outboxId',o.outbox_id,
    'ownerPrincipal',o.owner_principal,'agentPrincipal',o.agent_principal,
    'homeEpoch',o.home_epoch,'placementRevision',o.placement_revision,
    'roomId',o.room_id,'transactionId',o.transaction_id,'payloadSha256',o.payload_sha256,
    'eventType',payload.event_type,'payloadBase64',encode(payload.payload_bytes,'base64'),
    'publisherId',publisher.publisher_id,'publisherDeviceId',publisher.device_id,
    'leaseToken',o.lease_token);
end $fn$;

create function atum_private.agent_home_publication_apply_receipt(
  p_owner uuid,
  p_agent uuid,
  p_kind text,
  p_operation uuid
) returns boolean
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare v_event text; v_part_count integer; v_applied boolean:=false;
begin
  select max(part_count),max(event_id) filter(where part_index=part_count-1)
    into v_part_count,v_event
    from atum_private.agent_home_publication_outbox part
    where part.owner_principal=p_owner and part.agent_principal=p_agent
      and part.operation_kind=p_kind and part.operation_id=p_operation
    having count(*)=max(part_count)
      and min(part_count)=max(part_count)
      and count(distinct part_index)=max(part_count)
      and min(home_epoch)=max(home_epoch)
      and bool_and(state='published');
  if v_part_count is null or v_event is null then return false; end if;
  if p_kind='invocation' then
    update atum.matrix_invocations set published_event=coalesce(published_event,v_event)
      where fence=p_operation and owner=p_owner and agent=p_agent and state='completed'
        and (published_event is null or published_event=v_event);
    v_applied:=found;
  elsif p_kind='job' then
    update atum_private.cloud_occurrences set published_event=coalesce(published_event,v_event),
      updated_at=clock_timestamp()
      where id=p_operation and owner=p_owner and agent=p_agent and state='completed'
        and (published_event is null or published_event=v_event);
    v_applied:=found;
  end if;
  return v_applied;
end $fn$;

create function atum.agent_home_publication_complete(
  p_outbox uuid,
  p_worker text,
  p_lease uuid,
  p_event_id text
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare o atum_private.agent_home_publication_outbox;
begin
  if p_outbox is null or p_lease is null or p_worker is null or p_worker !~ '^[A-Za-z0-9_.:-]{1,128}$'
    or p_event_id is null or p_event_id !~ '^\$[!-~]+$' or length(p_event_id)>1024 then
    raise exception 'agent_home_invalid' using errcode='22023';
  end if;
  select * into o from atum_private.agent_home_publication_outbox where outbox_id=p_outbox for update;
  if not found then raise exception 'agent_home_publication_not_found' using errcode='PT404'; end if;
  if o.state='published' then
    if o.event_id<>p_event_id then raise exception 'agent_home_idempotency_conflict' using errcode='PT409'; end if;
    perform atum_private.agent_home_publication_apply_receipt(
      o.owner_principal,o.agent_principal,o.operation_kind,o.operation_id
    );
    return jsonb_build_object('outcome','already_published','eventId',o.event_id);
  end if;
  if o.state<>'sending' or o.lease_token is distinct from p_lease or o.lease_owner is distinct from p_worker then
    raise exception 'agent_home_publication_lease_lost' using errcode='PT409';
  end if;
  update atum_private.agent_home_publication_outbox set state='published',event_id=p_event_id,
    refusal_reason=null,published_at=clock_timestamp(),lease_token=null,lease_owner=null,
    lease_expires_at=null,last_failure=null,updated_at=clock_timestamp()
    where outbox_id=o.outbox_id;
  delete from atum_private.agent_home_publication_payloads where outbox_id=o.outbox_id;
  perform atum_private.agent_home_publication_apply_receipt(
    o.owner_principal,o.agent_principal,o.operation_kind,o.operation_id
  );
  return jsonb_build_object('outcome','published','eventId',p_event_id);
end $fn$;

create function atum.agent_home_publication_receipts_sweep(p_limit integer default 64) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare candidate record; v_completed integer:=0;
begin
  if p_limit not between 1 and 500 then raise exception 'agent_home_invalid' using errcode='22023'; end if;
  for candidate in
    select distinct outbox.owner_principal,outbox.agent_principal,outbox.operation_kind,outbox.operation_id
    from atum_private.agent_home_publication_outbox outbox
    where outbox.state='published' and (
      outbox.operation_kind='invocation' and exists(
        select 1 from atum.matrix_invocations invocation
        where invocation.fence=outbox.operation_id and invocation.owner=outbox.owner_principal
          and invocation.agent=outbox.agent_principal and invocation.state='completed'
          and invocation.published_event is null
      ) or outbox.operation_kind='job' and exists(
        select 1 from atum_private.cloud_occurrences occurrence
        where occurrence.id=outbox.operation_id and occurrence.owner=outbox.owner_principal
          and occurrence.agent=outbox.agent_principal and occurrence.state='completed'
          and occurrence.published_event is null
      )
    )
    order by outbox.operation_id
    limit p_limit
  loop
    if atum_private.agent_home_publication_apply_receipt(candidate.owner_principal,
        candidate.agent_principal,candidate.operation_kind,candidate.operation_id) then
      v_completed:=v_completed+1;
    end if;
  end loop;
  return jsonb_build_object('completed',v_completed);
end $fn$;

create function atum.agent_home_publication_fail(
  p_outbox uuid,
  p_worker text,
  p_lease uuid,
  p_disposition text
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare o atum_private.agent_home_publication_outbox; v_delay integer;
begin
  if p_outbox is null or p_lease is null or p_worker is null or p_worker !~ '^[A-Za-z0-9_.:-]{1,128}$'
    or p_disposition not in ('retry','permanent','uncertain') then
    raise exception 'agent_home_invalid' using errcode='22023';
  end if;
  select * into o from atum_private.agent_home_publication_outbox where outbox_id=p_outbox for update;
  if not found then raise exception 'agent_home_publication_not_found' using errcode='PT404'; end if;
  if o.state='published' then return jsonb_build_object('outcome','published','eventId',o.event_id); end if;
  if o.state not in ('admitted','sending') or o.lease_token is distinct from p_lease
    or o.lease_owner is distinct from p_worker then
    raise exception 'agent_home_publication_lease_lost' using errcode='PT409';
  end if;
  if p_disposition='retry' then
    if o.attempt_count>=12 then
      if o.state='sending' and o.created_at>clock_timestamp()-interval '60 minutes' then
        update atum_private.agent_home_publication_outbox set
          next_attempt_at=o.created_at+interval '60 minutes',last_failure='matrix_retryable',
          lease_token=null,lease_owner=null,lease_expires_at=null,updated_at=clock_timestamp()
          where outbox_id=o.outbox_id;
        return jsonb_build_object('outcome','retry_scheduled','retryAfterSeconds',
          greatest(1,ceil(extract(epoch from o.created_at+interval '60 minutes'-clock_timestamp())))::integer);
      end if;
      update atum_private.agent_home_publication_outbox set
        state=case when o.state='sending' then 'uncertain' else 'refused' end,
        refusal_reason=case when o.state='sending' then 'effect_unknown' else 'matrix_error' end,
        last_failure=case when o.state='sending' then 'effect_unknown' else 'matrix_permanent' end,
        lease_token=null,lease_owner=null,lease_expires_at=null,updated_at=clock_timestamp()
        where outbox_id=o.outbox_id;
      delete from atum_private.agent_home_publication_payloads where outbox_id=o.outbox_id;
      return jsonb_build_object('outcome',case when o.state='sending' then 'uncertain' else 'refused' end,
        'reason',case when o.state='sending' then 'effect_unknown' else 'matrix_error' end);
    end if;
    v_delay:=least(300,greatest(5,(power(2::numeric,least(o.attempt_count,8))::integer)));
    update atum_private.agent_home_publication_outbox set next_attempt_at=clock_timestamp()+make_interval(secs=>v_delay),
      last_failure='matrix_retryable',lease_token=null,lease_owner=null,lease_expires_at=null,
      updated_at=clock_timestamp() where outbox_id=o.outbox_id;
    return jsonb_build_object('outcome','retry_scheduled','retryAfterSeconds',v_delay);
  elsif p_disposition='permanent' then
    if o.part_count>1 then
      update atum_private.agent_home_publication_outbox sibling set
        state='partial',refusal_reason='matrix_error',last_failure='matrix_permanent',
        lease_token=case when sibling.outbox_id=o.outbox_id then null else sibling.lease_token end,
        lease_owner=case when sibling.outbox_id=o.outbox_id then null else sibling.lease_owner end,
        lease_expires_at=case when sibling.outbox_id=o.outbox_id then null else sibling.lease_expires_at end,
        updated_at=clock_timestamp()
        where sibling.agent_principal=o.agent_principal and sibling.operation_kind=o.operation_kind
          and sibling.operation_id=o.operation_id and sibling.home_epoch=o.home_epoch
          and sibling.state<>'published';
      delete from atum_private.agent_home_publication_payloads payload
        using atum_private.agent_home_publication_outbox sibling
        where payload.outbox_id=sibling.outbox_id and sibling.agent_principal=o.agent_principal
          and sibling.operation_kind=o.operation_kind and sibling.operation_id=o.operation_id
          and sibling.home_epoch=o.home_epoch and sibling.state='partial';
      return jsonb_build_object('outcome','partial','reason','matrix_error');
    end if;
    update atum_private.agent_home_publication_outbox set state='refused',refusal_reason='matrix_error',
      last_failure='matrix_permanent',lease_token=null,lease_owner=null,lease_expires_at=null,
      updated_at=clock_timestamp() where outbox_id=o.outbox_id;
    delete from atum_private.agent_home_publication_payloads where outbox_id=o.outbox_id;
    return jsonb_build_object('outcome','refused','reason','matrix_error');
  end if;
  if o.created_at>clock_timestamp()-interval '60 minutes' then
    update atum_private.agent_home_publication_outbox set next_attempt_at=o.created_at+interval '60 minutes',
      last_failure='matrix_retryable',lease_token=null,lease_owner=null,lease_expires_at=null,
      updated_at=clock_timestamp() where outbox_id=o.outbox_id;
    return jsonb_build_object('outcome','retry_scheduled','retryAfterSeconds',
      greatest(1,ceil(extract(epoch from o.created_at+interval '60 minutes'-clock_timestamp())))::integer);
  end if;
  update atum_private.agent_home_publication_outbox set state='uncertain',refusal_reason='effect_unknown',
    last_failure='effect_unknown',lease_token=null,lease_owner=null,lease_expires_at=null,
    updated_at=clock_timestamp() where outbox_id=o.outbox_id;
  delete from atum_private.agent_home_publication_payloads where outbox_id=o.outbox_id;
  return jsonb_build_object('outcome','uncertain','reason','effect_unknown');
end $fn$;

-- 0280 is already deployed. Replace its two placement-changing functions here so a live Matrix
-- PUT lease is an explicit retryable conflict, while an expired send can be recovered or fenced.
alter function atum.agent_home_move_commit(uuid,uuid,jsonb) set schema atum_private;
alter function atum_private.agent_home_move_commit(uuid,uuid,jsonb) rename to agent_home_move_commit_pre_0281;
alter function atum.agent_home_erase(uuid,uuid,jsonb) set schema atum_private;
alter function atum_private.agent_home_erase(uuid,uuid,jsonb) rename to agent_home_erase_pre_0281;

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
  select * into p from atum_private.agent_home_placements
    where owner_principal=p_owner and agent_principal=p_agent for update;
  select * into m from atum_private.agent_home_moves where move_id=v_move and home_id=p.home_id for update;
  if not found or m.idempotency_key<>v_key then raise exception 'agent_home_move_not_found' using errcode='PT409'; end if;
  if m.status='committed' then
    return jsonb_build_object('outcome','already_committed','homeEpoch',m.committed_home_epoch,
      'placementRevision',m.committed_placement_revision,
      'committedAtPlatform',floor(extract(epoch from m.committed_at)*1000));
  end if;
  if p.state<>'active' or exists(select 1 from atum_private.agent_home_tombstones where home_id=p.home_id) then
    raise exception 'agent_home_tombstoned' using errcode='42501';
  end if;
  if exists(select 1 from atum_private.agent_home_publication_outbox publication
      where publication.home_id=p.home_id and publication.state='sending'
        and publication.lease_expires_at>clock_timestamp()) then
    raise exception 'agent_home_publication_in_flight' using errcode='PT409';
  end if;
  if p.active_move_id is distinct from v_move or m.status<>'ready_to_commit'
    or p.home_epoch<>v_epoch or p.placement_revision<>v_revision
    or m.expected_home_epoch<>v_epoch or m.expected_placement_revision>v_revision then
    raise exception 'agent_home_stale_cas' using errcode='PT409';
  end if;
  select * into cp from atum_private.agent_home_checkpoints where home_id=p.home_id
    and generation=m.checkpoint_generation and state='committed' and upload_verified for share;
  if not found or cp.generation<>p.selected_generation then
    raise exception 'agent_home_checkpoint_required' using errcode='PT409';
  end if;
  perform 1 from atum_private.device_services where device_service_id=m.target_device_service_id
    and owner_principal=p_owner and state='active' for share;
  if not found then raise exception 'agent_home_target_unavailable' using errcode='PT409'; end if;
  update atum_private.agent_home_checkpoints set state='failed',failure_reason='stale_epoch'
    where home_id=p.home_id and state='reserved';
  update atum_private.agent_home_placements set location_kind=m.target_kind,
    location_device_service_id=m.target_device_service_id,home_epoch=home_epoch+1,
    placement_revision=placement_revision+1,active_move_id=null,epoch_committed_at=clock_timestamp(),
    updated_at=clock_timestamp()
    where home_id=p.home_id returning * into p;
  update atum_private.agent_home_moves set status='committed',committed_home_epoch=p.home_epoch,
    committed_placement_revision=p.placement_revision,committed_at=clock_timestamp(),terminal_at=clock_timestamp()
    where move_id=m.move_id returning * into m;
  update atum_private.agent_home_publication_outbox set state='refused',refusal_reason='stale_authority',
    lease_token=null,lease_owner=null,lease_expires_at=null,updated_at=clock_timestamp()
    where home_id=p.home_id and state in ('queued','admitted','sending');
  delete from atum_private.agent_home_publication_payloads payload
    using atum_private.agent_home_publication_outbox publication
    where payload.outbox_id=publication.outbox_id and publication.home_id=p.home_id
      and publication.state in ('refused','uncertain','partial','published');
  return jsonb_build_object('outcome','committed','homeEpoch',p.home_epoch,
    'placementRevision',p.placement_revision,'selectedGeneration',p.selected_generation,
    'rollbackFloorGeneration',p.rollback_floor_generation,
    'committedAtPlatform',floor(extract(epoch from m.committed_at)*1000),
    'placement',atum_private.agent_home_placement_json(p));
end $fn$;

create function atum.agent_home_erase(p_owner uuid,p_agent uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare p atum_private.agent_home_placements; t atum_private.agent_home_tombstones; v_erasure uuid; v_epoch bigint;
  v_locations jsonb; v_status text;
begin
  if p_input is null or not atum_private.json_keys_exact(p_input,
      array['erasureId','homeId','expectedPlacementRevision','locations'])
    or not atum_private.json_uuid(p_input->'erasureId') or not atum_private.json_uuid(p_input->'homeId')
    or jsonb_typeof(p_input->'locations')<>'array' or jsonb_array_length(p_input->'locations')<1
    or jsonb_array_length(p_input->'locations')>32 then
    raise exception 'agent_home_invalid' using errcode='22023';
  end if;
  select * into p from atum_private.agent_home_placements
    where owner_principal=p_owner and agent_principal=p_agent and home_id=(p_input->>'homeId')::uuid for update;
  if not found then raise exception 'agent_home_denied' using errcode='42501'; end if;
  v_erasure:=(p_input->>'erasureId')::uuid;
  select * into t from atum_private.agent_home_tombstones where home_id=p.home_id;
  if found then
    if t.erasure_id<>v_erasure then raise exception 'agent_home_idempotency_conflict' using errcode='PT409'; end if;
    return jsonb_build_object('erasureId',t.erasure_id,'homeId',t.home_id,'eraseEpoch',t.erase_epoch,
      'requestedLocations',t.requested_locations,'erasedLocations',t.erased_locations,'status',t.status,
      'committedAtPlatform',floor(extract(epoch from t.committed_at)*1000));
  end if;
  if exists(select 1 from atum_private.agent_home_publication_outbox publication
      where publication.home_id=p.home_id and publication.state='sending'
        and publication.lease_expires_at>clock_timestamp()) then
    raise exception 'agent_home_publication_in_flight' using errcode='PT409';
  end if;
  if p.placement_revision<>atum_private.json_int(p_input->'expectedPlacementRevision',1,9007199254740991) then
    raise exception 'agent_home_stale_cas' using errcode='PT409';
  end if;
  v_locations:=p_input->'locations'; v_epoch:=p.erase_epoch+1;
  v_status:=case when exists(select 1 from jsonb_array_elements(v_locations) x
    where x->>'kind'='mac' and not exists(select 1 from atum_private.agent_home_readiness r
      where r.home_id=p.home_id and r.location_kind='mac'
        and r.location_device_service_id=(x->>'deviceServiceId')::uuid and r.reachable
        and r.received_at_platform>clock_timestamp()-interval '2 minutes'))
    then 'pending_offline' else 'complete' end;
  insert into atum_private.agent_home_tombstones(home_id,erasure_id,owner_principal,agent_principal,
      erase_epoch,requested_locations,erased_locations,status)
    values(p.home_id,v_erasure,p_owner,p_agent,v_epoch,v_locations,
      case when v_status='complete' then v_locations else '[]'::jsonb end,v_status) returning * into t;
  update atum_private.agent_home_moves set status='aborted',abort_reason='owner_cancelled',
    terminal_at=clock_timestamp()
    where move_id=p.active_move_id and status in ('requested','draining','ready_to_commit');
  update atum_private.agent_home_checkpoints set state='failed',failure_reason='stale_epoch'
    where home_id=p.home_id and state='reserved';
  update atum_private.agent_home_placements set state='erased',erase_epoch=v_epoch,
    active_move_id=null,updated_at=clock_timestamp() where home_id=p.home_id;
  update atum_private.agent_home_publication_outbox set state='refused',refusal_reason='stale_authority',
    lease_token=null,lease_owner=null,lease_expires_at=null,updated_at=clock_timestamp()
    where home_id=p.home_id and state in ('queued','admitted','sending');
  delete from atum_private.agent_home_publication_payloads payload
    using atum_private.agent_home_publication_outbox publication
    where payload.outbox_id=publication.outbox_id and publication.home_id=p.home_id;
  return jsonb_build_object('erasureId',t.erasure_id,'homeId',t.home_id,'eraseEpoch',t.erase_epoch,
    'requestedLocations',t.requested_locations,'erasedLocations',t.erased_locations,'status',t.status,
    'committedAtPlatform',floor(extract(epoch from t.committed_at)*1000));
end $fn$;

revoke all on function
  atum.agent_home_move_commit(uuid,uuid,jsonb),
  atum.agent_home_erase(uuid,uuid,jsonb),
  atum.agent_home_publication_enqueue(uuid,uuid,jsonb,text,boolean,text,text,integer,integer),
  atum.agent_home_publication_publisher_binding(uuid,uuid,uuid),
  atum.agent_home_publication_publisher_session(uuid,uuid,uuid,text),
  atum.agent_home_publication_publisher_session_clear(uuid,uuid,uuid,text),
  atum.agent_home_publication_claim(text,integer,integer),
  atum.agent_home_publication_lease(uuid,text,uuid,integer),
  atum.agent_home_publication_complete(uuid,text,uuid,text),
  atum.agent_home_publication_receipts_sweep(integer),
  atum.agent_home_publication_fail(uuid,text,uuid,text)
  from public,anon,authenticated,service_role;
revoke all on function atum_private.agent_home_publication_apply_receipt(uuid,uuid,text,uuid)
  from public,anon,authenticated,service_role;
revoke all on function
  atum_private.agent_home_move_commit_pre_0281(uuid,uuid,jsonb),
  atum_private.agent_home_erase_pre_0281(uuid,uuid,jsonb)
  from public,anon,authenticated,service_role;
grant execute on function
  atum.agent_home_move_commit(uuid,uuid,jsonb),
  atum.agent_home_erase(uuid,uuid,jsonb),
  atum.agent_home_publication_enqueue(uuid,uuid,jsonb,text,boolean,text,text,integer,integer),
  atum.agent_home_publication_publisher_binding(uuid,uuid,uuid),
  atum.agent_home_publication_publisher_session(uuid,uuid,uuid,text),
  atum.agent_home_publication_publisher_session_clear(uuid,uuid,uuid,text),
  atum.agent_home_publication_claim(text,integer,integer),
  atum.agent_home_publication_lease(uuid,text,uuid,integer),
  atum.agent_home_publication_complete(uuid,text,uuid,text),
  atum.agent_home_publication_receipts_sweep(integer),
  atum.agent_home_publication_fail(uuid,text,uuid,text)
  to service_role;

commit;
