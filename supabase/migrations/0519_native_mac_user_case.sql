-- 0517 selection-authoritative and 0518 morning-brief are allocated on sibling refs.
-- Preserve exact account case; only ASCII uppercase is added to the existing grammar.
begin;
alter table atum_private.device_services drop constraint device_services_ssh_complete;
alter table atum_private.device_services add constraint device_services_ssh_complete check (
 num_nonnulls(ssh_host,ssh_user,ssh_host_key,ssh_epoch,ssh_state,ssh_updated_at)=0 or
 (num_nonnulls(ssh_host,ssh_user,ssh_host_key,ssh_epoch,ssh_state,ssh_updated_at)=6
 and ssh_user collate "C" ~ '^[A-Za-z_][A-Za-z0-9_-]{0,31}$'
 and atum_private.ssh_ed25519_valid(ssh_host_key) and ssh_epoch>=1 and ssh_state in ('active','revoked')));
create or replace function atum.device_ssh_enroll(p_owner uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare d atum_private.device_services;
begin
  if p_input is null or jsonb_typeof(p_input) is distinct from 'object' or p_input->>'operation' is distinct from 'ssh_enroll'
    or coalesce(p_input->>'deviceServiceId','') !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
    or jsonb_typeof(p_input->'enrollmentEpoch') is distinct from 'number'
    or coalesce(p_input->>'enrollmentEpoch','') !~ '^[1-9][0-9]{0,9}$'
    or not atum_private.mac_host_valid(p_input->>'host')
    or jsonb_typeof(p_input->'user') is distinct from 'string'
    or length(p_input->>'host')>253 or coalesce(p_input->>'user','') collate "C" !~ '^[A-Za-z_][A-Za-z0-9_-]{0,31}$'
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

-- CREATE OR REPLACE retains ownership and existing EXECUTE ACLs.
commit;
