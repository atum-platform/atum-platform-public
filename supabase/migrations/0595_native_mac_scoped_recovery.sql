-- Forward A4 recovery for a deployed scoped bridge with a pre-0563 registry.
-- Historical owner-wide rows stay in place with no device or epoch authority.
-- This also accepts databases that already applied 0563.
begin;
set local lock_timeout = '5s';

alter table atum_private.device_ssh_agent_keys
  add column if not exists device_service_id uuid
    references atum_private.device_services(device_service_id) on delete cascade,
  add column if not exists enrollment_epoch integer;
do $$
begin
  if not exists(select 1 from pg_constraint
    where conrelid='atum_private.device_ssh_agent_keys'::regclass and conname='device_ssh_agent_keys_scope') then
    alter table atum_private.device_ssh_agent_keys
      drop constraint device_ssh_agent_keys_pkey,
      alter column device_service_id drop not null,
      alter column enrollment_epoch drop not null,
      add constraint device_ssh_agent_keys_scope
        unique nulls not distinct (owner,agent,purpose,device_service_id,enrollment_epoch),
      add constraint device_ssh_agent_keys_scope_pair check (
        (device_service_id is null and enrollment_epoch is null)
        or (device_service_id is not null and enrollment_epoch is not null and enrollment_epoch>0));
  end if;
end $$;
create index if not exists device_ssh_agent_keys_device
  on atum_private.device_ssh_agent_keys(device_service_id,enrollment_epoch);

-- List, write and read use the same eligibility predicate. An active route
-- belongs to the enrollment owner as well as the device ID.
create or replace function atum_private.device_native_ssh(d atum_private.device_services) returns jsonb
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select case when d.state='active' and 'terminal'=any(d.scopes)
    and d.ssh_state='active' and d.ssh_epoch=d.enrollment_epoch
    and exists(select 1 from atum_private.mac_routes r where r.device=d.device_service_id
      and r.owner=d.owner_principal and r.state='prepared' and atum_private.mac_route_host(r.label)=d.ssh_host)
  then jsonb_build_object('host',d.ssh_host,'user',d.ssh_user,'knownHost',d.ssh_host_key,'epoch',d.ssh_epoch) end
$$;

-- Re-enrolling SSH can reuse the device epoch. Withdraw old scoped keys
-- while holding the same device row publication locks.
create or replace function atum_private.native_mac_device_key_withdraw() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 delete from atum_private.device_ssh_agent_keys where device_service_id=old.device_service_id;
 return null;
end $$;
revoke all on function atum_private.native_mac_device_key_withdraw() from public,anon,authenticated,service_role;
drop trigger if exists native_mac_device_key_withdraw on atum_private.device_services;
create trigger native_mac_device_key_withdraw
after update of owner_principal,enrollment_epoch,state,scopes,ssh_state,ssh_epoch,ssh_host,ssh_user,ssh_host_key
on atum_private.device_services
for each row when (old.owner_principal is distinct from new.owner_principal
 or old.enrollment_epoch is distinct from new.enrollment_epoch
 or (old.state='active' and new.state is distinct from 'active')
 or ('terminal'=any(old.scopes) and not ('terminal'=any(new.scopes)))
 or (old.ssh_state='active' and (old.ssh_epoch,old.ssh_host,old.ssh_user,old.ssh_host_key)
   is distinct from (new.ssh_epoch,new.ssh_host,new.ssh_user,new.ssh_host_key))
 or (old.ssh_state='active' and new.ssh_state is distinct from 'active'))
execute function atum_private.native_mac_device_key_withdraw();
create or replace function atum_private.native_mac_publish_key(p_owner uuid,p_agent uuid,p_public_key text,p_purpose text,p_device uuid,p_epoch integer) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_key atum_private.device_ssh_agent_keys; v_runtime atum_private.agent_runtime;
begin
  if p_purpose is null or p_purpose not in ('shell','relay') then raise exception 'matrix_invalid'; end if;
  if atum_private.ssh_ed25519_valid(p_public_key) is distinct from true then raise exception 'matrix_invalid' using detail='invalid'; end if;
  perform 1 from atum.matrix_agents a join atum.principals p on p.id=a.principal
    join atum.assistants s on s.principal=a.principal and s.owner_principal=a.owner
    where a.owner=p_owner and a.principal=p_agent and a.app_id is null and p.kind='agent' and p.state='active' and s.status='active'
    for share of a,p,s;
  if not found then raise exception 'matrix_denied' using detail='not_eligible'; end if;
  perform 1 from atum_private.device_services d where d.device_service_id=p_device
    and d.owner_principal=p_owner and d.state='active' and d.enrollment_epoch=p_epoch
    and atum_private.device_native_ssh(d) is not null for share;
  if not found then raise exception 'matrix_denied' using detail='not_eligible'; end if;
  -- Lock the binding through publication so a concurrent move withdraws this key.
  select * into v_runtime from atum_private.agent_runtime where agent=p_agent and owner=p_owner for share;
  if not found then raise exception 'matrix_denied' using detail='not_eligible'; end if;
  insert into atum_private.device_ssh_agent_keys(owner,agent,public_key,computer,incarnation,purpose,device_service_id,enrollment_epoch)
    values(p_owner,p_agent,p_public_key,v_runtime.computer,v_runtime.incarnation,p_purpose,p_device,p_epoch)
    on conflict(owner,agent,purpose,device_service_id,enrollment_epoch) do update set public_key=excluded.public_key,computer=excluded.computer,incarnation=excluded.incarnation,
      updated_at=case when device_ssh_agent_keys.public_key=excluded.public_key then device_ssh_agent_keys.updated_at else clock_timestamp() end
    returning * into v_key;
  return jsonb_build_object('agentId',v_key.agent,'publicKey',v_key.public_key,'updatedAt',floor(extract(epoch from v_key.updated_at)*1000));
exception when unique_violation then
  raise exception 'matrix_conflict' using errcode='PT409',detail='key_conflict';
end $$;
create or replace function atum.host_native_mac_publish_key(p_computer uuid,p_incarnation uuid,p_digest text,
 p_owner uuid,p_agent uuid,p_generation bigint,p_public_key text,p_purpose text,p_device uuid,p_epoch integer) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 -- Preserve the lifecycle lock order before taking the runtime row lock.
 perform pg_advisory_xact_lock_shared(hashtextextended('atum.answering:'||p_agent::text,0));
 perform 1 from atum_private.agent_runtime where agent=p_agent for share;
 perform atum.host_model_key_check(p_computer,p_incarnation,p_digest,p_owner,p_agent,p_generation);
 if (atum_private.host_bridge_binding(p_computer,p_incarnation,p_digest,p_owner,p_agent))->>'audience' is distinct from 'owner'
 then raise exception 'runtime_binding_invalid'; end if;
 return atum_private.native_mac_publish_key(p_owner,p_agent,p_public_key,p_purpose,p_device,p_epoch);
end $$;
-- Old publishers cannot accidentally restore owner-wide keys. Upgrade their callers first.
create or replace function atum_private.native_mac_publish_key(p_owner uuid,p_agent uuid,p_public_key text,p_purpose text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin raise exception 'matrix_invalid' using detail='device_required'; end $$;
create or replace function atum.device_ssh_authorized_keys(p_owner uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if jsonb_typeof(p_input) is distinct from 'object' or p_input->>'operation' is distinct from 'ssh_authorized_keys'
    or not atum_private.work_uuid_ok(p_input->>'deviceServiceId')
    or atum_private.json_int(p_input->'enrollmentEpoch',1,2147483647) is null
    or (p_input ? 'purposes' and p_input->'purposes' is distinct from 'true'::jsonb)
    or exists(select 1 from jsonb_object_keys(p_input) k where k not in ('operation','deviceServiceId','enrollmentEpoch','purposes'))
    then raise exception 'matrix_invalid' using detail='invalid'; end if;
  perform 1 from atum_private.device_services d where d.owner_principal=p_owner
    and d.device_service_id=(p_input->>'deviceServiceId')::uuid and d.state='active'
    and d.enrollment_epoch=(p_input->>'enrollmentEpoch')::integer for share;
  if not found then raise exception 'matrix_denied'; end if;
  perform 1 from atum.principals where id=p_owner and kind='human' and state='active';
  if not found then raise exception 'matrix_denied'; end if;
  return coalesce((select jsonb_agg((jsonb_build_object('agentId',k.agent,'publicKey',k.public_key,
      'updatedAt',floor(extract(epoch from k.updated_at)*1000))
      || case when p_input->'purposes' = 'true'::jsonb then jsonb_build_object('purpose',k.purpose) else '{}'::jsonb end) order by k.agent,k.purpose)
    from atum_private.device_ssh_agent_keys k join atum.matrix_agents a on a.principal=k.agent and a.owner=k.owner and a.app_id is null
    join atum.principals p on p.id=a.principal and p.kind='agent' and p.state='active'
    join atum.assistants s on s.principal=a.principal and s.owner_principal=a.owner and s.status='active'
    join atum_private.agent_runtime r on r.agent=k.agent and r.owner=k.owner
      and r.runtime='hermes' and r.state='active' and r.desired='running'
      and r.computer=k.computer and r.incarnation=k.incarnation
    join atum_private.device_services d on d.device_service_id=k.device_service_id and d.owner_principal=k.owner
      and d.enrollment_epoch=k.enrollment_epoch and d.state='active' and atum_private.device_native_ssh(d) is not null
    where k.device_service_id=(p_input->>'deviceServiceId')::uuid
      and k.enrollment_epoch=(p_input->>'enrollmentEpoch')::integer and k.owner=p_owner
      and (p_input->'purposes' = 'true'::jsonb or k.purpose='shell')
      and atum_private.agent_runtime_enrolled(k.owner,k.agent)
      and not atum_private.company_runtime_eligible(k.owner,k.agent)),'[]'::jsonb);
end $$;

revoke all on function atum_private.native_mac_publish_key(uuid,uuid,text,text,uuid,integer) from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
revoke all on function atum.host_native_mac_publish_key(uuid,uuid,text,uuid,uuid,bigint,text,text,uuid,integer) from public,anon,authenticated,ledger_service,atum_drive_ingress;
grant execute on function atum.host_native_mac_publish_key(uuid,uuid,text,uuid,uuid,bigint,text,text,uuid,integer),
 atum.device_ssh_authorized_keys(uuid,jsonb) to service_role;
do $$ begin if exists(select 1 from pg_roles where rolname='atum_host_bridge') then
 grant execute on function atum.host_native_mac_publish_key(uuid,uuid,text,uuid,uuid,bigint,text,text,uuid,integer) to atum_host_bridge;
end if; end $$;
-- Reuse registry activity for automatic initial election; it is advisory, never authority.
create or replace function atum_private.native_mac_list(p_owner uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 return jsonb_build_object('deviceServices',coalesce((select jsonb_agg(
   atum_private.device_service_controller_json(d)
   || jsonb_build_object('lastSeenAt',d.fleet_observed_at)
   || case when atum_private.device_native_ssh(d) is null then '{}'::jsonb else
      jsonb_build_object('nativeSsh',atum_private.device_native_ssh(d)) end order by d.created_at,d.device_service_id)
 from (select * from atum_private.device_services where owner_principal=p_owner and state='active'
   order by created_at,device_service_id limit 64) d),'[]'::jsonb));
end $$;
commit;
