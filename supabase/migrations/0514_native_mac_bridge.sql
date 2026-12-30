-- Host-native SSH adapter; shared 0512 behavior, no controller credential on S2.
begin;
alter table atum_private.device_ssh_agent_keys add column computer uuid, add column incarnation uuid;
-- Existing unbound keys are withdrawn when a runtime binding is created or moved.
create function atum_private.native_mac_key_withdraw() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 if TG_OP='UPDATE' and (new.computer,new.incarnation) is not distinct from (old.computer,old.incarnation)
 then return null; end if;
 delete from atum_private.device_ssh_agent_keys where agent=coalesce(new.agent,old.agent);
 return null;
end $$;
create trigger native_mac_key_withdraw after insert or delete or update of computer,incarnation
 on atum_private.agent_runtime for each row execute function atum_private.native_mac_key_withdraw();
revoke all on function atum_private.native_mac_key_withdraw() from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

create function atum_private.native_mac_list(p_owner uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_owner uuid:=p_owner;
begin
  return jsonb_build_object('deviceServices',coalesce((select jsonb_agg(
    atum_private.device_service_controller_json(d)||case when atum_private.device_native_ssh(d) is null then '{}'::jsonb
      else jsonb_build_object('nativeSsh',atum_private.device_native_ssh(d)) end order by d.created_at,d.device_service_id)
    from (select * from atum_private.device_services where owner_principal=v_owner and state='active'
      order by created_at,device_service_id limit 64) d),'[]'::jsonb));
end $$;
create function atum_private.native_mac_publish_key(p_owner uuid,p_agent uuid,p_public_key text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_owner uuid:=p_owner; v_agent uuid:=p_agent; v_key atum_private.device_ssh_agent_keys; v_runtime atum_private.agent_runtime;
begin
  if not atum_private.ssh_ed25519_valid(p_public_key) then raise exception 'matrix_invalid' using detail='invalid'; end if;
  perform 1 from atum.matrix_agents a join atum.principals p on p.id=a.principal
    join atum.assistants s on s.principal=a.principal and s.owner_principal=a.owner
    where a.owner=v_owner and a.principal=v_agent and a.app_id is null and p.kind='agent' and p.state='active' and s.status='active'
    for share of a,p,s;
  if not found then raise exception 'matrix_denied' using detail='not_eligible'; end if;
  -- Lock the binding through publication so a concurrent move withdraws this key.
  select * into v_runtime from atum_private.agent_runtime where agent=v_agent and owner=v_owner for share;
  insert into atum_private.device_ssh_agent_keys(owner,agent,public_key,computer,incarnation)
    values(v_owner,v_agent,p_public_key,v_runtime.computer,v_runtime.incarnation)
    on conflict(owner,agent) do update set public_key=excluded.public_key,computer=excluded.computer,incarnation=excluded.incarnation,
      updated_at=case when device_ssh_agent_keys.public_key=excluded.public_key then device_ssh_agent_keys.updated_at else clock_timestamp() end
    returning * into v_key;
  return jsonb_build_object('agentId',v_key.agent,'publicKey',v_key.public_key,'updatedAt',floor(extract(epoch from v_key.updated_at)*1000));
exception when unique_violation then
  raise exception 'matrix_conflict' using errcode='PT409',detail='key_conflict';
end $$;
create or replace function atum.cloud_controller_devices_list_native(p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_owner uuid;
begin
  if p_input is null or jsonb_typeof(p_input) is distinct from 'object' or p_input->>'operation' is distinct from 'list_native'
    or p_input->>'executorId' is distinct from p_executor::text
    or exists(select 1 from jsonb_object_keys(p_input) k where k not in ('executorId','operation')) then
    raise exception 'matrix_invalid' using detail='invalid'; end if;
  v_owner:=(atum_private.device_ssh_controller_owner(p_controller,p_credential_digest,p_executor)).owner;
  return atum_private.native_mac_list(v_owner);
end $$;
create or replace function atum.cloud_controller_ssh_publish_key(p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare e atum_private.cloud_enrollments; v_owner uuid; v_agent uuid; v_key atum_private.device_ssh_agent_keys;
begin
  if p_input is null or jsonb_typeof(p_input) is distinct from 'object' or p_input->>'operation' is distinct from 'ssh_publish_key'
    or p_input->>'executorId' is distinct from p_executor::text
    or coalesce(p_input->>'agentId','') !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
    or not atum_private.ssh_ed25519_valid(p_input->>'publicKey')
    or exists(select 1 from jsonb_object_keys(p_input) k where k not in ('executorId','operation','agentId','publicKey')) then
    raise exception 'matrix_invalid' using detail='invalid'; end if;
  e:=atum_private.device_ssh_controller_owner(p_controller,p_credential_digest,p_executor);
  v_owner:=e.owner;
  v_agent:=(p_input->>'agentId')::uuid;
  if v_agent is distinct from e.agent then raise exception 'matrix_denied' using detail='not_eligible'; end if;
  return atum_private.native_mac_publish_key(v_owner,v_agent,p_input->>'publicKey');
end $$;
create function atum.host_native_mac_list(p_computer uuid,p_incarnation uuid,p_digest text,
 p_owner uuid,p_agent uuid,p_generation bigint) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 -- Preserve the lifecycle lock order before taking the runtime row lock.
 perform pg_advisory_xact_lock_shared(hashtextextended('atum.answering:'||p_agent::text,0));
 perform 1 from atum_private.agent_runtime where agent=p_agent for share;
 perform atum.host_model_key_check(p_computer,p_incarnation,p_digest,p_owner,p_agent,p_generation);
 if (atum_private.host_bridge_binding(p_computer,p_incarnation,p_digest,p_owner,p_agent))->>'audience' is distinct from 'owner'
 then raise exception 'runtime_binding_invalid'; end if;
 return atum_private.native_mac_list(p_owner);
end $$;
create function atum.host_native_mac_publish_key(p_computer uuid,p_incarnation uuid,p_digest text,
 p_owner uuid,p_agent uuid,p_generation bigint,p_public_key text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 -- Preserve the lifecycle lock order before taking the runtime row lock.
 perform pg_advisory_xact_lock_shared(hashtextextended('atum.answering:'||p_agent::text,0));
 perform 1 from atum_private.agent_runtime where agent=p_agent for share;
 perform atum.host_model_key_check(p_computer,p_incarnation,p_digest,p_owner,p_agent,p_generation);
 if (atum_private.host_bridge_binding(p_computer,p_incarnation,p_digest,p_owner,p_agent))->>'audience' is distinct from 'owner'
 then raise exception 'runtime_binding_invalid'; end if;
 return atum_private.native_mac_publish_key(p_owner,p_agent,p_public_key);
end $$;
revoke all on function atum_private.native_mac_list(uuid),atum_private.native_mac_publish_key(uuid,uuid,text)
 from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
revoke all on function atum.host_native_mac_list(uuid,uuid,text,uuid,uuid,bigint),
 atum.host_native_mac_publish_key(uuid,uuid,text,uuid,uuid,bigint,text)
 from public,anon,authenticated,ledger_service,atum_drive_ingress;
grant execute on function atum.host_native_mac_list(uuid,uuid,text,uuid,uuid,bigint),
 atum.host_native_mac_publish_key(uuid,uuid,text,uuid,uuid,bigint,text) to service_role;
create or replace function atum.device_ssh_authorized_keys(p_owner uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if p_input is distinct from '{"operation":"ssh_authorized_keys"}'::jsonb then raise exception 'matrix_invalid' using detail='invalid'; end if;
  perform 1 from atum.principals where id=p_owner and kind='human' and state='active';
  if not found then raise exception 'matrix_denied'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('agentId',k.agent,'publicKey',k.public_key,
      'updatedAt',floor(extract(epoch from k.updated_at)*1000)) order by k.agent)
    from atum_private.device_ssh_agent_keys k join atum.matrix_agents a on a.principal=k.agent and a.owner=k.owner and a.app_id is null
    join atum.principals p on p.id=a.principal and p.kind='agent' and p.state='active'
    join atum.assistants s on s.principal=a.principal and s.owner_principal=a.owner and s.status='active'
    left join atum_private.agent_runtime r on r.agent=k.agent and r.owner=k.owner
    where k.owner=p_owner and k.computer is not distinct from r.computer
      and k.incarnation is not distinct from r.incarnation),'[]'::jsonb);
end $$;
commit;
