-- Rollback 0647: restore 0427 device_service_json verbatim and drop S2 SSH liveness objects.
begin;
set local lock_timeout = '5s';

-- Restore 0427 atum_private.device_service_json verbatim before dropping ssh_device_liveness.
create or replace function atum_private.device_service_json(d atum_private.device_services) returns jsonb
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select jsonb_build_object('deviceServiceId',d.device_service_id,'displayName',d.display_name,'platform',d.platform,
    'identityKeyId',d.identity_key_id,'approvalKeyId',d.approval_key_id,
    'matrix',jsonb_build_object('deviceId',d.matrix_device_id,'fingerprint',d.matrix_fingerprint),
    'enrollmentEpoch',d.enrollment_epoch,'scopes',to_jsonb(d.scopes),'pinnedControllerKeys',to_jsonb(d.pinned_controller_keys),
    'state',d.state,'revokeSeq',d.revoke_seq,'createdAt',floor(extract(epoch from d.created_at)*1000),
    'rotatedAt',case when d.rotated_at is null then null else floor(extract(epoch from d.rotated_at)*1000) end,
    'revokedAt',case when d.revoked_at is null then null else floor(extract(epoch from d.revoked_at)*1000) end)
    || case when d.fleet_observed_at is null then '{}'::jsonb else
      jsonb_build_object('presence',jsonb_build_object('connected',d.state='active' and d.fleet_connected
        and d.fleet_observed_at>floor(extract(epoch from clock_timestamp())*1000)::bigint-90000
        and exists(select 1 from atum_private.cloud_enrollments e join atum_private.cloud_controllers c on c.id=e.controller
          where e.executor=d.fleet_executor and e.controller=d.fleet_controller and e.owner=d.owner_principal
            and e.state='active' and e.trust='trusted' and c.active and c.retired_at is null),
        'lastSeenAt',least(d.fleet_observed_at,floor(extract(epoch from clock_timestamp())*1000)::bigint)))
      || case when d.fleet_sources is null then '{}'::jsonb else
        jsonb_build_object('sourceProtocol',1,'sources',d.fleet_sources) end end
$$;
revoke all on function atum_private.device_service_json(atum_private.device_services)
  from public, anon, authenticated, service_role, ledger_service, atum_drive_ingress;

drop function if exists atum.device_service_ssh_heartbeat(uuid, jsonb);
drop trigger if exists ssh_device_liveness_device_revoked on atum_private.device_services;
drop function if exists atum_private.ssh_device_liveness_device_revoked();
drop table if exists atum_private.ssh_device_liveness;

notify pgrst, 'reload schema';
commit;
