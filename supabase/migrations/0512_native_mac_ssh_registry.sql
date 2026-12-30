-- Native Hermes SSH registry. Public keys only. Legacy list serialization is unchanged.
begin;
create function atum_private.ssh_ed25519_valid(p_key text) returns boolean
language plpgsql immutable set search_path=pg_catalog,pg_temp as $$
declare b bytea;
begin
  if p_key is null or length(p_key)<>80 or p_key !~ '^ssh-ed25519 [A-Za-z0-9+/]{68}$' then return false; end if;
  b:=decode(substr(p_key,13),'base64');
  return octet_length(b)=51 and substr(b,1,19)='\x0000000b7373682d6564323535313900000020'::bytea;
exception when others then return false;
end $$;
alter table atum_private.device_services
  add column ssh_host text,
  add column ssh_user text,
  add column ssh_host_key text,
  add column ssh_epoch integer,
  add column ssh_state text,
  add column ssh_updated_at timestamptz,
  add constraint device_services_ssh_complete check (
    num_nonnulls(ssh_host,ssh_user,ssh_host_key,ssh_epoch,ssh_state,ssh_updated_at)=0 or
    (num_nonnulls(ssh_host,ssh_user,ssh_host_key,ssh_epoch,ssh_state,ssh_updated_at)=6
      and length(ssh_host)<=253
      and ssh_host ~ '^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?[.]mac[.]atumplatform[.]com$'
      and ssh_user ~ '^[a-z_][a-z0-9_-]{0,31}$'
      and atum_private.ssh_ed25519_valid(ssh_host_key) and ssh_epoch>=1 and ssh_state in ('active','revoked')));
create table atum_private.device_ssh_agent_keys (
  owner uuid not null references atum.principals(id) on delete restrict,
  agent uuid not null references atum.principals(id) on delete restrict,
  public_key text not null check (atum_private.ssh_ed25519_valid(public_key)),
  updated_at timestamptz not null default clock_timestamp(),
  primary key(owner,agent),
  unique(owner,public_key)
);
-- Assistant status is the existing retirement lifecycle boundary.
create function atum_private.device_ssh_key_retire() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  delete from atum_private.device_ssh_agent_keys where agent=new.principal;
  return new;
end $$;
create trigger device_ssh_key_retire after update of status on atum.assistants
  for each row when (new.status='retired') execute function atum_private.device_ssh_key_retire();
revoke all on function atum_private.device_ssh_key_retire() from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
alter table atum_private.device_ssh_agent_keys enable row level security;
revoke all on atum_private.device_ssh_agent_keys from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

create function atum_private.device_native_ssh(d atum_private.device_services) returns jsonb
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select case when d.state='active' and 'terminal'=any(d.scopes) and d.ssh_state='active' and d.ssh_epoch=d.enrollment_epoch
    then jsonb_build_object('host',d.ssh_host,'user',d.ssh_user,'knownHost',d.ssh_host_key,'epoch',d.ssh_epoch) end
$$;
-- Shared guards retain the existing controller binding and enrollment authority.
create function atum_private.device_ssh_controller_owner(p_controller uuid,p_digest text,p_executor uuid) returns atum_private.cloud_enrollments
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare e atum_private.cloud_enrollments;
begin
  perform atum.cloud_controller_mas_binding(p_controller,p_executor,p_digest);
  select * into e from atum_private.cloud_enrollments where executor=p_executor and controller=p_controller for share;
  if not found or e.kind<>'cloud' or e.state<>'active' or e.trust<>'trusted' then
    raise exception 'matrix_denied' using detail='not_eligible'; end if;
  perform 1 from atum.principals where id=e.owner and kind='human' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  return e;
end $$;
create function atum_private.device_ssh_owner(p_owner uuid) returns void
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  perform pg_advisory_xact_lock(hashtextextended('atum.device-services:'||p_owner::text,0));
  perform 1 from atum.principals where id=p_owner and kind='human' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
end $$;
create function atum.cloud_controller_devices_list_native(p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_owner uuid;
begin
  if p_input is null or jsonb_typeof(p_input) is distinct from 'object' or p_input->>'operation' is distinct from 'list_native'
    or p_input->>'executorId' is distinct from p_executor::text
    or exists(select 1 from jsonb_object_keys(p_input) k where k not in ('executorId','operation')) then
    raise exception 'matrix_invalid' using detail='invalid'; end if;
  v_owner:=(atum_private.device_ssh_controller_owner(p_controller,p_credential_digest,p_executor)).owner;
  return jsonb_build_object('deviceServices',coalesce((select jsonb_agg(
    atum_private.device_service_controller_json(d)||case when atum_private.device_native_ssh(d) is null then '{}'::jsonb
      else jsonb_build_object('nativeSsh',atum_private.device_native_ssh(d)) end order by d.created_at,d.device_service_id)
    from (select * from atum_private.device_services where owner_principal=v_owner and state='active'
      order by created_at,device_service_id limit 64) d),'[]'::jsonb));
end $$;
create function atum.cloud_controller_ssh_publish_key(p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb) returns jsonb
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
  perform 1 from atum.matrix_agents a join atum.principals p on p.id=a.principal
    join atum.assistants s on s.principal=a.principal and s.owner_principal=a.owner
    where a.owner=v_owner and a.principal=v_agent and a.app_id is null and p.kind='agent' and p.state='active' and s.status='active'
    for share of a,p,s;
  if not found then raise exception 'matrix_denied' using detail='not_eligible'; end if;
  insert into atum_private.device_ssh_agent_keys(owner,agent,public_key) values(v_owner,v_agent,p_input->>'publicKey')
    on conflict(owner,agent) do update set public_key=excluded.public_key,
      updated_at=case when device_ssh_agent_keys.public_key=excluded.public_key then device_ssh_agent_keys.updated_at else clock_timestamp() end
    returning * into v_key;
  return jsonb_build_object('agentId',v_key.agent,'publicKey',v_key.public_key,'updatedAt',floor(extract(epoch from v_key.updated_at)*1000));
exception when unique_violation then
  raise exception 'matrix_conflict' using errcode='PT409',detail='key_conflict';
end $$;
create function atum.device_ssh_enroll(p_owner uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare d atum_private.device_services;
begin
  if p_input is null or jsonb_typeof(p_input) is distinct from 'object' or p_input->>'operation' is distinct from 'ssh_enroll'
    or coalesce(p_input->>'deviceServiceId','') !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
    or jsonb_typeof(p_input->'enrollmentEpoch') is distinct from 'number'
    or coalesce(p_input->>'enrollmentEpoch','') !~ '^[1-9][0-9]{0,9}$'
    or coalesce(p_input->>'host','') !~ '^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?[.]mac[.]atumplatform[.]com$'
    or length(p_input->>'host')>253 or coalesce(p_input->>'user','') !~ '^[a-z_][a-z0-9_-]{0,31}$'
    or not atum_private.ssh_ed25519_valid(p_input->>'hostKey')
    or exists(select 1 from jsonb_object_keys(p_input) k where k not in ('operation','deviceServiceId','enrollmentEpoch','host','user','hostKey')) then
    raise exception 'matrix_invalid' using detail='invalid'; end if;
  perform atum_private.device_ssh_owner(p_owner);
  select * into d from atum_private.device_services where device_service_id=(p_input->>'deviceServiceId')::uuid and owner_principal=p_owner for update;
  if not found then raise exception 'matrix_not_found'; end if;
  if d.state<>'active' then raise exception 'matrix_denied' using detail='revoked'; end if;
  if not ('terminal'=any(d.scopes)) then raise exception 'matrix_denied' using detail='not_eligible'; end if;
  if (p_input->>'enrollmentEpoch')::numeric<>d.enrollment_epoch then raise exception 'matrix_conflict' using errcode='PT409',detail='stale_enrollment'; end if;
  if d.ssh_state is distinct from 'active' or d.ssh_epoch is distinct from d.enrollment_epoch
    or d.ssh_host is distinct from p_input->>'host' or d.ssh_user is distinct from p_input->>'user' or d.ssh_host_key is distinct from p_input->>'hostKey' then
    update atum_private.device_services set ssh_host=p_input->>'host',ssh_user=p_input->>'user',ssh_host_key=p_input->>'hostKey',
      ssh_epoch=enrollment_epoch,ssh_state='active',ssh_updated_at=clock_timestamp() where device_service_id=d.device_service_id returning * into d;
  end if;
  return jsonb_build_object('deviceServiceId',d.device_service_id,'nativeSsh',atum_private.device_native_ssh(d));
end $$;
create function atum.device_ssh_revoke(p_owner uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare d atum_private.device_services;
begin
  if p_input is null or jsonb_typeof(p_input) is distinct from 'object' or p_input->>'operation' is distinct from 'ssh_revoke'
    or coalesce(p_input->>'deviceServiceId','') !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
    or exists(select 1 from jsonb_object_keys(p_input) k where k not in ('operation','deviceServiceId')) then raise exception 'matrix_invalid' using detail='invalid'; end if;
  perform atum_private.device_ssh_owner(p_owner);
  select * into d from atum_private.device_services where device_service_id=(p_input->>'deviceServiceId')::uuid and owner_principal=p_owner for update;
  if not found then raise exception 'matrix_not_found'; end if;
  if d.ssh_state='active' then
    update atum_private.device_services set ssh_state='revoked',ssh_updated_at=clock_timestamp() where device_service_id=d.device_service_id;
  end if;
  return jsonb_build_object('deviceServiceId',d.device_service_id,'state','revoked');
end $$;
create function atum.device_ssh_authorized_keys(p_owner uuid,p_input jsonb) returns jsonb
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
    where k.owner=p_owner),'[]'::jsonb);
end $$;
revoke all on function atum_private.ssh_ed25519_valid(text),atum_private.device_native_ssh(atum_private.device_services),
  atum_private.device_ssh_controller_owner(uuid,text,uuid),atum_private.device_ssh_owner(uuid)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
revoke all on function atum.cloud_controller_devices_list_native(uuid,text,uuid,jsonb),atum.cloud_controller_ssh_publish_key(uuid,text,uuid,jsonb),
  atum.device_ssh_enroll(uuid,jsonb),atum.device_ssh_revoke(uuid,jsonb),atum.device_ssh_authorized_keys(uuid,jsonb)
  from public,anon,authenticated,ledger_service,atum_drive_ingress;
grant execute on function atum.cloud_controller_devices_list_native(uuid,text,uuid,jsonb),atum.cloud_controller_ssh_publish_key(uuid,text,uuid,jsonb),
  atum.device_ssh_enroll(uuid,jsonb),atum.device_ssh_revoke(uuid,jsonb),atum.device_ssh_authorized_keys(uuid,jsonb) to service_role;
commit;
