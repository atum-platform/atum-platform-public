-- Wave 3 Item 14 (0668): Bootstrap helper plan reuse + failover sweep partial index.
--
-- Cut #1 (Bootstrap plan reuse):
--   PostgreSQL never inlines SQL functions that declare SET search_path (or SECURITY DEFINER).
--   On PostgreSQL 17, every nested invocation of atum_private.work_device_liveness_view(uuid),
--   atum_private.work_mac_order(uuid), and atum_private.work_snapshot_revision(uuid, uuid[])
--   from atum.matrix_agents_model_bootstrap re-parses and re-plans its body. Converting those
--   three 0606 helper functions from LANGUAGE sql to LANGUAGE plpgsql with their SELECT bodies
--   wrapped verbatim enables session-scoped plan caching without changing any query, predicate,
--   ordering, return type, parameter name/default, volatility (STABLE), SECURITY INVOKER/DEFINER,
--   search_path, ownership, or ACL (owner-only; zero new grants).
--
-- Cut #2 (Failover sweep partial index):
--   Add a narrow partial index on atum_private.cloud_occurrences (agent, occurrence_at_ms)
--   WHERE state IN ('claimed', 'dispatched') so atum_private.agent_home_failover_pending_basis
--   (called by atum.agent_home_failover_sweep) resolves via Index Only Scan instead of scanning
--   historical completed/skipped rows.
--
-- Rollback: supabase/rollbacks/0668_bootstrap_plan_reuse_and_failover_index.down.sql
begin;
set local lock_timeout = '5s';

do $guard$
declare
  v record;
  v_idxdef text;
begin
  for v in select * from (values
    ('atum_private.work_device_liveness_view(uuid)', 'b71047772f1e5802e234d1572601a436', 'b445a43769288ad6613200ca83770565'),
    ('atum_private.work_mac_order(uuid)', '5c49ff623e3687fa28e5b80088287e67', '1578c7a16168119497bc0d1608651e4b'),
    ('atum_private.work_snapshot_revision(uuid,uuid[])', 'bad16fe224ec367ad93bd41af2e96195', 'c9cff111869fd82e3a764b27429701bd')
  ) t(sig, pred, next) loop
    if (select md5(prosrc) from pg_proc where oid = v.sig::regprocedure) is distinct from v.pred
       and (select md5(prosrc) from pg_proc where oid = v.sig::regprocedure) is distinct from v.next
    then
      raise exception '0668 predecessor drift: %', v.sig;
    end if;
  end loop;

  if to_regclass('atum_private.cloud_occurrences_failover_live_idx') is not null then
    select pg_get_indexdef('atum_private.cloud_occurrences_failover_live_idx'::regclass) into v_idxdef;
    if v_idxdef is distinct from $idx$CREATE INDEX cloud_occurrences_failover_live_idx ON atum_private.cloud_occurrences USING btree (agent, occurrence_at_ms) WHERE (state = ANY (ARRAY['claimed'::text, 'dispatched'::text]))$idx$ then
      raise exception '0668 predecessor drift: unexpected cloud_occurrences_failover_live_idx definition: %', v_idxdef;
    end if;
  end if;
end $guard$;

create or replace function atum_private.work_device_liveness_view(p_owner uuid)
returns table (
  device_service_id uuid,
  liveness text,
  liveness_source text,
  last_heartbeat_at_ms bigint,
  avg_rtt_ms integer,
  liveness_rank integer,
  liveness_revision_ms bigint
)
language plpgsql stable security invoker set search_path = pg_catalog, pg_temp as $$
begin
  return query
  with clock_now as (
    select clock_timestamp() as now_ts
  ),
  now_ref as (
    select
      now_ts,
      floor(extract(epoch from now_ts) * 1000)::bigint as now_ms
    from clock_now
  )
  select
    d.device_service_id,
    case
      when l.device_service_id is not null then
        case
          when l.tunnel_state = 'online' and (n.now_ts - l.last_heartbeat_at) <= interval '90 seconds' then 'online'
          when l.tunnel_state in ('online', 'degraded') and (n.now_ts - l.last_heartbeat_at) <= interval '5 minutes' then 'degraded'
          when l.tunnel_state = 'sleeping' then 'sleeping'
          else 'offline'
        end
      when w.device_service_id is not null and lf.max_connected_observed_ms is not null and (n.now_ms - lf.max_connected_observed_ms) <= 5400000 then 'online'
      else 'offline'
    end as liveness,
    case when l.device_service_id is not null then 'heartbeat' else 'legacy_fact' end as liveness_source,
    case when l.device_service_id is not null then floor(extract(epoch from l.last_heartbeat_at) * 1000)::bigint else null end as last_heartbeat_at_ms,
    case when l.device_service_id is not null then l.avg_rtt_ms else null end as avg_rtt_ms,
    case
      when l.device_service_id is not null and l.tunnel_state = 'online' and (n.now_ts - l.last_heartbeat_at) <= interval '90 seconds' then 0
      when l.device_service_id is null then 1
      when l.tunnel_state in ('online', 'degraded') and (n.now_ts - l.last_heartbeat_at) <= interval '5 minutes' then 2
      else 3
    end as liveness_rank,
    case
      when l.device_service_id is not null then
        case
          when l.tunnel_state in ('online', 'degraded') and (n.now_ts - l.last_heartbeat_at) > interval '5 minutes' then
            greatest(
              floor(extract(epoch from l.recorded_at) * 1000)::bigint,
              floor(extract(epoch from l.last_heartbeat_at) * 1000)::bigint + 300001
            )
          when l.tunnel_state = 'online' and (n.now_ts - l.last_heartbeat_at) > interval '90 seconds' then
            greatest(
              floor(extract(epoch from l.recorded_at) * 1000)::bigint,
              floor(extract(epoch from l.last_heartbeat_at) * 1000)::bigint + 90001
            )
          else
            floor(extract(epoch from l.recorded_at) * 1000)::bigint
        end
      when w.device_service_id is not null and lf.max_connected_observed_ms is not null and (n.now_ms - lf.max_connected_observed_ms) > 5400000 then
        greatest(
          coalesce(floor(extract(epoch from lf.max_fact_recorded_at) * 1000)::bigint, 0),
          lf.max_connected_observed_ms + 5400001
        )
      else
        coalesce(floor(extract(epoch from lf.max_fact_recorded_at) * 1000)::bigint, 0)
    end as liveness_revision_ms
  from now_ref n
  join atum_private.device_services d on d.owner_principal = p_owner and d.state = 'active'
  left join atum_private.work_routes w
    on w.device_service_id = d.device_service_id
   and w.enrollment_epoch = d.enrollment_epoch
  left join atum_private.work_device_liveness l
    on l.device_service_id = w.device_service_id
   and l.enrollment_epoch = d.enrollment_epoch
   and l.route_epoch >= w.route_epoch
   and (d.rotated_at is null or l.last_heartbeat_at > d.rotated_at)
  left join lateral (
    select
      max(f.observed_ms) filter (where f.state = 'connected' and (d.rotated_at is null or f.recorded_at > d.rotated_at)) as max_connected_observed_ms,
      max(f.recorded_at) filter (where d.rotated_at is null or f.recorded_at > d.rotated_at) as max_fact_recorded_at
    from atum_private.work_subscription_facts f
    where f.device_service_id = d.device_service_id
  ) lf on true;
end;
$$;
revoke all on function atum_private.work_device_liveness_view(uuid)
  from public, anon, authenticated, ledger_service, atum_drive_ingress, service_role;

create or replace function atum_private.work_mac_order(p_owner uuid) returns table (device_service_id uuid, ord bigint)
language plpgsql stable security invoker set search_path = pg_catalog, pg_temp as $$
begin
  return query
  select r.device_service_id, row_number() over (
    order by r.liveness_rank, r.tier, r.bucket desc, r.created_at, r.device_service_id
  )
  from (
    select d.device_service_id, d.created_at,
      coalesce(lv.liveness_rank, 1) as liveness_rank,
      case when d.display_name ~* '(macbook|laptop|notebook)'
        then case when coalesce(p.keep_awake, false) then 1 else 2 end
        else case when coalesce(p.keep_awake, true) then 0 else 1 end end as tier,
      floor(extract(epoch from greatest(
        coalesce(p.reported_at, 'epoch'::timestamptz),
        coalesce((select max(f.recorded_at) from atum_private.work_subscription_facts f
          where f.device_service_id = d.device_service_id and f.provider <> 'opencode-go'), 'epoch'::timestamptz)
      )) / 3600) as bucket
    from atum_private.device_services d
    left join atum_private.device_service_power p on p.device_service_id = d.device_service_id
    left join atum_private.work_device_liveness_view(p_owner) lv on lv.device_service_id = d.device_service_id
    where d.owner_principal = p_owner and d.state = 'active'
  ) r;
end;
$$;
revoke all on function atum_private.work_mac_order(uuid)
  from public, anon, authenticated, ledger_service, atum_drive_ingress, service_role;

create or replace function atum_private.work_snapshot_revision(p_owner uuid, p_agents uuid[] default null)
returns bigint
language plpgsql stable security definer set search_path = pg_catalog, pg_temp as $$
begin
  return (
  with ts_sources as (
    select coalesce(floor(extract(epoch from updated_at) * 1000)::bigint, 0) as ms
    from atum_private.work_account_consents where owner = p_owner
    union all
    select coalesce(floor(extract(epoch from updated_at) * 1000)::bigint, 0)
    from atum_private.work_consents where owner = p_owner
    union all
    select coalesce(floor(extract(epoch from greatest(
      d.created_at,
      coalesce(d.rotated_at, 'epoch'::timestamptz),
      coalesce(d.revoked_at, 'epoch'::timestamptz)
    )) * 1000)::bigint, 0)
    from atum_private.device_services d where d.owner_principal = p_owner
    union all
    select coalesce(floor(extract(epoch from w.updated_at) * 1000)::bigint, 0)
    from atum_private.device_services d
    join atum_private.work_routes w on w.device_service_id = d.device_service_id
    where d.owner_principal = p_owner
    union all
    select case
      when m.expires_at_ms <= floor(extract(epoch from clock_timestamp()) * 1000)::bigint then m.expires_at_ms
      else 0::bigint
    end
    from atum_private.device_services d
    join atum_private.device_service_work_t3_mcp m on m.device_service_id = d.device_service_id
    where d.owner_principal = p_owner
    union all
    select lv.liveness_revision_ms
    from atum_private.work_device_liveness_view(p_owner) lv
    union all
    select coalesce(floor(extract(epoch from f.recorded_at) * 1000)::bigint, 0)
    from atum_private.device_services d
    join atum_private.work_subscription_facts f on f.device_service_id = d.device_service_id
    where d.owner_principal = p_owner
    union all
    select coalesce(floor(extract(epoch from p.reported_at) * 1000)::bigint, 0)
    from atum_private.device_services d
    join atum_private.device_service_power p on p.device_service_id = d.device_service_id
    where d.owner_principal = p_owner
    union all
    select coalesce(floor(extract(epoch from updated_at) * 1000)::bigint, 0)
    from atum_private.provider_connections where owner = p_owner
    union all
    select coalesce(floor(extract(epoch from updated_at) * 1000)::bigint, 0)
    from atum_private.chatgpt_relays where owner = p_owner
    union all
    select coalesce(floor(extract(epoch from c.updated_at) * 1000)::bigint, 0)
    from atum_private.matrix_model_choices c
    where c.owner = p_owner and p_agents is not null and c.agent = any(p_agents)
    union all
    select coalesce(floor(extract(epoch from ds.updated_at) * 1000)::bigint, 0)
    from atum_private.matrix_model_destination_state ds
    where ds.owner = p_owner and p_agents is not null and ds.agent = any(p_agents)
    union all
    select coalesce(floor(extract(epoch from sc.updated_at) * 1000)::bigint, 0)
    from atum_private.matrix_subscription_model_choices sc
    where sc.owner = p_owner and p_agents is not null and sc.agent = any(p_agents)
    union all
    select coalesce(floor(extract(epoch from cc.updated_at) * 1000)::bigint, 0)
    from atum_private.matrix_chatgpt_model_choices cc
    where cc.owner = p_owner and p_agents is not null and cc.agent = any(p_agents)
    union all
    select coalesce(floor(extract(epoch from hp.updated_at) * 1000)::bigint, 0)
    from atum_private.agent_home_placements hp
    where hp.owner_principal = p_owner and p_agents is not null and hp.agent_principal = any(p_agents)
  ),
  rev_sources as (
    select revision as rev from atum_private.work_account_consents where owner = p_owner
    union all
    select revision from atum_private.work_consents where owner = p_owner
    union all
    select revoke_seq from atum_private.device_services where owner_principal = p_owner
    union all
    select revision from atum_private.provider_connections where owner = p_owner
    union all
    select revision from atum_private.chatgpt_relays where owner = p_owner
    union all
    select revision from atum_private.matrix_model_choices
    where owner = p_owner and p_agents is not null and agent = any(p_agents)
    union all
    select revision from atum_private.matrix_model_destination_state
    where owner = p_owner and p_agents is not null and agent = any(p_agents)
    union all
    select placement_revision from atum_private.agent_home_placements
    where owner_principal = p_owner and p_agents is not null and agent_principal = any(p_agents)
  )
  select least(
    9007199254740991::numeric,
    coalesce((select max(ms)::numeric from ts_sources), 0::numeric)
    + coalesce((select sum(rev) from rev_sources), 0::numeric)
  )::bigint
  );
end;
$$;
revoke all on function atum_private.work_snapshot_revision(uuid, uuid[])
  from public, anon, authenticated, ledger_service, atum_drive_ingress, service_role;

create index if not exists cloud_occurrences_failover_live_idx
  on atum_private.cloud_occurrences (agent, occurrence_at_ms)
  where state in ('claimed', 'dispatched');

commit;
