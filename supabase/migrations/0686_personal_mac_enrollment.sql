-- No backfill or client enrollment. A database owner reserves one fresh actor
-- after verifying host possession and the encrypted DM. Commit before issuing
-- credentials. Reconcile an uncertain operation by executor ID, never recreate.
begin;
set local lock_timeout = '5s';

create table atum_private.personal_mac_registrations (
  agent uuid primary key, owner_id uuid not null, room text not null,
  issuer text not null, mas_user text not null, matrix_user text not null,
  service uuid not null, host_device text not null, enrollment_epoch bigint not null, key_id text not null,
  executor uuid not null unique, publisher uuid not null unique, publisher_device text not null unique,
  -- Set and cleared inside a single definer call, never a session setting.
  transition text check (transition in ('rotating','active')),
  -- Never expire an ambiguous mint. Only exact recorded-session cleanup or
  -- owner reconciliation against a complete issuer inventory may release it.
  pending_request uuid
);
alter table atum_private.personal_mac_registrations enable row level security;
revoke all on atum_private.personal_mac_registrations from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

-- AFTER INSERT intentionally ignores the unsuccessful INSERT ON CONFLICT
-- used by native renewal and cancellation. Serialize even direct cloud inserts.
create function atum_private.personal_mac_executor_guard() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if tg_op='INSERT' then
    perform 1 from atum.matrix_agents where principal=new.agent for share;
    if exists(select from atum_private.personal_mac_registrations where agent=new.agent)
      then raise exception 'personal_reserved'; end if;
  elsif exists(select from atum_private.personal_mac_registrations where agent=new.agent
      and (executor<>new.id or transition is distinct from new.state))
    then raise exception 'personal_reserved'; end if;
  return null;
end $$;
create trigger personal_mac_executor_insert after insert on atum.matrix_executors
  for each row when (new.agent is not null and new.state not in ('revoking','revoked'))
  execute function atum_private.personal_mac_executor_guard();
create trigger personal_mac_executor_transition after update of state on atum.matrix_executors
  for each row when (old.state<>new.state and new.state not in ('revoking','revoked'))
  execute function atum_private.personal_mac_executor_guard();

create function atum_private.personal_mac_lock(o uuid,a uuid) returns void
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if current_setting('transaction_isolation')<>'read committed' then raise exception 'personal_isolation'; end if;
  perform pg_advisory_xact_lock(hashtextextended('atum.device-services:'||o::text,0));
  perform pg_advisory_xact_lock(hashtextextended('atum.answering:'||a::text,0));
  perform pg_advisory_xact_lock(hashtextextended('atum.agent-home:'||a::text,277));
end $$;

-- Called after the operator locks or the native 0683 admission locks. Never
-- upgrade an answering lock after taking row locks. No Work grant at bootstrap.
create function atum_private.personal_mac_pins(o uuid,a uuid,d uuid,x uuid,r text,stage text)
returns atum_private.personal_mac_registrations
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare p atum_private.personal_mac_registrations; m atum.matrix_agents;
begin
  perform 1 from atum_private.agent_home_cloud_only_settings where singleton and not enabled for share;
  if not found then raise exception 'personal_disabled'; end if;
  -- Protocol 2 may mirror 'cloud' after acquiring even a Mac-only policy.
  -- Check effective placement and destinations regardless of that mirror.
  if stage='live' then
    perform 1 from atum_private.matrix_execution_policies policy
      join atum_private.agent_home_placements h on h.agent_principal=policy.agent and h.owner_principal=o
      join atum_private.matrix_agent_initializers i on i.agent=policy.agent and i.executor=x
      where policy.agent=a and policy.owner=o and policy.legacy_answering_mode='local'
        and array(select dest from unnest(policy.destination_order) dest
          where dest<>all(policy.disabled))=array['mac:'||d::text]
        and h.state='active' and h.location_kind='mac' and h.location_device_service_id=d and h.active_move_id is null
      for update of h for share of policy,i;
    if not found then raise exception 'personal_denied'; end if;
  end if;
  perform 1 from atum.principals where id in (o,a) for share;
  perform 1 from atum.assistants where principal=a and owner_principal=o for share;
  select * into strict m from atum.matrix_agents where principal=a and owner=o for update;
  if stage<>'live' and m.answering_mode<>'local' then raise exception 'personal_denied'; end if;
  if not atum_private.agent_home_owned(o,a) or x is null or r is null or r !~ '^![!-~]+$' or length(r)>1024
    or atum_private.work_multimac_company_host(d) or atum_private.company_rollout_principal_held(o)
    or exists(select from atum_private.company_agents where agent=a)
    or exists(select from atum_private.company_agent_rooms where room_id=r)
    or exists(select from atum_private.company_channel_rooms where room=r)
    or exists(select from atum_private.company_conversation_rooms where room=r)
    or exists(select from atum_private.company_project_rooms where room=r)
    or exists(select from atum_private.matrix_group_room_policies where room=r)
    or exists(select from atum_private.peer_bot_rooms where room=r)
    or exists(select from atum_private.agent_runtime where agent=a)
    or exists(select from atum_private.agent_runtime_placements where agent=a)
    or exists(select from atum_private.cloud_enrollments where agent=a)
    then raise exception 'personal_denied'; end if;
  perform atum_private.work_floor_guard(d,'open',null,null);
  select a,o,r,m.issuer,m.mas_user,m.matrix_user,d,s.matrix_device_id,s.enrollment_epoch,s.identity_key_id,x,
    null::uuid,null::text,null::text,null::uuid
    into strict p
    from atum_private.device_services s
    join atum_private.human_matrix_users u on u.principal=o and u.matrix_user=s.matrix_user_id and u.issuer=m.issuer
    join atum_private.agent_home_mac_executor_keys k on k.device_service_id=d and k.status='active'
      and k.key_id=s.identity_key_id and k.public_key=s.identity_key_spki and k.key_epoch=s.enrollment_epoch
    where s.device_service_id=d and s.owner_principal=o and s.state='active' and s.platform='macos'
      and s.identity_key_id=atum_private.key_id(s.identity_key_spki)
      and s.matrix_device_id<>'ATUM_MAC_'||x::text for share;
  if stage='fresh' then
    if exists(select from atum.matrix_executors where agent=a or id=x)
      or exists(select from atum_private.matrix_agent_initializers where agent=a)
      or exists(select from atum_private.matrix_executor_leases where agent=a)
      or exists(select from atum_private.agent_home_placements where agent_principal=a)
      or exists(select from atum_private.personal_mac_registrations where agent=a)
      or exists(select from atum_private.agent_home_publication_publishers where agent_principal=a)
      then raise exception 'personal_reserved'; end if;
    -- Force older repeatable-read inserters to abort on their FOR SHARE,
    -- even if their snapshot predates the registration.
    update atum.matrix_agents set mas_user=m.mas_user where principal=a;
  else
    select publisher_id,device_id into strict p.publisher,p.publisher_device
      from atum_private.agent_home_publication_publishers where agent_principal=a and owner_principal=o for share;
    select pending_request into p.pending_request from atum_private.personal_mac_registrations where agent=a for share;
    perform 1 from atum_private.personal_mac_registrations q where q.agent=a and q=p;
    if not found then raise exception 'personal_stale'; end if;
    perform 1 from atum_private.matrix_executor_leases where agent=a for update;
    perform 1 from atum.matrix_executors where id=x and owner=o and agent=a and kind='local'
      and host_device=p.host_device and device='ATUM_MAC_'||x::text for update;
    if not found then raise exception 'personal_stale'; end if;
  end if;
  return p;
end $$;

create function atum_private.personal_mac_enroll(o uuid,a uuid,d uuid,x uuid,r text)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare p atum_private.personal_mac_registrations; b jsonb; device_id text:='ATUM_MAC_'||x::text;
begin
  perform atum_private.personal_mac_lock(o,a);
  p:=atum_private.personal_mac_pins(o,a,d,x,r,'fresh');
  b:=atum.matrix_local_executor_begin(o,x,'enroll',a,p.host_device);
  if (b @> jsonb_build_object('action','create','agentPrincipal',a,'issuer',p.issuer,
      'masUser',p.mas_user,'userId',p.matrix_user,'sessionId',null)) is not true
    then raise exception 'personal_conflict'; end if;
  update atum.matrix_executors set device=device_id where id=x and owner=o and agent=a and kind='local'
    and host_device=p.host_device and operation_id=(b->>'operationId')::uuid and device=b->>'deviceId'
    and state='creating' and session_id is null;
  if not found then raise exception 'personal_conflict'; end if;
  p.publisher:=gen_random_uuid();
  p.publisher_device:='ATUM_HOME_PUBLISHER_'||upper(replace(gen_random_uuid()::text,'-',''));
  if p.publisher_device=p.host_device or exists(select from atum.matrix_executors where device=p.publisher_device)
    then raise exception 'personal_conflict'; end if;
  insert into atum_private.agent_home_publication_publishers(owner_principal,agent_principal,publisher_id,device_id,session_id)
    values(o,a,p.publisher,p.publisher_device,null);
  insert into atum_private.personal_mac_registrations values(p.*);
  return b||jsonb_build_object('deviceId',device_id);
end $$;

create function atum_private.personal_mac_initialize(o uuid,a uuid,d uuid,x uuid,r text)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare b jsonb;
begin
  perform atum_private.personal_mac_lock(o,a);
  perform atum_private.personal_mac_pins(o,a,d,x,r,'bootstrap');
  -- 0147 takes FOR SHARE on the agent and permits same-executor replay.
  if exists(select from atum_private.matrix_agent_initializers where agent=a)
    or not exists(select from atum.matrix_executors where id=x and session_id is not null)
    then raise exception 'personal_denied'; end if;
  b:=atum.matrix_agent_identity(o,x);
  if b->>'initializer' is distinct from 'true' then raise exception 'personal_denied'; end if;
  return b;
end $$;

create function atum_private.personal_mac_renew(o uuid,a uuid,d uuid,x uuid,r text)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare p atum_private.personal_mac_registrations; b jsonb;
begin
  perform atum_private.personal_mac_lock(o,a);
  p:=atum_private.personal_mac_pins(o,a,d,x,r,'live');
  if not exists(select from atum_private.agent_home_current_executor(o,a) where executor=x and device_service=d)
    then raise exception 'personal_stale'; end if;
  update atum_private.personal_mac_registrations set transition='rotating' where agent=a;
  b:=atum.matrix_local_executor_begin(o,x,'enroll',a,p.host_device);
  update atum_private.personal_mac_registrations set transition=null where agent=a;
  if b->>'action' is distinct from 'rotate' or b->>'sessionId' is null
    then raise exception 'personal_conflict'; end if;
  return b;
end $$;

create function atum_private.personal_mac_finish(o uuid,x uuid,operation uuid,session text,expires timestamptz)
returns boolean language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare p atum_private.personal_mac_registrations; e atum.matrix_executors; ok boolean;
begin
  select * into strict p from atum_private.personal_mac_registrations where executor=x and owner_id=o;
  perform atum_private.personal_mac_lock(o,p.agent);
  if operation is null then raise exception 'personal_conflict'; end if;
  -- A cancelled create can still return a session. Preserve its ID for
  -- native revocation even after host loss. Never activate a cancelled row.
  if exists(select from atum.matrix_executors where id=x and state in ('revoking','revoked')) then
    return atum.matrix_executor_finish(o,x,operation,session,expires);
  end if;
  perform atum_private.personal_mac_pins(o,p.agent,p.service,x,p.room,
    case when exists(select from atum_private.matrix_agent_initializers where agent=p.agent)
      then 'live' else 'bootstrap' end);
  select * into strict e from atum.matrix_executors where id=x and operation_id=operation;
  if e.state='rotating' and (e.session_id is distinct from session or expires<=e.expires_at
      -- The native lease keeps acquired_at across extension, resets on takeover.
      or not exists(select from atum_private.matrix_executor_leases where executor=x and acquired_at<=e.updated_at)
      or not exists(select from atum_private.agent_home_current_executor(o,p.agent)
        where executor=x and device_service=p.service)) then raise exception 'personal_stale'; end if;
  update atum_private.personal_mac_registrations set transition='active' where agent=p.agent;
  ok:=atum.matrix_executor_finish(o,x,operation,session,expires);
  update atum_private.personal_mac_registrations set transition=null where agent=p.agent;
  return ok;
end $$;

create function atum_private.personal_mac_withdraw(o uuid,a uuid,x uuid)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare id uuid; b jsonb;
begin
  perform atum_private.personal_mac_lock(o,a);
  perform 1 from atum_private.personal_mac_registrations where agent=a and executor=x and owner_id=o for update;
  if not found then raise exception 'personal_denied'; end if;
  perform 1 from atum_private.matrix_executor_leases where agent=a for update;
  for id in select request_id from atum_private.personal_mac_turns where agent=a and stopped_at is null loop
    perform atum_private.personal_mac_record(id,'stop','stopped',null);
  end loop;
  b:=atum.matrix_agent_executor_begin(o,a,x,'revoke');
  if exists(select from atum_private.matrix_executor_leases where executor=x and expires_at>clock_timestamp())
    then raise exception 'personal_conflict'; end if;
  return b;
end $$;

alter function atum_private.personal_mac_authority(uuid,uuid,text) rename to personal_mac_authority_pre_0686;
create function atum_private.personal_mac_authority(o uuid,a uuid,r text)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v jsonb; x uuid;
begin
  v:=atum_private.personal_mac_authority_pre_0686(o,a,r);
  x:=(v->>'executor')::uuid;
  perform atum_private.personal_mac_pins(o,a,(v#>>'{placement,location,deviceServiceId}')::uuid,x,r,'live');
  if not exists(select from atum.matrix_executors where id=x and state='active' and expires_at>clock_timestamp())
    or (v->>'leaseExpiresAtPlatform')::bigint<=extract(epoch from clock_timestamp())*1000
    then raise exception 'personal_stale'; end if;
  return v;
end $$;

-- The ordinary worker has no proof of which session it is about to use.
alter function atum.agent_home_publication_lease(uuid,text,uuid,integer) set schema atum_private;
alter function atum_private.agent_home_publication_lease(uuid,text,uuid,integer)
  rename to agent_home_publication_lease_pre_0686;
create function atum.agent_home_publication_lease(
  p_outbox uuid,p_worker text,p_lease uuid,p_lease_seconds integer default 45
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if exists(select from atum_private.agent_home_publication_outbox o
      join atum_private.personal_mac_registrations p on p.agent=o.agent_principal where o.outbox_id=p_outbox)
    then return '{"outcome":"refused","reason":"stale_authority"}'::jsonb; end if;
  return atum_private.agent_home_publication_lease_pre_0686(p_outbox,p_worker,p_lease,p_lease_seconds);
end $$;

-- Take the 0683 authority and turn locks before the outbox. The registered
-- publisher row is already locked by personal_mac_pins. Mint requires
-- completed cleanup. PUT requires this request and its recorded session.
create function atum_private.personal_mac_publication_valid(
  o uuid,id uuid,pub uuid,device text,sending boolean,box uuid,worker text,token uuid,session text
) returns boolean language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare t atum_private.personal_mac_turns; q atum_private.agent_home_publication_outbox;
begin
  perform atum_private.personal_mac_check(o,id,null);
  select * into strict t from atum_private.personal_mac_turns where request_id=id;
  select * into q from atum_private.agent_home_publication_outbox
    where outbox_id=(t.file_receipt->>'outboxId')::uuid for update;
  if not found then return false; end if;
  -- A wait on the outbox can outlast the host grant or executor lease.
  perform atum_private.personal_mac_check(o,id,null);
  return coalesce(t.publish='started' and t.expires_at>clock_timestamp()
    and q.owner_principal=o and q.agent_principal=t.agent and q.operation_id=id and q.operation_kind='invocation'
    and q.room_id=t.room and q.transaction_id=t.file_receipt->>'transactionId'
    and q.lease_id::text=t.binding->>'leaseId' and q.payload_sha256=t.wire_sha256
    and q.executor_term::text=t.binding->>'executorTerm' and q.signer_key_id=t.binding->>'keyId'
    and q.home_id::text=t.binding#>>'{placement,homeId}' and q.home_epoch::text=t.binding#>>'{placement,homeEpoch}'
    and q.placement_revision::text=t.binding#>>'{placement,placementRevision}'
    and q.event_type='m.room.encrypted' and q.part_index=0 and q.part_count=1
    and q.lease_token is not null and q.lease_expires_at>clock_timestamp()
    and exists(select from atum_private.agent_home_publication_publishers p
      join atum_private.personal_mac_registrations reg on reg.agent=p.agent_principal
      where p.agent_principal=t.agent and p.owner_principal=o and p.publisher_id=pub and p.device_id=device
        and case when sending then p.session_id=session and reg.pending_request=id
          else p.session_id is null end)
    and q.lease_owner=worker and q.lease_token=token
    and case when sending then q.state='sending' and q.outbox_id=box else q.state='admitted' end,false);
exception when no_data_found or raise_exception or insufficient_privilege then return false;
end $$;

-- Commit true before contacting the issuer. A lost response parks the actor.
create function atum_private.personal_mac_publisher(o uuid,request_id uuid,publisher_id uuid,publisher_device text,
  worker text,lease_token uuid)
returns boolean language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if atum_private.personal_mac_publication_valid($1,$2,$3,$4,false,null,$5,$6,null) is not true
    then return false; end if;
  update atum_private.personal_mac_registrations set pending_request=$2
    where owner_id=o and publisher=$3 and pending_request is null;
  -- Another create may be waiting for MAS. Allow the existing backoff to
  -- run while the first worker records and revokes, never a second mint.
  if not found then raise exception 'personal_mint_pending' using errcode='PT409'; end if;
  return true;
end $$;

create function atum_private.personal_mac_publisher_cleared() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  update atum_private.personal_mac_registrations set pending_request=null
    where agent=new.agent_principal and owner_id=new.owner_principal and publisher=new.publisher_id
      and publisher_device=new.device_id and pending_request is not null;
  return null;
end $$;
create trigger personal_mac_publisher_cleared after update of session_id on atum_private.agent_home_publication_publishers
  for each row when (old.session_id is not null and new.session_id is null)
  execute function atum_private.personal_mac_publisher_cleared();

create function atum_private.personal_mac_publication_current(
  outbox_id uuid,worker text,lease_token uuid,publisher_id uuid,publisher_device text,session text
) returns boolean language sql security definer set search_path=pg_catalog,pg_temp as $$
  select coalesce((select atum_private.personal_mac_publication_valid(
    q.owner_principal,q.operation_id,$4,$5,true,$1,$2,$3,$6)
    from atum_private.agent_home_publication_outbox q where q.outbox_id=$1),false)
$$;

create function atum_private.personal_mac_publication_lease(
  outbox_id uuid,worker text,lease_token uuid,seconds integer,publisher_id uuid,publisher_device text,session text
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare b jsonb;
begin
  if not exists(select from atum_private.agent_home_publication_outbox q
      join atum_private.personal_mac_turns t on t.request_id=q.operation_id and t.agent=q.agent_principal
      where q.outbox_id=$1 and t.owner_id=q.owner_principal)
    then return '{"outcome":"refused","reason":"stale_authority"}'::jsonb; end if;
  b:=atum_private.agent_home_publication_lease_pre_0686($1,$2,$3,$4);
  if b->>'outcome'='sending' and (b->>'publisherId' is distinct from publisher_id::text
    or b->>'publisherDeviceId' is distinct from publisher_device
    or b->>'eventType' is distinct from 'm.room.encrypted'
    or encode(extensions.digest(decode(b->>'payloadBase64','base64'),'sha256'),'hex') is distinct from b->>'payloadSha256'
    or atum_private.personal_mac_publication_current($1,$2,$3,$5,$6,$7) is not true)
    then raise exception 'personal_stale'; end if;
  return b;
end $$;

revoke all on function atum_private.personal_mac_executor_guard(),atum_private.personal_mac_publisher_cleared(),
  atum_private.personal_mac_lock(uuid,uuid),atum_private.personal_mac_pins(uuid,uuid,uuid,uuid,text,text),
  atum_private.personal_mac_enroll(uuid,uuid,uuid,uuid,text),atum_private.personal_mac_initialize(uuid,uuid,uuid,uuid,text),
  atum_private.personal_mac_renew(uuid,uuid,uuid,uuid,text),atum_private.personal_mac_finish(uuid,uuid,uuid,text,timestamptz),
  atum_private.personal_mac_withdraw(uuid,uuid,uuid),atum_private.personal_mac_authority_pre_0686(uuid,uuid,text),
  atum_private.personal_mac_authority(uuid,uuid,text),atum_private.agent_home_publication_lease_pre_0686(uuid,text,uuid,integer),
  atum_private.personal_mac_publication_valid(uuid,uuid,uuid,text,boolean,uuid,text,uuid,text),
  atum_private.personal_mac_publisher(uuid,uuid,uuid,text,text,uuid),
  atum_private.personal_mac_publication_current(uuid,text,uuid,uuid,text,text),
  atum_private.personal_mac_publication_lease(uuid,text,uuid,integer,uuid,text,text),
  atum.agent_home_publication_lease(uuid,text,uuid,integer)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function atum.agent_home_publication_lease(uuid,text,uuid,integer),
  atum_private.personal_mac_publisher(uuid,uuid,uuid,text,text,uuid),
  atum_private.personal_mac_publication_current(uuid,text,uuid,uuid,text,text),
  atum_private.personal_mac_publication_lease(uuid,text,uuid,integer,uuid,text,text) to service_role;
commit;
