-- Agent home 2.1 slice-1 completion.
--
-- Reuses the private atum-messaging-v1 Storage bucket for client-sealed checkpoint archives,
-- exposes owner-authenticated archive/key bindings, gives every protocol-2 executor a generation,
-- admits pre-drain publications during a manual move, and adds a targeted inline claim while the
-- minute cron remains the recovery sweep.
-- Rollback: supabase/rollbacks/0284_agent_home_slice1_completion.down.sql.
begin;
set local lock_timeout = '10s';

do $guard$
begin
  if to_regclass('atum_private.agent_home_checkpoint_archives') is not null then
    raise exception '0284 apply refused: completion schema already exists';
  end if;
  if to_regclass('atum_private.agent_home_publication_payloads') is null
    or to_regclass('storage.buckets') is null
    or not exists(select 1 from storage.buckets where id='atum-messaging-v1' and not public
      and file_size_limit>=2147483648)
    or to_regprocedure('atum.agent_home_publication_enqueue(uuid,uuid,jsonb,text,boolean,text,text,integer,integer)') is null then
    raise exception '0284 refused: apply 0046, 0280 and 0281 first';
  end if;
end $guard$;

create table atum_private.agent_home_checkpoint_archives (
  checkpoint_id uuid primary key references atum_private.agent_home_checkpoints(checkpoint_id) on delete restrict,
  home_id uuid not null references atum_private.agent_home_placements(home_id) on delete restrict,
  owner_principal uuid not null references atum.principals(id) on delete restrict,
  agent_principal uuid not null references atum.principals(id) on delete restrict,
  generation bigint not null check (generation between 1 and 9007199254740991),
  storage_bucket text not null default 'atum-messaging-v1' check (storage_bucket='atum-messaging-v1'),
  storage_path text not null unique check (storage_path ~ '^agent-home/v2[.]1/[0-9a-f-]{36}/[0-9a-f-]{36}/[0-9a-f-]{36}/generations/[1-9][0-9]{0,15}/[0-9a-f-]{36}[.][0-9a-f-]{36}[.]sealed$'),
  byte_size bigint not null check (byte_size between 1 and 2147483648),
  root_version smallint not null default 1 check (root_version=1),
  archive_sha256 text check (archive_sha256 ~ '^[a-f0-9]{64}$'),
  manifest_sha256 text check (manifest_sha256 ~ '^[a-f0-9]{64}$'),
  state text not null check (state in ('uploading','ready')),
  upload_token uuid,
  upload_expires_at timestamptz,
  created_at timestamptz not null default clock_timestamp(),
  updated_at timestamptz not null default clock_timestamp(),
  check ((state='uploading')=(upload_token is not null and upload_expires_at is not null)),
  check (state<>'ready' or archive_sha256 is not null and upload_token is null and upload_expires_at is null)
);
create index agent_home_checkpoint_archive_generation
  on atum_private.agent_home_checkpoint_archives(owner_principal,agent_principal,home_id,generation);
alter table atum_private.agent_home_checkpoint_archives enable row level security;
revoke all on atum_private.agent_home_checkpoint_archives
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

alter table atum_private.agent_home_publication_outbox
  add column source_move_id uuid,
  add column event_type text check (event_type in ('m.room.message','m.room.encrypted')),
  add constraint agent_home_publication_source_move_fk foreign key(home_id,source_move_id)
    references atum_private.agent_home_moves(home_id,move_id) on delete restrict;
update atum_private.agent_home_publication_outbox publication set event_type=payload.event_type
  from atum_private.agent_home_publication_payloads payload where payload.outbox_id=publication.outbox_id;

-- Keep exact 0281 definitions for a safe rollback. New public wrappers are the only callable names.
alter function atum.matrix_executor_lease(uuid,jsonb) set schema atum_private;
alter function atum_private.matrix_executor_lease(uuid,jsonb) rename to matrix_executor_lease_pre_0284;
alter function atum_private.agent_home_current_executor(uuid,uuid) rename to agent_home_current_executor_pre_0284;
alter function atum.agent_home_move_commit(uuid,uuid,jsonb) set schema atum_private;
alter function atum_private.agent_home_move_commit(uuid,uuid,jsonb) rename to agent_home_move_commit_pre_0284;
alter function atum.agent_home_checkpoint_commit(uuid,uuid,jsonb) set schema atum_private;
alter function atum_private.agent_home_checkpoint_commit(uuid,uuid,jsonb) rename to agent_home_checkpoint_commit_pre_0284;
alter function atum.agent_home_publication_enqueue(uuid,uuid,jsonb,text,boolean) set schema atum_private;
alter function atum_private.agent_home_publication_enqueue(uuid,uuid,jsonb,text,boolean)
  rename to agent_home_publication_enqueue_pre_0284;
alter function atum.agent_home_publication_enqueue(uuid,uuid,jsonb,text,boolean,text,text,integer,integer)
  set schema atum_private;
alter function atum_private.agent_home_publication_enqueue(uuid,uuid,jsonb,text,boolean,text,text,integer,integer)
  rename to agent_home_publication_enqueue_payload_pre_0284;
alter function atum.agent_home_publication_claim(text,integer,integer) set schema atum_private;
alter function atum_private.agent_home_publication_claim(text,integer,integer)
  rename to agent_home_publication_claim_pre_0284;
alter function atum.agent_home_publication_lease(uuid,text,uuid,integer) set schema atum_private;
alter function atum_private.agent_home_publication_lease(uuid,text,uuid,integer)
  rename to agent_home_publication_lease_pre_0284;

-- Every v2 local lease already advances cloud_lease_generations in the shared selector. The public
-- wrapper now returns that generation for non-policy agents too, in the existing `selection` shape
-- the Mac runtime understands. A legacy row that predates generation tracking is initialized once.
create function atum.matrix_executor_lease(p_owner uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare r jsonb; v_agent uuid; v_generation bigint;
begin
  r:=atum_private.matrix_executor_lease_pre_0284(p_owner,p_input);
  if r->>'held'='true' and p_input->'protocol'='2'::jsonb and not (r ? 'selection') then
    select x.agent into v_agent from atum.matrix_executors x
      where x.id=(p_input->>'executorId')::uuid and x.owner=p_owner;
    if v_agent is null then return r; end if;
    if not exists(select 1 from atum_private.cloud_lease_generations where agent=v_agent) then
      insert into atum_private.cloud_lease_generations(agent,generation)
        values(v_agent,1) on conflict(agent) do nothing;
    end if;
    select generation into v_generation from atum_private.cloud_lease_generations where agent=v_agent;
    r:=r||jsonb_build_object('selection',jsonb_build_object(
      'generation',v_generation,'reason','owner_policy','yield',false));
  end if;
  return r;
end $fn$;

-- A home read must not disappear merely because an older Mac-only lease predates the cloud policy
-- table. Protocol-2 acquisition installs the durable row above; coalesce is the one-time legacy seam.
create function atum_private.agent_home_current_executor(p_owner uuid,p_agent uuid) returns table(
  executor uuid,device text,device_service uuid,location_kind text,lease_id uuid,lease_expires timestamptz,executor_term bigint
) language sql stable security definer set search_path=pg_catalog,pg_temp as $fn$
  select l.executor,x.device,d.device_service_id,case when x.kind='cloud' then 'cloud' else 'mac' end,
    l.token,l.expires_at,coalesce(g.generation,1)
  from atum_private.matrix_executor_leases l
  join atum.matrix_executors x on x.id=l.executor and x.owner=l.owner and x.agent=l.agent
  left join atum_private.cloud_lease_generations g on g.agent=l.agent
  left join atum_private.device_services d on d.owner_principal=l.owner and d.matrix_device_id=x.device and d.state='active'
  where l.owner=p_owner and l.agent=p_agent and l.expires_at>clock_timestamp()
    and x.state in ('active','rotating') and x.expires_at>clock_timestamp()
    and (x.kind='cloud' or d.device_service_id is not null)
$fn$;

-- A queued result created before drain acknowledgement belongs to the source epoch and may finish.
-- No enqueue after the acknowledgement is admitted, and commit waits until all such rows are final.
create function atum_private.agent_home_publication_move_admitted(
  p_home uuid,p_epoch bigint,p_created timestamptz
) returns boolean language sql stable security definer set search_path=pg_catalog,pg_temp as $fn$
  select p.active_move_id is null or exists(
    select 1 from atum_private.agent_home_moves m
    where m.move_id=p.active_move_id and m.home_id=p.home_id
      and m.status in ('requested','draining','ready_to_commit')
      and m.expected_home_epoch=p_epoch
      and (m.drain_acked_at is null or p_created<=m.drain_acked_at)
  )
  from atum_private.agent_home_placements p where p.home_id=p_home
$fn$;

create function atum.agent_home_publication_claim(
  p_worker text,p_limit integer default 8,p_lease_seconds integer default 45
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare p atum_private.agent_home_placements; o atum_private.agent_home_publication_outbox;
  e record; v_rows jsonb:='[]'::jsonb; v_count integer:=0; v_token uuid;
  v_publisher uuid; v_device text; v_reason text;
begin
  if p_worker is null or p_worker !~ '^[A-Za-z0-9_.:-]{1,128}$'
    or p_limit not between 1 and 32 or p_lease_seconds not between 15 and 300 then
    raise exception 'agent_home_invalid' using errcode='22023';
  end if;
  for p in
    select placement.* from atum_private.agent_home_placements placement
    where exists(
      select 1 from atum_private.agent_home_publication_outbox candidate
      join atum_private.agent_home_publication_payloads payload using(outbox_id)
      where candidate.home_id=placement.home_id and candidate.state in ('queued','admitted','sending')
        and (candidate.state in ('queued','admitted') and
              (candidate.created_at<=clock_timestamp()-interval '24 hours' or candidate.attempt_count>=12)
          or candidate.state='sending' and
              (candidate.created_at<=clock_timestamp()-interval '60 minutes' or candidate.attempt_count>=12)
          or candidate.attempt_count<12 and candidate.next_attempt_at<=clock_timestamp()
            and (candidate.lease_expires_at is null or candidate.lease_expires_at<=clock_timestamp()))
    )
    and not exists(select 1 from atum_private.agent_home_publication_outbox active_lease
      where active_lease.home_id=placement.home_id and active_lease.lease_expires_at>clock_timestamp())
    order by (select min(candidate.next_attempt_at) from atum_private.agent_home_publication_outbox candidate
      where candidate.home_id=placement.home_id and candidate.state in ('queued','admitted','sending')),
      placement.home_id
    for update skip locked
  loop
    for o in
      select candidate.* from atum_private.agent_home_publication_outbox candidate
      join atum_private.agent_home_publication_payloads payload using(outbox_id)
      where candidate.home_id=p.home_id and candidate.state in ('queued','admitted','sending')
        and (candidate.state in ('queued','admitted') and
              (candidate.created_at<=clock_timestamp()-interval '24 hours' or candidate.attempt_count>=12)
          or candidate.state='sending' and
              (candidate.created_at<=clock_timestamp()-interval '60 minutes' or candidate.attempt_count>=12)
          or candidate.attempt_count<12 and candidate.next_attempt_at<=clock_timestamp()
            and (candidate.lease_expires_at is null or candidate.lease_expires_at<=clock_timestamp()))
      order by candidate.created_at,candidate.outbox_id for update of candidate skip locked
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
        when not atum_private.agent_home_publication_move_admitted(o.home_id,o.home_epoch,o.created_at)
          then 'move_in_progress'
        else null end;
      if v_reason is not null then
        update atum_private.agent_home_publication_outbox set state='refused',refusal_reason=v_reason,
          last_failure=null,lease_token=null,lease_owner=null,lease_expires_at=null,updated_at=clock_timestamp()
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
      insert into atum_private.agent_home_publication_publishers(agent_principal,owner_principal,publisher_id,device_id)
        values(o.agent_principal,o.owner_principal,gen_random_uuid(),v_device)
        on conflict(agent_principal) do nothing;
      select publisher_id,device_id into v_publisher,v_device
        from atum_private.agent_home_publication_publishers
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
        'publisherDeviceId',v_device,'attempt',o.attempt_count,'state',o.state));
      v_count:=v_count+1;
    end loop;
    exit when v_count>=p_limit;
  end loop;
  return jsonb_build_object('rows',v_rows);
end $fn$;

-- The enqueue request uses this targeted claim so its own reply is attempted before HTTP returns.
create function atum.agent_home_publication_claim_one(
  p_outbox uuid,p_worker text,p_lease_seconds integer default 45
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare p atum_private.agent_home_placements; o atum_private.agent_home_publication_outbox;
  e record; v_token uuid; v_publisher uuid; v_device text; v_reason text;
begin
  if p_outbox is null or p_worker is null or p_worker !~ '^[A-Za-z0-9_.:-]{1,128}$'
    or p_lease_seconds not between 15 and 300 then
    raise exception 'agent_home_invalid' using errcode='22023';
  end if;
  select placement.* into p from atum_private.agent_home_placements placement
    join atum_private.agent_home_publication_outbox candidate on candidate.home_id=placement.home_id
    where candidate.outbox_id=p_outbox for update of placement;
  if not found then return jsonb_build_object('rows','[]'::jsonb); end if;
  if exists(select 1 from atum_private.agent_home_publication_outbox active_lease
      where active_lease.home_id=p.home_id and active_lease.lease_expires_at>clock_timestamp()) then
    return jsonb_build_object('rows','[]'::jsonb);
  end if;
  select candidate.* into o from atum_private.agent_home_publication_outbox candidate
    join atum_private.agent_home_publication_payloads payload using(outbox_id)
    where candidate.outbox_id=p_outbox and candidate.state in ('queued','admitted','sending') for update of candidate;
  if not found or o.attempt_count>=12 or o.next_attempt_at>clock_timestamp()
    or o.lease_expires_at>clock_timestamp() then return jsonb_build_object('rows','[]'::jsonb); end if;
  if o.state in ('queued','admitted') and o.created_at<=clock_timestamp()-interval '24 hours' then
    update atum_private.agent_home_publication_outbox set state='refused',refusal_reason='matrix_error',
      last_failure='matrix_permanent',lease_token=null,lease_owner=null,lease_expires_at=null,
      updated_at=clock_timestamp() where outbox_id=o.outbox_id;
    delete from atum_private.agent_home_publication_payloads where outbox_id=o.outbox_id;
    return jsonb_build_object('rows','[]'::jsonb);
  end if;
  if o.state='sending' and o.created_at<=clock_timestamp()-interval '60 minutes' then
    update atum_private.agent_home_publication_outbox set state='uncertain',refusal_reason='effect_unknown',
      last_failure='effect_unknown',lease_token=null,lease_owner=null,lease_expires_at=null,
      updated_at=clock_timestamp() where outbox_id=o.outbox_id;
    delete from atum_private.agent_home_publication_payloads where outbox_id=o.outbox_id;
    return jsonb_build_object('rows','[]'::jsonb);
  end if;
  v_reason:=case
    when p.state<>'active' or exists(select 1 from atum_private.agent_home_tombstones t where t.home_id=p.home_id)
      or p.home_epoch<>o.home_epoch then 'stale_authority'
    when not atum_private.agent_home_publication_move_admitted(o.home_id,o.home_epoch,o.created_at)
      then 'move_in_progress'
    else null end;
  if v_reason is not null then
    update atum_private.agent_home_publication_outbox set state='refused',refusal_reason=v_reason,
      last_failure=null,lease_token=null,lease_owner=null,lease_expires_at=null,updated_at=clock_timestamp()
      where outbox_id=o.outbox_id;
    delete from atum_private.agent_home_publication_payloads where outbox_id=o.outbox_id;
    return jsonb_build_object('rows','[]'::jsonb);
  end if;
  select * into e from atum_private.agent_home_current_executor(o.owner_principal,o.agent_principal);
  v_device:=e.device;
  if v_device is null then
    select x.device into v_device from atum.matrix_executors x
      where x.owner=o.owner_principal and x.agent=o.agent_principal
      order by (x.state in ('active','rotating')) desc,x.updated_at desc,x.id limit 1;
  end if;
  v_device:=coalesce(v_device,upper('ATUM_HOME_PUBLISHER_'||replace(gen_random_uuid()::text,'-','')));
  insert into atum_private.agent_home_publication_publishers(agent_principal,owner_principal,publisher_id,device_id)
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
  return jsonb_build_object('rows',jsonb_build_array(jsonb_build_object(
    'outboxId',o.outbox_id,'ownerPrincipal',o.owner_principal,'agentPrincipal',o.agent_principal,
    'homeEpoch',o.home_epoch,'placementRevision',o.placement_revision,'transactionId',o.transaction_id,
    'leaseToken',v_token,'publisherId',v_publisher,'publisherDeviceId',v_device,
    'attempt',o.attempt_count,'state',o.state)));
end $fn$;

create function atum.agent_home_publication_lease(
  p_outbox uuid,p_worker text,p_lease uuid,p_lease_seconds integer default 45
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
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
    update atum_private.agent_home_publication_outbox set lease_token=null,lease_owner=null,
      lease_expires_at=null,updated_at=clock_timestamp() where outbox_id=o.outbox_id;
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
    when not atum_private.agent_home_publication_move_admitted(o.home_id,o.home_epoch,o.created_at)
      then 'move_in_progress'
    else null end;
  if v_reason is null then
    select * into e from atum_private.agent_home_current_executor(o.owner_principal,o.agent_principal);
    if e.executor is null or e.executor_term is distinct from o.executor_term or e.lease_id is distinct from o.lease_id
      or e.location_kind<>p.location_kind or e.device_service is distinct from
        (case when p.location_kind='mac' then p.location_device_service_id else null end) then
      v_reason:='stale_authority';
    elsif p.location_kind='mac' and not exists(select 1 from atum_private.agent_home_mac_executor_keys key
        where key.device_service_id=p.location_device_service_id and key.key_id=o.signer_key_id and key.status='active') then
      v_reason:='stale_authority';
    end if;
  end if;
  if v_reason is not null then
    update atum_private.agent_home_publication_outbox set state='refused',refusal_reason=v_reason,
      last_failure=null,lease_token=null,lease_owner=null,lease_expires_at=null,updated_at=clock_timestamp()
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
  return jsonb_build_object('outcome','sending','outboxId',o.outbox_id,'ownerPrincipal',o.owner_principal,
    'agentPrincipal',o.agent_principal,'homeEpoch',o.home_epoch,'placementRevision',o.placement_revision,
    'roomId',o.room_id,'transactionId',o.transaction_id,'payloadSha256',o.payload_sha256,
    'eventType',payload.event_type,'payloadBase64',encode(payload.payload_bytes,'base64'),
    'publisherId',publisher.publisher_id,'publisherDeviceId',publisher.device_id,'leaseToken',o.lease_token);
end $fn$;

create function atum.agent_home_publication_status(p_owner uuid,p_agent uuid,p_outbox uuid) returns jsonb
language plpgsql security definer stable set search_path=pg_catalog,pg_temp as $fn$
declare o atum_private.agent_home_publication_outbox;
begin
  select * into o from atum_private.agent_home_publication_outbox
    where owner_principal=p_owner and agent_principal=p_agent and outbox_id=p_outbox;
  if not found then raise exception 'agent_home_publication_not_found' using errcode='PT404'; end if;
  return jsonb_build_object('outboxId',o.outbox_id,'state',o.state,'eventId',o.event_id,'reason',o.refusal_reason);
end $fn$;

create function atum.agent_home_move_commit(p_owner uuid,p_agent uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare p atum_private.agent_home_placements; m atum_private.agent_home_moves;
  v_move uuid; r jsonb; v_failures jsonb;
begin
  if atum_private.json_uuid(p_input->'moveId') then v_move:=(p_input->>'moveId')::uuid; end if;
  select * into p from atum_private.agent_home_placements
    where owner_principal=p_owner and agent_principal=p_agent for update;
  select * into m from atum_private.agent_home_moves where move_id=v_move and home_id=p.home_id;
  if found and exists(select 1 from atum_private.agent_home_publication_outbox publication
      where publication.home_id=p.home_id and publication.home_epoch=p.home_epoch
        and publication.state in ('queued','admitted','sending')) then
    raise exception 'agent_home_publication_in_flight' using errcode='PT409';
  end if;
  select coalesce(jsonb_agg(jsonb_build_object('outboxId',publication.outbox_id,'state',publication.state,
      'reason',publication.refusal_reason) order by publication.created_at,publication.outbox_id),'[]'::jsonb)
    into v_failures
    from atum_private.agent_home_publication_outbox publication
    where publication.home_id=p.home_id and publication.home_epoch=m.expected_home_epoch
      and publication.state in ('refused','uncertain','partial')
      and (publication.source_move_id=v_move or publication.updated_at>=m.requested_at);
  r:=atum_private.agent_home_move_commit_pre_0284(p_owner,p_agent,p_input);
  return r||jsonb_build_object('publicationFailures',v_failures);
end $fn$;

-- Archive custody RPCs. A signed Mac envelope is admitted only for the current placement device or
-- the target of its one active move. No read creates a placement. Each 90-second upload attempt has
-- a distinct server-built path, so an expired Supabase token can create only an unreferenced object.
create function atum_private.agent_home_archive_device_allowed(
  p atum_private.agent_home_placements,p_device_service uuid
) returns boolean language sql stable security definer set search_path=pg_catalog,pg_temp as $fn$
  select p.state='active' and p_device_service is not null and (
    p.location_kind='mac' and p.location_device_service_id=p_device_service
    or exists(select 1 from atum_private.agent_home_moves m
      where m.move_id=p.active_move_id and m.home_id=p.home_id
        and m.target_kind='mac' and m.target_device_service_id=p_device_service
        and m.status in ('requested','draining','ready_to_commit'))
  )
$fn$;

create function atum.agent_home_seal_binding(p_owner uuid,p_agent uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare p atum_private.agent_home_placements; v_device uuid; v_replay text;
begin
  if p_input is null or not atum_private.json_keys_exact(p_input,
      array['deviceServiceId','fence','replay','signerKeyId','signatureValid'])
    or not atum_private.json_uuid(p_input->'deviceServiceId')
    or coalesce(p_input->>'signerKeyId','') !~ '^[A-Za-z0-9_-]{43}$'
    or jsonb_typeof(p_input->'signatureValid')<>'boolean' then
    raise exception 'agent_home_invalid' using errcode='22023';
  end if;
  v_device:=(p_input->>'deviceServiceId')::uuid;
  select * into p from atum_private.agent_home_placements
    where owner_principal=p_owner and agent_principal=p_agent for share;
  if not found or not atum_private.agent_home_archive_device_allowed(p,v_device)
    or exists(select 1 from atum_private.agent_home_tombstones t where t.home_id=p.home_id)
    or p_input->'fence'->>'ownerUserId' is distinct from
      (select matrix_user from atum_private.human_matrix_users where principal=p_owner)
    or p_input->'fence'->>'agentPrincipal' is distinct from p_agent::text
    or p_input->'fence'->>'homeId' is distinct from p.home_id::text
    or atum_private.json_int(p_input->'fence'->'homeEpoch',1,9007199254740991) is distinct from p.home_epoch
    or not (p_input->>'signatureValid')::boolean
    or not exists(select 1 from atum_private.agent_home_mac_executor_keys k
      where k.device_service_id=v_device and k.key_id=p_input->>'signerKeyId' and k.status='active') then
    raise exception 'agent_home_denied' using errcode='42501';
  end if;
  v_replay:=atum_private.agent_home_replay_admit(v_device,p_input->>'signerKeyId',p_input->'replay');
  if v_replay<>'accepted' then raise exception 'agent_home_archive_replayed' using errcode='PT409'; end if;
  return jsonb_build_object('homeId',p.home_id,'homeEpoch',p.home_epoch);
end $fn$;

create function atum.agent_home_checkpoint_archive_upload_begin(
  p_owner uuid,p_agent uuid,p_device_service uuid,p_generation bigint,p_checkpoint uuid,p_byte_size bigint
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare p atum_private.agent_home_placements; c atum_private.agent_home_checkpoints;
  a atum_private.agent_home_checkpoint_archives; v_token uuid:=gen_random_uuid(); v_path text;
begin
  if p_generation is null or p_generation not between 1 and 9007199254740991 or p_checkpoint is null
    or p_byte_size is null or p_byte_size not between 1 and 2147483648 then
    raise exception 'agent_home_invalid' using errcode='22023';
  end if;
  select * into p from atum_private.agent_home_placements
    where owner_principal=p_owner and agent_principal=p_agent for update;
  if not found or not atum_private.agent_home_archive_device_allowed(p,p_device_service)
    or exists(select 1 from atum_private.agent_home_tombstones t where t.home_id=p.home_id) then
    raise exception 'agent_home_denied' using errcode='42501';
  end if;
  select * into c from atum_private.agent_home_checkpoints
    where home_id=p.home_id and checkpoint_id=p_checkpoint and generation=p_generation
      and state in ('reserved','committed') for update;
  if not found then return jsonb_build_object('outcome','conflict'); end if;
  select * into a from atum_private.agent_home_checkpoint_archives
    where checkpoint_id=c.checkpoint_id for update;
  if found and a.state='ready' then
    if a.byte_size<>p_byte_size then return jsonb_build_object('outcome','conflict'); end if;
    return jsonb_build_object('outcome','stored','homeId',a.home_id,'checkpointId',a.checkpoint_id,
      'generation',a.generation,'bucket',a.storage_bucket,'path',a.storage_path,
      'bytes',a.byte_size,'sha256',a.archive_sha256,'rootVersion',a.root_version);
  end if;
  if c.state<>'reserved' then return jsonb_build_object('outcome','conflict'); end if;
  if found and a.upload_expires_at>clock_timestamp() then
    return jsonb_build_object('outcome','busy','retryAfterSeconds',greatest(1,
      ceil(extract(epoch from a.upload_expires_at-clock_timestamp()))::integer));
  end if;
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

create function atum.agent_home_checkpoint_archive_upload_check(
  p_owner uuid,p_agent uuid,p_device_service uuid,p_generation bigint,p_checkpoint uuid,
  p_upload_token uuid,p_byte_size bigint
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare p atum_private.agent_home_placements; a atum_private.agent_home_checkpoint_archives;
begin
  select * into p from atum_private.agent_home_placements
    where owner_principal=p_owner and agent_principal=p_agent for share;
  select * into a from atum_private.agent_home_checkpoint_archives
    where checkpoint_id=p_checkpoint and home_id=p.home_id and generation=p_generation for share;
  if not found or not atum_private.agent_home_archive_device_allowed(p,p_device_service)
    or a.byte_size<>p_byte_size then return jsonb_build_object('outcome','conflict'); end if;
  if a.state='ready' then
    return jsonb_build_object('outcome','stored','homeId',a.home_id,'checkpointId',a.checkpoint_id,
      'generation',a.generation,'bucket',a.storage_bucket,'path',a.storage_path,
      'bytes',a.byte_size,'sha256',a.archive_sha256,'rootVersion',a.root_version);
  end if;
  if a.upload_token is distinct from p_upload_token or a.upload_expires_at<=clock_timestamp() then
    return jsonb_build_object('outcome','conflict');
  end if;
  return jsonb_build_object('outcome','upload','homeId',a.home_id,'checkpointId',a.checkpoint_id,
    'generation',a.generation,'bucket',a.storage_bucket,'path',a.storage_path,'uploadToken',a.upload_token,
    'uploadExpiresAt',floor(extract(epoch from a.upload_expires_at)*1000)::bigint,'rootVersion',a.root_version);
end $fn$;

create function atum.agent_home_checkpoint_archive_upload_complete(
  p_owner uuid,p_agent uuid,p_device_service uuid,p_generation bigint,p_checkpoint uuid,
  p_upload_token uuid,p_byte_size bigint,p_archive_sha256 text
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare p atum_private.agent_home_placements; c atum_private.agent_home_checkpoints;
  a atum_private.agent_home_checkpoint_archives;
begin
  if p_generation is null or p_generation not between 1 and 9007199254740991 or p_checkpoint is null
    or p_upload_token is null or p_byte_size is null or p_byte_size not between 1 and 2147483648
    or coalesce(p_archive_sha256,'') !~ '^[a-f0-9]{64}$' then
    raise exception 'agent_home_invalid' using errcode='22023';
  end if;
  select * into p from atum_private.agent_home_placements
    where owner_principal=p_owner and agent_principal=p_agent for update;
  select * into a from atum_private.agent_home_checkpoint_archives
    where checkpoint_id=p_checkpoint and home_id=p.home_id and generation=p_generation for update;
  select * into c from atum_private.agent_home_checkpoints where checkpoint_id=a.checkpoint_id for update;
  if p.home_id is null or not atum_private.agent_home_archive_device_allowed(p,p_device_service)
    or a.checkpoint_id is null or c.state<>'reserved' or a.state<>'uploading'
    or a.upload_token is distinct from p_upload_token or a.upload_expires_at<=clock_timestamp()
    or a.byte_size<>p_byte_size then
    raise exception 'agent_home_archive_conflict' using errcode='PT409';
  end if;
  update atum_private.agent_home_checkpoint_archives set state='ready',archive_sha256=p_archive_sha256,
    upload_token=null,upload_expires_at=null,updated_at=clock_timestamp()
    where checkpoint_id=a.checkpoint_id returning * into a;
  return jsonb_build_object('outcome','stored','bytes',a.byte_size,'sha256',a.archive_sha256,
    'rootVersion',a.root_version);
end $fn$;

create function atum.agent_home_checkpoint_archive_read(
  p_owner uuid,p_agent uuid,p_device_service uuid,p_generation bigint
) returns jsonb language plpgsql security definer stable set search_path=pg_catalog,pg_temp as $fn$
declare p atum_private.agent_home_placements; a atum_private.agent_home_checkpoint_archives;
begin
  select * into p from atum_private.agent_home_placements
    where owner_principal=p_owner and agent_principal=p_agent;
  if not found or not atum_private.agent_home_archive_device_allowed(p,p_device_service) then
    raise exception 'agent_home_archive_not_found' using errcode='PT404';
  end if;
  select archive.* into a from atum_private.agent_home_checkpoint_archives archive
    join atum_private.agent_home_checkpoints checkpoint on checkpoint.checkpoint_id=archive.checkpoint_id
    where archive.home_id=p.home_id and archive.generation=p_generation and archive.state='ready'
      and archive.manifest_sha256 is not null and checkpoint.state='committed'
      and not exists(select 1 from atum_private.agent_home_tombstones tombstone where tombstone.home_id=p.home_id);
  if not found then raise exception 'agent_home_archive_not_found' using errcode='PT404'; end if;
  return jsonb_build_object('homeId',a.home_id,'checkpointId',a.checkpoint_id,'generation',a.generation,
    'bucket',a.storage_bucket,'path',a.storage_path,'bytes',a.byte_size,'sha256',a.archive_sha256,
    'manifestSha256',a.manifest_sha256,'rootVersion',a.root_version);
end $fn$;

-- A verified checkpoint cannot commit before the ciphertext upload has a durable digest binding.
create function atum.agent_home_checkpoint_commit(p_owner uuid,p_agent uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare p atum_private.agent_home_placements; c atum_private.agent_home_checkpoints;
  a atum_private.agent_home_checkpoint_archives; r jsonb; admitted jsonb; v_manifest text;
begin
  if p_input is null or not atum_private.json_uuid(p_input->'checkpointId')
    or jsonb_typeof(p_input->'uploadVerified')<>'boolean'
    or jsonb_typeof(p_input->'signatureValid')<>'boolean' then
    return atum_private.agent_home_checkpoint_commit_pre_0284(p_owner,p_agent,p_input);
  end if;
  if p_input->'uploadVerified'='true'::jsonb then
    admitted:=atum.agent_home_authority_admit(p_owner,p_agent,'checkpoint',p_input->'fence',
      p_input->>'signerKeyId',coalesce((p_input->>'signatureValid')::boolean,false));
    if admitted->>'outcome'<>'accepted' then return admitted; end if;
    select * into p from atum_private.agent_home_placements
      where owner_principal=p_owner and agent_principal=p_agent for update;
    select * into c from atum_private.agent_home_checkpoints
      where checkpoint_id=(p_input->>'checkpointId')::uuid and home_id=p.home_id for update;
    select * into a from atum_private.agent_home_checkpoint_archives
      where checkpoint_id=c.checkpoint_id and home_id=p.home_id and generation=c.generation for update;
    v_manifest:=p_input->>'manifestSha256';
    if a.checkpoint_id is null or a.state<>'ready' or a.archive_sha256 is null
      or a.byte_size<1 or (a.manifest_sha256 is not null and a.manifest_sha256<>v_manifest) then
      if c.state='reserved' then
        update atum_private.agent_home_checkpoints set state='failed',failure_reason='verification_failed',
          manifest_sha256=case when v_manifest ~ '^[a-f0-9]{64}$' then v_manifest else null end
          where checkpoint_id=c.checkpoint_id;
      end if;
      return jsonb_build_object('outcome','verification_failed','selectedGeneration',p.selected_generation,
        'placementRevision',p.placement_revision);
    end if;
  end if;
  r:=atum_private.agent_home_checkpoint_commit_pre_0284(p_owner,p_agent,p_input);
  if r->>'outcome' in ('committed','already_committed') then
    update atum_private.agent_home_checkpoint_archives set manifest_sha256=p_input->>'manifestSha256',
      updated_at=clock_timestamp() where checkpoint_id=(p_input->>'checkpointId')::uuid;
  end if;
  return r;
end $fn$;

-- Base enqueue: a requested-but-not-yet-drained move still accepts the source term. Once drain is
-- acknowledged, no new row enters; rows already created are handled by the worker functions below.
create function atum.agent_home_publication_enqueue(p_owner uuid,p_agent uuid,p_input jsonb,
  p_signer_key_id text,p_signature_valid boolean) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare p atum_private.agent_home_placements; o atum_private.agent_home_publication_outbox;
  m atum_private.agent_home_moves; admitted jsonb;
begin
  if p_input is null or not atum_private.json_keys_exact(p_input,
      array['fence','expectedPlacementRevision','moveSerializationRevision','outboxId','roomId','transactionId','payloadSha256'])
    or not atum_private.json_uuid(p_input->'outboxId') or coalesce(p_input->>'roomId','') !~ '^![!-~]+$'
    or length(p_input->>'roomId')>1024 or length(coalesce(p_input->>'transactionId','')) not between 1 and 255
    or coalesce(p_input->>'payloadSha256','') !~ '^[a-f0-9]{64}$' then
    raise exception 'agent_home_invalid' using errcode='22023';
  end if;
  -- Idempotent retry is resolved before drain/move admission. A byte-identical row keeps its stored
  -- receipt even after the source drain closes new work; changed fields remain a hard conflict.
  select * into o from atum_private.agent_home_publication_outbox
    where outbox_id=(p_input->>'outboxId')::uuid for share;
  if found then
    if o.owner_principal<>p_owner or o.agent_principal<>p_agent
      or o.home_id<>(p_input->'fence'->>'homeId')::uuid
      or o.home_epoch<>(p_input->'fence'->>'homeEpoch')::bigint
      or o.executor_term<>(p_input->'fence'->>'executorTerm')::bigint
      or o.lease_id<>(p_input->'fence'->>'leaseId')::uuid
      or o.operation_kind<>p_input->'fence'->'operation'->>'kind'
      or o.operation_id<>(p_input->'fence'->'operation'->>'id')::uuid
      or o.placement_revision<>atum_private.json_int(p_input->'expectedPlacementRevision',1,9007199254740991)
      or o.placement_revision<>atum_private.json_int(p_input->'moveSerializationRevision',1,9007199254740991)
      or o.room_id<>p_input->>'roomId' or o.transaction_id<>p_input->>'transactionId'
      or o.payload_sha256<>p_input->>'payloadSha256' then
      raise exception 'agent_home_idempotency_conflict' using errcode='PT409';
    end if;
    return jsonb_build_object('outboxId',o.outbox_id,'fence',p_input->'fence',
      'moveSerializationRevision',o.placement_revision,'state',o.state,'eventId',o.event_id,'reason',o.refusal_reason);
  end if;
  admitted:=atum.agent_home_authority_admit(p_owner,p_agent,'matrix_publication',p_input->'fence',
    p_signer_key_id,p_signature_valid);
  if admitted->>'outcome'<>'accepted' then return jsonb_build_object('outcome','refused','reason','stale_authority'); end if;
  select * into p from atum_private.agent_home_placements
    where owner_principal=p_owner and agent_principal=p_agent for update;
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
  insert into atum_private.agent_home_publication_outbox(outbox_id,home_id,owner_principal,agent_principal,
      home_epoch,executor_term,lease_id,operation_kind,operation_id,placement_revision,room_id,
      transaction_id,payload_sha256,source_move_id)
    values((p_input->>'outboxId')::uuid,p.home_id,p_owner,p_agent,(p_input->'fence'->>'homeEpoch')::bigint,
      (p_input->'fence'->>'executorTerm')::bigint,(p_input->'fence'->>'leaseId')::uuid,
      p_input->'fence'->'operation'->>'kind',(p_input->'fence'->'operation'->>'id')::uuid,
      p.placement_revision,p_input->>'roomId',p_input->>'transactionId',p_input->>'payloadSha256',m.move_id)
    returning * into o;
  return jsonb_build_object('outboxId',o.outbox_id,'fence',p_input->'fence',
    'moveSerializationRevision',o.placement_revision,'state',o.state,'eventId',o.event_id,'reason',o.refusal_reason);
end $fn$;

create function atum.agent_home_publication_enqueue(
  p_owner uuid,p_agent uuid,p_input jsonb,p_signer_key_id text,p_signature_valid boolean,
  p_event_type text,p_payload_base64 text,p_part_index integer,p_part_count integer
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare receipt jsonb; o atum_private.agent_home_publication_outbox;
  p atum_private.agent_home_placements; existing atum_private.agent_home_publication_payloads;
  v_payload bytea; v_json jsonb; v_replay text; v_had_payload boolean; v_base jsonb;
begin
  if p_input is null or not atum_private.json_keys_exact(p_input,
      array['fence','expectedPlacementRevision','moveSerializationRevision','outboxId','roomId','transactionId','payloadSha256','replay'])
    or p_event_type not in ('m.room.message','m.room.encrypted')
    or p_payload_base64 is null or length(p_payload_base64) not between 4 and 174764
    or p_payload_base64 !~ '^[A-Za-z0-9+/]*={0,2}$' or p_part_index not between 0 and 1023
    or p_part_count not between 1 and 1024 or p_part_index>=p_part_count then
    raise exception 'agent_home_invalid' using errcode='22023';
  end if;
  begin
    v_payload:=decode(p_payload_base64,'base64'); v_json:=convert_from(v_payload,'UTF8')::jsonb;
  exception when others then raise exception 'agent_home_invalid' using errcode='22023'; end;
  if octet_length(v_payload) not between 2 and 131072 or jsonb_typeof(v_json)<>'object'
    or encode(extensions.digest(v_payload,'sha256'),'hex') is distinct from p_input->>'payloadSha256' then
    raise exception 'agent_home_invalid' using errcode='22023';
  end if;
  v_base:=p_input-'replay';
  select * into o from atum_private.agent_home_publication_outbox
    where outbox_id=(v_base->>'outboxId')::uuid for share;
  if found then
    select * into existing from atum_private.agent_home_publication_payloads where outbox_id=o.outbox_id;
    if o.owner_principal<>p_owner or o.agent_principal<>p_agent
      or o.home_id<>(v_base->'fence'->>'homeId')::uuid
      or o.home_epoch<>(v_base->'fence'->>'homeEpoch')::bigint
      or o.executor_term<>(v_base->'fence'->>'executorTerm')::bigint
      or o.lease_id<>(v_base->'fence'->>'leaseId')::uuid
      or o.operation_kind<>v_base->'fence'->'operation'->>'kind'
      or o.operation_id<>(v_base->'fence'->'operation'->>'id')::uuid
      or o.placement_revision<>atum_private.json_int(v_base->'expectedPlacementRevision',1,9007199254740991)
      or o.placement_revision<>atum_private.json_int(v_base->'moveSerializationRevision',1,9007199254740991)
      or o.room_id<>v_base->>'roomId' or o.transaction_id<>v_base->>'transactionId'
      or o.payload_sha256<>v_base->>'payloadSha256'
      or o.event_type is not null and o.event_type<>p_event_type
      or existing.outbox_id is not null and (existing.event_type<>p_event_type
        or existing.payload_sha256<>o.payload_sha256 or existing.payload_bytes<>v_payload)
      or o.part_index<>p_part_index or o.part_count<>p_part_count
      or o.signer_key_id is distinct from p_signer_key_id then
      raise exception 'agent_home_idempotency_conflict' using errcode='PT409';
    end if;
    return jsonb_build_object('outboxId',o.outbox_id,'fence',v_base->'fence',
      'moveSerializationRevision',o.placement_revision,
      'state',case when o.state='partial' then 'refused' else o.state end,
      'eventId',o.event_id,'reason',coalesce(o.refusal_reason,
        case when o.state in ('refused','partial') then 'matrix_error' else null end));
  end if;
  receipt:=atum.agent_home_publication_enqueue(p_owner,p_agent,v_base,p_signer_key_id,p_signature_valid);
  if receipt->>'outcome'='refused' or receipt->>'state'='refused' then return receipt; end if;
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
  v_replay:=atum_private.agent_home_replay_admit(p.location_device_service_id,p_signer_key_id,p_input->'replay');
  if v_replay<>'accepted' then
    if not v_had_payload and o.state in ('queued','admitted') then
      update atum_private.agent_home_publication_outbox set state='refused',refusal_reason='stale_authority',
        updated_at=clock_timestamp() where outbox_id=o.outbox_id;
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
        and (sibling.home_epoch<>o.home_epoch or sibling.part_count<>p_part_count or sibling.part_index=p_part_index)) then
    raise exception 'agent_home_idempotency_conflict' using errcode='PT409';
  end if;
  if v_had_payload and (o.part_index<>p_part_index or o.part_count<>p_part_count
      or o.signer_key_id is distinct from p_signer_key_id) then
    raise exception 'agent_home_idempotency_conflict' using errcode='PT409';
  end if;
  update atum_private.agent_home_publication_outbox set part_index=p_part_index,
    part_count=p_part_count,signer_key_id=p_signer_key_id,event_type=p_event_type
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

revoke all on function
  atum.matrix_executor_lease(uuid,jsonb),
  atum.agent_home_move_commit(uuid,uuid,jsonb),
  atum.agent_home_checkpoint_commit(uuid,uuid,jsonb),
  atum.agent_home_seal_binding(uuid,uuid,jsonb),
  atum.agent_home_checkpoint_archive_upload_begin(uuid,uuid,uuid,bigint,uuid,bigint),
  atum.agent_home_checkpoint_archive_upload_check(uuid,uuid,uuid,bigint,uuid,uuid,bigint),
  atum.agent_home_checkpoint_archive_upload_complete(uuid,uuid,uuid,bigint,uuid,uuid,bigint,text),
  atum.agent_home_checkpoint_archive_read(uuid,uuid,uuid,bigint),
  atum.agent_home_publication_enqueue(uuid,uuid,jsonb,text,boolean),
  atum.agent_home_publication_enqueue(uuid,uuid,jsonb,text,boolean,text,text,integer,integer),
  atum.agent_home_publication_claim(text,integer,integer),
  atum.agent_home_publication_claim_one(uuid,text,integer),
  atum.agent_home_publication_lease(uuid,text,uuid,integer),
  atum.agent_home_publication_status(uuid,uuid,uuid)
  from public,anon,authenticated,service_role;
grant execute on function
  atum.matrix_executor_lease(uuid,jsonb),
  atum.agent_home_move_commit(uuid,uuid,jsonb),
  atum.agent_home_checkpoint_commit(uuid,uuid,jsonb),
  atum.agent_home_seal_binding(uuid,uuid,jsonb),
  atum.agent_home_checkpoint_archive_upload_begin(uuid,uuid,uuid,bigint,uuid,bigint),
  atum.agent_home_checkpoint_archive_upload_check(uuid,uuid,uuid,bigint,uuid,uuid,bigint),
  atum.agent_home_checkpoint_archive_upload_complete(uuid,uuid,uuid,bigint,uuid,uuid,bigint,text),
  atum.agent_home_checkpoint_archive_read(uuid,uuid,uuid,bigint),
  atum.agent_home_publication_enqueue(uuid,uuid,jsonb,text,boolean),
  atum.agent_home_publication_enqueue(uuid,uuid,jsonb,text,boolean,text,text,integer,integer),
  atum.agent_home_publication_claim(text,integer,integer),
  atum.agent_home_publication_claim_one(uuid,text,integer),
  atum.agent_home_publication_lease(uuid,text,uuid,integer),
  atum.agent_home_publication_status(uuid,uuid,uuid)
  to service_role;

revoke all on function
  atum_private.agent_home_current_executor(uuid,uuid),
  atum_private.agent_home_archive_device_allowed(atum_private.agent_home_placements,uuid),
  atum_private.agent_home_publication_move_admitted(uuid,bigint,timestamp with time zone),
  atum_private.matrix_executor_lease_pre_0284(uuid,jsonb),
  atum_private.agent_home_current_executor_pre_0284(uuid,uuid),
  atum_private.agent_home_move_commit_pre_0284(uuid,uuid,jsonb),
  atum_private.agent_home_checkpoint_commit_pre_0284(uuid,uuid,jsonb),
  atum_private.agent_home_publication_enqueue_pre_0284(uuid,uuid,jsonb,text,boolean),
  atum_private.agent_home_publication_enqueue_payload_pre_0284(uuid,uuid,jsonb,text,boolean,text,text,integer,integer),
  atum_private.agent_home_publication_claim_pre_0284(text,integer,integer),
  atum_private.agent_home_publication_lease_pre_0284(uuid,text,uuid,integer)
  from public,anon,authenticated,service_role;

commit;
