-- Cloudflare object journal. No credentials, client grants or client-chosen hostnames.
begin;
-- Server-owned hostname settings. Keep Shell prefix/suffix env identical to this singleton.
create table atum_private.mac_route_settings (
 singleton boolean primary key default true check(singleton),
 host_prefix text not null default 'mac-' check(host_prefix='' or host_prefix ~ '^[a-z0-9][a-z0-9-]{0,30}$'),
 host_suffix text not null default '.atumplatform.com'
 check(length(host_suffix)<=189 and host_suffix ~ '^([.][a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?){2,}$')
);
insert into atum_private.mac_route_settings(singleton) values(true);
alter table atum_private.mac_route_settings enable row level security;
revoke all on atum_private.mac_route_settings from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
create function atum_private.mac_host_valid(host text) returns boolean language sql stable security definer set search_path=pg_catalog,pg_temp as $$
 select coalesce(length(host)<=253 and left(host,length(prefix))=prefix and right(host,length(suffix))=suffix and
 left(host,length(host)-length(suffix)) ~ '^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$',false)
 from (select host_suffix suffix,host_prefix prefix from atum_private.mac_route_settings where singleton) s
$$;
-- A CHECK cannot consult settings. Preserve the completeness/key checks and validate hosts in a trigger.
alter table atum_private.device_services drop constraint device_services_ssh_complete;
alter table atum_private.device_services add constraint device_services_ssh_complete check (
 num_nonnulls(ssh_host,ssh_user,ssh_host_key,ssh_epoch,ssh_state,ssh_updated_at)=0 or
 (num_nonnulls(ssh_host,ssh_user,ssh_host_key,ssh_epoch,ssh_state,ssh_updated_at)=6
 and ssh_user ~ '^[a-z_][a-z0-9_-]{0,31}$'
 and atum_private.ssh_ed25519_valid(ssh_host_key) and ssh_epoch>=1 and ssh_state in ('active','revoked')));
create function atum_private.mac_route_host(label text) returns text language sql stable security definer set search_path=pg_catalog,pg_temp as $$
 select host_prefix||label||host_suffix from atum_private.mac_route_settings where singleton
$$;
create function atum_private.mac_host_validate() returns trigger language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 if new.ssh_host is not null and not atum_private.mac_host_valid(new.ssh_host) then raise exception 'invalid SSH hostname' using errcode='23514',constraint='device_services_ssh_host'; end if;
 return new;
end $$;
create trigger mac_host_validate before insert or update of ssh_host on atum_private.device_services
 for each row execute function atum_private.mac_host_validate();
revoke all on function atum_private.mac_route_host(text),atum_private.mac_host_valid(text),atum_private.mac_host_validate() from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
create table atum_private.mac_routes (
 environment text not null default 'prod' check(environment ~ '^[a-z][a-z0-9-]{0,15}$'),
 device uuid primary key, owner uuid not null, label text not null unique default replace(gen_random_uuid()::text,'-',''),
 tunnel_id text, dns_id text,
 state text not null check(state in ('pending','prepared','failed','teardown_pending','deleted')),
 fence uuid not null default gen_random_uuid(), lease_until timestamptz not null default now(),
 updated_at timestamptz not null default now(),
 check(label ~ '^[0-9a-f]{32}$'),
 check(tunnel_id is null or tunnel_id ~ '^[0-9a-f-]{36}$'),
 check(dns_id is null or dns_id ~ '^[0-9a-f]{32}$'),
 check(state<>'prepared' or (tunnel_id is not null and dns_id is not null))
);
alter table atum_private.mac_routes enable row level security;
revoke all on atum_private.mac_routes from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
-- A platform alert also works before the first agent runtime exists. Reuse 0460's
-- monitor read/send/ack and its Telegram/SES channels, with a reserved transport key.
create table atum_private.mac_route_capacity_alert (
 singleton boolean primary key default true check(singleton), since timestamptz not null,
 delivered_at timestamptz
);
alter table atum_private.mac_route_capacity_alert enable row level security;
revoke all on atum_private.mac_route_capacity_alert from public,anon,authenticated,service_role,ledger_monitor,ledger_service,atum_drive_ingress;
create function atum_private.mac_route_alert() returns void language sql security definer set search_path=pg_catalog,pg_temp as $$
 insert into atum_private.mac_route_capacity_alert(singleton,since) values(true,date_trunc('hour',clock_timestamp()))
 on conflict(singleton) do update set since=excluded.since
$$;
alter function atum.host_alert_monitor_pending() rename to host_alert_monitor_pending_pre_0513;
create function atum.host_alert_monitor_pending() returns setof jsonb language sql security definer set search_path=pg_catalog,pg_temp as $$
 select * from atum.host_alert_monitor_pending_pre_0513()
 union all
 select jsonb_build_object('agent','00000000-0000-4000-8000-000000000513','code','mac_route_capacity','since',since,'host','platform','occurrences',jsonb_build_array(since))
 from atum_private.mac_route_capacity_alert where delivered_at is null or delivered_at<since
$$;
alter function atum.host_alert_monitor_sent(uuid,text,jsonb) rename to host_alert_monitor_sent_pre_0513;
create function atum.host_alert_monitor_sent(p_agent uuid,p_code text,p_occurrences jsonb) returns void
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 if p_agent='00000000-0000-4000-8000-000000000513' and p_code='mac_route_capacity' then
 update atum_private.mac_route_capacity_alert set delivered_at=clock_timestamp()
 where since in (select value::timestamptz from jsonb_array_elements_text(p_occurrences));
 else perform atum.host_alert_monitor_sent_pre_0513(p_agent,p_code,p_occurrences); end if;
end $$;
revoke all on function atum_private.mac_route_alert(),atum.host_alert_monitor_pending_pre_0513(),atum.host_alert_monitor_sent_pre_0513(uuid,text,jsonb),atum.host_alert_monitor_pending(),atum.host_alert_monitor_sent(uuid,text,jsonb) from public,anon,authenticated,service_role,ledger_monitor,ledger_service,atum_drive_ingress;
grant execute on function atum.host_alert_monitor_pending(),atum.host_alert_monitor_sent(uuid,text,jsonb) to ledger_monitor;
-- Each step uses the owner's existing advisory lock; a fenced lease spans HTTP calls.
-- Global admission serializes the capacity reservation, including in-flight routes.
create function atum.mac_route_begin(p_owner uuid,p_device uuid,p_max integer,p_env text default 'prod') returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.mac_routes; d atum_private.device_services;
begin
 if p_env is null or p_env !~ '^[a-z][a-z0-9-]{0,15}$' then raise exception 'matrix_invalid'; end if;
 perform atum_private.device_ssh_owner(p_owner);
 select * into d from atum_private.device_services where device_service_id=p_device and owner_principal=p_owner for update;
 if not found then raise exception 'matrix_not_found'; end if;
 if d.state<>'active' then raise exception 'matrix_denied' using detail='revoked'; end if;
 if not ('terminal'=any(d.scopes)) then raise exception 'matrix_denied' using detail='not_eligible'; end if;
 perform pg_advisory_xact_lock(hashtextextended('atum.mac-capacity',0));
 select * into r from atum_private.mac_routes where device=p_device for update;
 if found and r.environment<>p_env then raise exception 'matrix_conflict'; end if;
 if found and r.state in ('failed','teardown_pending') and r.lease_until<=clock_timestamp() then
   update atum_private.mac_routes set fence=gen_random_uuid(),lease_until=clock_timestamp()+interval '5 minutes' where device=p_device returning * into r;
   return to_jsonb(r);
 end if;
 if found and r.state<>'deleted' and (r.state<>'prepared' or r.lease_until>clock_timestamp()) then
   return jsonb_build_object('error','mac_route_busy'); end if;
 if r.device is null or r.state='deleted' then
   if p_max is null or p_max<1 or (select count(*) from atum_private.mac_routes where state<>'deleted')>=p_max then
     -- Reuse the existing monitor -> Telegram/SES host-alert sink. No secret or host in payload.
     perform atum_private.mac_route_alert();
     return jsonb_build_object('error','mac_route_capacity');
   end if;
   insert into atum_private.mac_routes(device,owner,state,environment) values(p_device,p_owner,'pending',p_env)
   on conflict(device) do update set owner=excluded.owner,state='pending',label=replace(gen_random_uuid()::text,'-',''),tunnel_id=null,dns_id=null;
 end if;
 update atum_private.mac_routes set state='pending',fence=gen_random_uuid(),lease_until=clock_timestamp()+interval '5 minutes',updated_at=clock_timestamp()
 where device=p_device returning * into r;
 -- Reissue withdraws the old route until the new token has been returned.

 return to_jsonb(r);
end $$;
create function atum.mac_route_step(p_device uuid,p_fence uuid,p_action text,p_id text default null) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.mac_routes;
begin
 select * into r from atum_private.mac_routes where device=p_device;
 if not found then raise exception 'matrix_not_found'; end if;
 perform pg_advisory_xact_lock(hashtextextended('atum.device-services:'||r.owner::text,0));
 select * into r from atum_private.mac_routes where device=p_device for update;
 if r.fence<>p_fence then raise exception 'matrix_conflict'; end if;
 if p_action in ('tunnel','dns','prepared') then
   if r.state<>'pending' or r.lease_until<clock_timestamp() or not exists(select 1 from atum_private.device_services where device_service_id=p_device and state='active' and 'terminal'=any(scopes)) then raise exception 'matrix_conflict'; end if;
 elsif p_action not in ('failed','deleted','quota') then raise exception 'matrix_invalid'; end if;
 if p_action='quota' then
 perform atum_private.mac_route_alert();
 return to_jsonb(r);
 end if;
 if p_action='deleted' then
   delete from atum_private.mac_routes where device=p_device;
   return to_jsonb(r)||jsonb_build_object('state','deleted');
 end if;
 update atum_private.mac_routes set
 tunnel_id=case when p_action='tunnel' then p_id else tunnel_id end,
 dns_id=case when p_action='dns' then p_id else dns_id end,
 state=case when p_action in ('prepared','failed','deleted') then p_action else state end,
 lease_until=case when p_action in ('prepared','failed','deleted') then clock_timestamp() else lease_until end,
 updated_at=clock_timestamp() where device=p_device returning * into r;
 return to_jsonb(r);
end $$;
create function atum.mac_route_scan() returns jsonb language sql security definer set search_path=pg_catalog,pg_temp as $$
 select coalesce(jsonb_agg(to_jsonb(r)),'[]') from atum_private.mac_routes r
$$;
-- Cleanup claim invalidates a dead worker's fence before any external deletion.
create function atum.mac_route_cleanup_claim(p_device uuid,p_env text default null) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.mac_routes;
begin
 select * into r from atum_private.mac_routes where device=p_device;
 if not found then return null; end if;
 perform pg_advisory_xact_lock(hashtextextended('atum.device-services:'||r.owner::text,0));
 select * into r from atum_private.mac_routes where device=p_device for update;
 if (p_env is not null and r.environment is distinct from p_env) or r.state in ('prepared','deleted') or r.lease_until>clock_timestamp() then return null; end if;
 update atum_private.mac_routes set fence=gen_random_uuid(),state='teardown_pending',lease_until=clock_timestamp()+interval '5 minutes'
 where device=p_device returning * into r;
 return to_jsonb(r);
end $$;
-- SQL withdrawal always survives Shell crash, erasure and direct RPC callers.
create function atum_private.mac_route_withdraw() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 if TG_OP<>'DELETE' and new.state<>'revoked' and new.ssh_state is distinct from 'revoked' then return null; end if;
 update atum_private.mac_routes set state='teardown_pending',updated_at=clock_timestamp()
 where device=old.device_service_id and state<>'deleted';
 return null;
end $$;
create trigger mac_route_withdraw after update of state,ssh_state or delete on atum_private.device_services
 for each row execute function atum_private.mac_route_withdraw();
create or replace function atum.device_ssh_enroll(p_owner uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare d atum_private.device_services;
begin
  if p_input is null or jsonb_typeof(p_input) is distinct from 'object' or p_input->>'operation' is distinct from 'ssh_enroll'
    or coalesce(p_input->>'deviceServiceId','') !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
    or jsonb_typeof(p_input->'enrollmentEpoch') is distinct from 'number'
    or coalesce(p_input->>'enrollmentEpoch','') !~ '^[1-9][0-9]{0,9}$'
    or not atum_private.mac_host_valid(p_input->>'host')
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
  if not exists(select 1 from atum_private.mac_routes r where r.device=d.device_service_id and r.state='prepared' and atum_private.mac_route_host(r.label)=p_input->>'host') then raise exception 'matrix_denied' using detail='not_prepared'; end if;
  if d.ssh_state is distinct from 'active' or d.ssh_epoch is distinct from d.enrollment_epoch
    or d.ssh_host is distinct from p_input->>'host' or d.ssh_user is distinct from p_input->>'user' or d.ssh_host_key is distinct from p_input->>'hostKey' then
    update atum_private.device_services set ssh_host=p_input->>'host',ssh_user=p_input->>'user',ssh_host_key=p_input->>'hostKey',
      ssh_epoch=enrollment_epoch,ssh_state='active',ssh_updated_at=clock_timestamp() where device_service_id=d.device_service_id returning * into d;
  end if;
  return jsonb_build_object('deviceServiceId',d.device_service_id,'nativeSsh',atum_private.device_native_ssh(d));
end $$;

create or replace function atum_private.device_native_ssh(d atum_private.device_services) returns jsonb
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
 select case when d.state='active' and 'terminal'=any(d.scopes) and d.ssh_state='active' and d.ssh_epoch=d.enrollment_epoch
 and exists(select 1 from atum_private.mac_routes r where r.device=d.device_service_id and r.state='prepared' and atum_private.mac_route_host(r.label)=d.ssh_host)
 then jsonb_build_object('host',d.ssh_host,'user',d.ssh_user,'knownHost',d.ssh_host_key,'epoch',d.ssh_epoch) end
$$;
create or replace function atum.device_ssh_revoke(p_owner uuid,p_input jsonb) returns jsonb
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
  update atum_private.mac_routes set state='teardown_pending',updated_at=clock_timestamp() where device=d.device_service_id and state<>'deleted';
  return jsonb_build_object('deviceServiceId',d.device_service_id,'state','revoked');
end $$;

-- Pin the predecessor's exact source before wrapping the account eraser.
do $$ begin
 if md5((select prosrc from pg_proc where oid=to_regprocedure('atum_private.operator_erase_account_provider_location_state(uuid)'))) is distinct from '14f98ae362e1027cad0cacb3d99c3bcb' then
 raise exception '0513 predecessor drift: 0508 account eraser'; end if;
end $$;
alter function atum_private.operator_erase_account_provider_location_state(uuid) rename to operator_erase_account_pre_0513;
create function atum_private.operator_erase_account_provider_location_state(p_owner uuid) returns boolean
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare prior boolean; had boolean;
begin
 perform atum_private.cloud_owner_serial(p_owner);
 perform pg_advisory_xact_lock(hashtextextended('atum.device-services:'||p_owner::text,0));
 prior:=atum_private.operator_erase_account_pre_0513(p_owner);
 update atum_private.mac_routes set state='teardown_pending',updated_at=clock_timestamp() where owner=p_owner and state<>'deleted';
 had:=found;
 delete from atum_private.device_ssh_agent_keys where owner=p_owner or agent=p_owner;
 update atum_private.device_services set ssh_state='revoked' where owner_principal=p_owner and ssh_state='active';
 return prior or had;
end $$;
revoke all on function atum_private.operator_erase_account_provider_location_state(uuid),atum_private.operator_erase_account_pre_0513(uuid),atum_private.mac_route_withdraw() from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
revoke all on function atum.mac_route_begin(uuid,uuid,integer,text),atum.mac_route_step(uuid,uuid,text,text),atum.mac_route_scan(),atum.mac_route_cleanup_claim(uuid,text) from public,anon,authenticated,ledger_service,atum_drive_ingress;
grant execute on function atum.mac_route_begin(uuid,uuid,integer,text),atum.mac_route_step(uuid,uuid,text,text),atum.mac_route_scan(),atum.mac_route_cleanup_claim(uuid,text) to service_role;
commit;
