-- Rollback 0606: restore 0596 work_mac_order and drop liveness + bootstrap objects.
begin;
set local lock_timeout = '5s';

drop function if exists atum.matrix_agents_model_bootstrap(uuid, uuid[], boolean);
drop function if exists atum.device_service_work_account_snapshot(uuid);
drop function if exists atum_private.work_account_snapshot_json(uuid);
drop function if exists atum_private.work_snapshot_revision(uuid, uuid[]);
drop function if exists atum.device_service_work_plan_eligibility_with_machines_read(uuid, uuid, text[]);
drop function if exists atum_private.work_plan_eligibility_with_machines_json(uuid, uuid, text[]);
drop function if exists atum.device_service_work_heartbeat(uuid, jsonb);

-- Restore 0596 work_mac_order verbatim before dropping work_device_liveness_view.
create or replace function atum_private.work_mac_order(p_owner uuid) returns table (device_service_id uuid, ord bigint)
language sql stable security invoker set search_path = pg_catalog, pg_temp as $$
  select r.device_service_id, row_number() over (order by r.tier, r.bucket desc, r.created_at, r.device_service_id)
  from (
    select d.device_service_id, d.created_at,
      case when d.display_name ~* '(macbook|laptop|notebook)'
        then case when coalesce(p.keep_awake, false) then 1 else 2 end
        else case when coalesce(p.keep_awake, true) then 0 else 1 end end as tier,
      floor(extract(epoch from greatest(
        coalesce(p.reported_at, 'epoch'::timestamptz),
        coalesce((select max(f.recorded_at) from atum_private.work_subscription_facts f where f.device_service_id = d.device_service_id
          and f.provider <> 'opencode-go'), 'epoch'::timestamptz)
      )) / 3600) as bucket
    from atum_private.device_services d
    left join atum_private.device_service_power p on p.device_service_id = d.device_service_id
    where d.owner_principal = p_owner and d.state = 'active'
  ) r
$$;

drop function if exists atum_private.work_device_liveness_view(uuid);
drop trigger if exists work_device_liveness_device_revoked on atum_private.device_services;
drop function if exists atum_private.work_device_liveness_device_revoked();
drop table if exists atum_private.work_device_liveness;

commit;
