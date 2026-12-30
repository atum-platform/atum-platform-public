-- A4: exact device and enrollment key custody; withdraw legacy owner-wide authority.
begin;
set local lock_timeout='5s';
delete from atum_private.device_ssh_agent_keys;
alter table atum_private.device_ssh_agent_keys add column device_service_id uuid not null references atum_private.device_services(device_service_id) on delete cascade,
 add column enrollment_epoch integer not null check(enrollment_epoch>0);
alter table atum_private.device_ssh_agent_keys drop constraint device_ssh_agent_keys_pkey;
alter table atum_private.device_ssh_agent_keys add primary key(owner,agent,purpose,device_service_id,enrollment_epoch);
create index device_ssh_agent_keys_device on atum_private.device_ssh_agent_keys(device_service_id,enrollment_epoch);
-- Re-enrolling SSH can reuse the device epoch. Withdraw old keys permanently
-- when that route is revoked, while holding the same device row publication locks.
create function atum_private.native_mac_device_key_withdraw() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 delete from atum_private.device_ssh_agent_keys where device_service_id=old.device_service_id;
 return null;
end $$;
revoke all on function atum_private.native_mac_device_key_withdraw() from public,anon,authenticated,service_role;
create trigger native_mac_device_key_withdraw
after update of owner_principal,enrollment_epoch,state,ssh_state on atum_private.device_services
for each row when (old.owner_principal is distinct from new.owner_principal
 or old.enrollment_epoch is distinct from new.enrollment_epoch
 or (old.state='active' and new.state is distinct from 'active')
 or (old.ssh_state='active' and new.ssh_state is distinct from 'active'))
execute function atum_private.native_mac_device_key_withdraw();
create or replace function atum_private.native_mac_publish_key(p_owner uuid,p_agent uuid,p_public_key text,p_purpose text,p_device uuid,p_epoch integer) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_owner uuid:=p_owner; v_agent uuid:=p_agent; v_key atum_private.device_ssh_agent_keys; v_runtime atum_private.agent_runtime;
begin
  if p_purpose is null or p_purpose not in ('shell','relay') then raise exception 'matrix_invalid'; end if;
  if not atum_private.ssh_ed25519_valid(p_public_key) then raise exception 'matrix_invalid' using detail='invalid'; end if;
  perform 1 from atum.matrix_agents a join atum.principals p on p.id=a.principal
    join atum.assistants s on s.principal=a.principal and s.owner_principal=a.owner
    where a.owner=v_owner and a.principal=v_agent and a.app_id is null and p.kind='agent' and p.state='active' and s.status='active'
    for share of a,p,s;
  if not found then raise exception 'matrix_denied' using detail='not_eligible'; end if;
  perform 1 from atum_private.device_services d where d.device_service_id=p_device
    and d.owner_principal=p_owner and d.state='active' and d.enrollment_epoch=p_epoch
    and atum_private.device_native_ssh(d) is not null for share;
  if not found then raise exception 'matrix_denied' using detail='not_eligible'; end if;
  -- Lock the binding through publication so a concurrent move withdraws this key.
  select * into v_runtime from atum_private.agent_runtime where agent=v_agent and owner=v_owner for share;
  insert into atum_private.device_ssh_agent_keys(owner,agent,public_key,computer,incarnation,purpose,device_service_id,enrollment_epoch)
    values(v_owner,v_agent,p_public_key,v_runtime.computer,v_runtime.incarnation,p_purpose,p_device,p_epoch)
    on conflict(owner,agent,purpose,device_service_id,enrollment_epoch) do update set public_key=excluded.public_key,computer=excluded.computer,incarnation=excluded.incarnation,
      updated_at=case when device_ssh_agent_keys.public_key=excluded.public_key then device_ssh_agent_keys.updated_at else clock_timestamp() end
    returning * into v_key;
  return jsonb_build_object('agentId',v_key.agent,'publicKey',v_key.public_key,'updatedAt',floor(extract(epoch from v_key.updated_at)*1000));
exception when unique_violation then
  raise exception 'matrix_conflict' using errcode='PT409',detail='key_conflict';
end $$;
create function atum.host_native_mac_publish_key(p_computer uuid,p_incarnation uuid,p_digest text,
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
    left join atum_private.agent_runtime r on r.agent=k.agent and r.owner=k.owner
    join atum_private.device_services d on d.device_service_id=k.device_service_id and d.owner_principal=k.owner
      and d.enrollment_epoch=k.enrollment_epoch and d.state='active' and atum_private.device_native_ssh(d) is not null
    where k.device_service_id=(p_input->>'deviceServiceId')::uuid
      and k.enrollment_epoch=(p_input->>'enrollmentEpoch')::integer and k.owner=p_owner and (p_input->'purposes' = 'true'::jsonb or k.purpose='shell') and k.computer is not distinct from r.computer
      and k.incarnation is not distinct from r.incarnation),'[]'::jsonb);
end $$;

revoke all on function atum_private.native_mac_publish_key(uuid,uuid,text,text,uuid,integer) from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
revoke all on function atum.host_native_mac_publish_key(uuid,uuid,text,uuid,uuid,bigint,text,text,uuid,integer) from public,anon,authenticated,ledger_service,atum_drive_ingress;
grant execute on function atum.host_native_mac_publish_key(uuid,uuid,text,uuid,uuid,bigint,text,text,uuid,integer) to service_role;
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
