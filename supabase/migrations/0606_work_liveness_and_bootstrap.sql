-- REQ-SUBSCRIPTION-RELAY-10X-01 Slice 1:
-- Server-owned 30 s Work Mac heartbeat liveness, live-ranked work_mac_order,
-- merged single-RPC work_plan_eligibility_with_machines_read, single-RPC
-- work_account_snapshot, and consolidated matrix_agents_model_bootstrap.
-- Rollback: supabase/rollbacks/0606_work_liveness_and_bootstrap.down.sql
begin;
set local lock_timeout = '5s';

-- 1. Server-owned Mac relay liveness ledger (Standing Rule #1: timestamps are
--    stamped exclusively by Postgres clock_timestamp() inside SECURITY DEFINER
--    RPCs; never trusted from client payloads).
create table atum_private.work_device_liveness (
  device_service_id uuid primary key references atum_private.device_services(device_service_id) on delete cascade,
  enrollment_epoch integer not null check (enrollment_epoch >= 1),
  route_epoch integer not null check (route_epoch >= 1),
  tunnel_state text not null check (tunnel_state in ('online', 'degraded', 'sleeping', 'offline')),
  last_heartbeat_at timestamptz not null default clock_timestamp(),
  avg_rtt_ms integer check (avg_rtt_ms is null or avg_rtt_ms between 0 and 600000),
  recorded_at timestamptz not null default clock_timestamp()
);
alter table atum_private.work_device_liveness enable row level security;
revoke all on atum_private.work_device_liveness
  from public, anon, authenticated, ledger_service, atum_drive_ingress, service_role;

create function atum_private.work_device_liveness_device_revoked() returns trigger
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  delete from atum_private.work_device_liveness where device_service_id = new.device_service_id;
  return null;
end $$;
revoke all on function atum_private.work_device_liveness_device_revoked()
  from public, anon, authenticated, ledger_service, atum_drive_ingress, service_role;
create trigger work_device_liveness_device_revoked after update of state, enrollment_epoch on atum_private.device_services
  for each row when (
    (new.state = 'revoked' and old.state is distinct from new.state)
    or (new.enrollment_epoch is distinct from old.enrollment_epoch)
  )
  execute function atum_private.work_device_liveness_device_revoked();

-- 2. Authenticated owner Mac heartbeat RPC.
--    Matches the exact active-enrollment and device-ownership verification of
--    work_subscription_report (accountId, active device_services row, matching
--    work_routes enrollment_epoch, and monotonic routeEpoch) before recording
--    server-timestamped heartbeat liveness.
create function atum.device_service_work_heartbeat(p_owner uuid, p_input jsonb) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  d atum_private.device_services;
  w atum_private.work_routes;
  v_device uuid;
  v_epoch integer;
  v_state text;
  v_rtt integer;
  v_now timestamptz;
  v_now_ms bigint;
begin
  if p_input is null or jsonb_typeof(p_input) is distinct from 'object'
    or p_input->>'operation' is distinct from 'work_heartbeat'
    or exists (select 1 from jsonb_object_keys(p_input) k where k not in ('operation', 'deviceServiceId', 'accountId', 'routeEpoch', 'tunnelState', 'avgRttMs'))
    or not atum_private.work_uuid_ok(p_input->>'deviceServiceId')
    or coalesce(p_input->>'accountId', '') is distinct from p_owner::text
    or jsonb_typeof(p_input->'routeEpoch') is distinct from 'number'
    or coalesce(p_input->>'routeEpoch', '') !~ '^[1-9][0-9]{0,8}$'
    or jsonb_typeof(p_input->'tunnelState') is distinct from 'string'
    or coalesce(p_input->>'tunnelState', '') not in ('online', 'degraded', 'sleeping', 'offline')
    or (p_input ? 'avgRttMs' and (
      jsonb_typeof(p_input->'avgRttMs') is distinct from 'number'
      or coalesce(p_input->>'avgRttMs', '') !~ '^(0|[1-9][0-9]{0,5})$'
    ))
  then
    raise exception 'matrix_invalid' using detail = 'invalid';
  end if;

  v_device := (p_input->>'deviceServiceId')::uuid;
  v_epoch := (p_input->>'routeEpoch')::integer;
  v_state := p_input->>'tunnelState';
  v_rtt := case when p_input ? 'avgRttMs' then (p_input->>'avgRttMs')::integer else null end;
  if v_rtt is not null and v_rtt > 600000 then
    raise exception 'matrix_invalid' using detail = 'invalid';
  end if;

  perform pg_advisory_xact_lock(hashtextextended('atum.device-services:' || p_owner::text, 0));
  perform 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active' for share;
  if not found then
    raise exception 'matrix_denied';
  end if;

  select * into d from atum_private.device_services
  where device_service_id = v_device and owner_principal = p_owner for update;
  if not found then
    raise exception 'matrix_not_found';
  end if;
  if d.state <> 'active' then
    raise exception 'matrix_denied' using detail = 'revoked';
  end if;

  select * into w from atum_private.work_routes where device_service_id = d.device_service_id for update;
  if not found then
    raise exception 'matrix_not_found' using detail = 'not_enrolled';
  end if;
  if v_epoch < w.route_epoch then
    raise exception 'matrix_conflict' using errcode = 'PT409', detail = 'stale_epoch';
  end if;
  if w.enrollment_epoch <> d.enrollment_epoch then
    raise exception 'matrix_conflict' using errcode = 'PT409', detail = 'stale_enrollment';
  end if;

  perform atum_private.work_epoch_advance(d.device_service_id, v_epoch);

  v_now := clock_timestamp();
  v_now_ms := floor(extract(epoch from v_now) * 1000)::bigint;

  insert into atum_private.work_device_liveness (
    device_service_id, enrollment_epoch, route_epoch, tunnel_state, last_heartbeat_at, avg_rtt_ms, recorded_at
  ) values (
    d.device_service_id, d.enrollment_epoch, v_epoch, v_state, v_now, v_rtt, v_now
  )
  on conflict (device_service_id) do update set
    enrollment_epoch = excluded.enrollment_epoch,
    route_epoch = excluded.route_epoch,
    tunnel_state = excluded.tunnel_state,
    last_heartbeat_at = excluded.last_heartbeat_at,
    avg_rtt_ms = excluded.avg_rtt_ms,
    recorded_at = excluded.recorded_at;

  return jsonb_build_object(
      'deviceServiceId', d.device_service_id,
      'routeEpoch', v_epoch,
      'tunnelState', v_state,
      'liveness', v_state,
      'livenessSource', 'heartbeat',
      'lastHeartbeatAt', v_now_ms,
      'recordedAt', v_now_ms
    )
    || case when v_rtt is null then '{}'::jsonb else jsonb_build_object('avgRttMs', v_rtt) end;
end $$;
revoke all on function atum.device_service_work_heartbeat(uuid, jsonb)
  from public, anon, authenticated, ledger_service, atum_drive_ingress;
grant execute on function atum.device_service_work_heartbeat(uuid, jsonb) to service_role;

-- 3. Server-computed liveness classification for every active Mac of an owner.
--    Live heartbeat thresholds (60x fresher than legacy 90m fallback):
--      online:   verified active-route heartbeat tunnel_state = 'online' and age <= 90 s (rank 0)
--      legacy:   no active-route heartbeat row (all unheartbeated Macs share rank 1 so 0592/0596
--                tier/bucket/created_at ordering is preserved verbatim across legacy fleets;
--                liveness still reports 'online' via legacy_fact <= 90 m or 'offline' otherwise)
--      degraded: verified heartbeat tunnel_state in ('online', 'degraded') and age <= 5 m (rank 2)
--      sleeping: verified heartbeat tunnel_state = 'sleeping' (rank 3)
--      offline:  verified heartbeat tunnel_state = 'offline' or heartbeat age > 5 m (rank 3)
create function atum_private.work_device_liveness_view(p_owner uuid)
returns table (
  device_service_id uuid,
  liveness text,
  liveness_source text,
  last_heartbeat_at_ms bigint,
  avg_rtt_ms integer,
  liveness_rank integer,
  liveness_revision_ms bigint
)
language sql stable security invoker set search_path = pg_catalog, pg_temp as $$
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
  ) lf on true
$$;
revoke all on function atum_private.work_device_liveness_view(uuid)
  from public, anon, authenticated, ledger_service, atum_drive_ingress, service_role;

-- 4. Live-ranked Automatic Mac order:
--    Live-verified online Macs (rank 0) ahead of all unheartbeated legacy Macs (rank 1),
--    ahead of degraded-heartbeat Macs (rank 2), ahead of sleeping/expired-heartbeat Macs (rank 3).
--    Within the same liveness rank (including all unheartbeated Macs), preserves 0592/0596
--    power-tier, hour-bucket, and registration-order tiebreaking verbatim.
create or replace function atum_private.work_mac_order(p_owner uuid) returns table (device_service_id uuid, ord bigint)
language sql stable security invoker set search_path = pg_catalog, pg_temp as $$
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
  ) r
$$;

-- 5. Single-pass merged plan eligibility + live-ranked machines helper and RPC.
--    Eliminates the 2-RPC split in work-route.ts while preserving 100% of 0596
--    and 0605 consent/eligibility/Go rules.
create function atum_private.work_plan_eligibility_with_machines_json(
  p_owner uuid, p_agent uuid, p_plans text[]
) returns jsonb
language plpgsql stable security definer set search_path = pg_catalog, pg_temp as $$
declare
  eligible boolean;
  can_select boolean;
begin
  eligible := atum_private.work_agent_eligible(p_owner, p_agent);
  can_select := exists (
    select 1 from atum_private.matrix_model_choices where owner = p_owner and agent = p_agent
  ) or exists (
    select 1
    from atum_private.matrix_model_policy p
    join atum_private.matrix_model_catalog c on c.alias = p.default_alias and c.active
    where p.singleton and p.active
  );

  return (
    with signed_in as (
      select
        f.plan,
        f.device_service_id,
        f.models,
        f.recorded_at,
        o.ord,
        atum_private.work_consent_covers(p_owner, f.device_service_id, p_agent, f.plan) as consented,
        exists (
          select 1 from atum_private.work_t3_mcp_runtime_candidates(p_owner) candidate
          where candidate.device_service_id = f.device_service_id
        ) as is_runtime_candidate,
        coalesce(publication.unexpired, false) as pub_unexpired
      from atum_private.work_signed_in_plan_macs(p_owner) f
      join atum_private.work_mac_order(p_owner) o on o.device_service_id = f.device_service_id
      left join atum_private.work_t3_mcp_publications(p_owner) publication on publication.device_service_id = f.device_service_id
      where eligible and f.plan = any(p_plans)
    ),
    connected_facts as (
      select
        s.plan,
        s.device_service_id,
        s.models,
        s.recorded_at,
        case
          when s.plan = 'opencode-go' then (s.is_runtime_candidate and s.consented)
          else s.pub_unexpired
        end as published
      from signed_in s
    ),
    preferred_models as (
      select distinct on (f.plan, m.value->>'id')
        f.plan,
        m.value->>'id' as id,
        m.value->>'displayName' as display_name
      from connected_facts f
      cross join lateral jsonb_array_elements(f.models) m
      where can_select and f.published
      order by f.plan, m.value->>'id', f.recorded_at desc, f.device_service_id
    ),
    model_lists as (
      select plan, jsonb_agg(jsonb_build_object('id', id, 'displayName', display_name) order by id) as models
      from preferred_models
      group by plan
    ),
    machine_lists as (
      select
        s.plan,
        to_jsonb((array_agg(s.device_service_id order by s.ord))[1:16]) as machines
      from signed_in s
      where s.consented
        and (s.plan <> 'opencode-go' or (s.models <> '[]'::jsonb and s.is_runtime_candidate))
      group by s.plan
    )
    select jsonb_build_object('plans', coalesce(jsonb_agg(jsonb_build_object(
      'plan', p.plan,
      'status', case
        when not eligible then 'unavailable'
        when m.models is not null then 'selectable'
        when exists (select 1 from connected_facts f where f.plan = p.plan) then 'unavailable'
        else 'connect'
      end,
      'models', coalesce(m.models, '[]'::jsonb),
      'machines', coalesce(ml.machines, '[]'::jsonb)
    ) order by p.ordinality), '[]'::jsonb))
    from unnest(p_plans) with ordinality p(plan, ordinality)
    left join model_lists m on m.plan = p.plan
    left join machine_lists ml on ml.plan = p.plan
  );
end $$;
revoke all on function atum_private.work_plan_eligibility_with_machines_json(uuid, uuid, text[])
  from public, anon, authenticated, ledger_service, atum_drive_ingress, service_role;

create function atum.device_service_work_plan_eligibility_with_machines_read(
  p_owner uuid, p_agent uuid, p_plans text[]
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  if p_plans is null or cardinality(p_plans) not between 1 and 4
    or exists (select 1 from unnest(p_plans) p where p is null or p not in ('codex', 'claude', 'antigravity', 'opencode-go'))
    or cardinality(p_plans) <> (select count(distinct p) from unnest(p_plans) p)
  then
    raise exception 'matrix_invalid' using detail = 'invalid';
  end if;
  perform atum_private.matrix_model_owned_agent(p_owner, p_agent);
  return atum_private.work_plan_eligibility_with_machines_json(p_owner, p_agent, p_plans);
end $$;
revoke all on function atum.device_service_work_plan_eligibility_with_machines_read(uuid, uuid, text[])
  from public, anon, authenticated, ledger_service, atum_drive_ingress;
grant execute on function atum.device_service_work_plan_eligibility_with_machines_read(uuid, uuid, text[]) to service_role;

-- 6. Monotonic snapshot revision calculator (safe JS integer <= 9007199254740991).
--    Reflects account consent, per-plan consents, facts, liveness (+ crossed
--    decay boundaries so expiry invalidates ETag / sinceRevision), devices,
--    cloud subscriptions, and optionally a set of agent selections/destinations/placements.
create function atum_private.work_snapshot_revision(p_owner uuid, p_agents uuid[] default null)
returns bigint
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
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
$$;
revoke all on function atum_private.work_snapshot_revision(uuid, uuid[])
  from public, anon, authenticated, ledger_service, atum_drive_ingress, service_role;

-- 7. Single-RPC account-level Work & subscriptions snapshot.
--    Combines 0605 accountConsent, all 4 plans (consent, facts with 0597 models/efforts
--    and live liveness classification, rankedMachines), accountConnections, and
--    cloud subscription statuses (chatGptRelay + openCodeGo) with monotonic snapshotRevision.
create function atum_private.work_account_snapshot_json(p_owner uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_now_ms bigint := floor(extract(epoch from clock_timestamp()) * 1000)::bigint;
begin
  return (
    with mac_rank as (
      select o.device_service_id, o.ord
      from atum_private.work_mac_order(p_owner) o
    ),
    liveness_map as (
      select lv.device_service_id, lv.liveness, lv.liveness_source, lv.last_heartbeat_at_ms, lv.avg_rtt_ms
      from atum_private.work_device_liveness_view(p_owner) lv
    ),
    plan_catalog as (
      select plan from (values ('codex'), ('claude'), ('antigravity'), ('opencode-go')) p(plan)
    ),
    plan_facts_ranked as (
      select
        f.provider as plan,
        jsonb_build_object(
          'deviceServiceId', d.device_service_id,
          'provider', f.provider,
          'status', st.status,
          'observedAt', f.observed_ms,
          'displayName', d.display_name,
          'models', case when f.provider = 'opencode-go' then atum_private.work_legacy_model_rows(f.models) else f.models end,
          'liveness', coalesce(lv.liveness, 'offline'),
          'livenessSource', coalesce(lv.liveness_source, 'legacy_fact')
        )
        || case when lv.last_heartbeat_at_ms is null then '{}'::jsonb
                else jsonb_build_object('lastHeartbeatAt', lv.last_heartbeat_at_ms) end
        || case when lv.avg_rtt_ms is null then '{}'::jsonb
                else jsonb_build_object('avgRttMs', lv.avg_rtt_ms) end as fact,
        row_number() over (
          partition by f.provider
          order by
            coalesce(mr.ord, 9223372036854775807),
            coalesce(lv.last_heartbeat_at_ms, 0) desc,
            f.recorded_at desc,
            f.observed_ms desc,
            d.device_service_id
        ) as rn
      from atum_private.device_services d
      join atum_private.work_subscription_facts f on f.device_service_id = d.device_service_id
      cross join lateral (select atum_private.work_subscription_status(d.device_service_id, f.provider) as status) st
      left join mac_rank mr on mr.device_service_id = d.device_service_id
      left join liveness_map lv on lv.device_service_id = d.device_service_id
      where d.owner_principal = p_owner
        and d.state = 'active'
        and st.status is not null
        and (f.provider <> 'opencode-go' or d.rotated_at is null or f.recorded_at > d.rotated_at)
    ),
    plan_facts as (
      select
        plan,
        jsonb_agg(fact order by rn) as facts
      from plan_facts_ranked
      where rn <= 64
      group by plan
    ),
    plan_ranked_machines as (
      select
        f.plan,
        to_jsonb((array_agg(f.device_service_id order by mr.ord))[1:16]) as ranked_machines
      from atum_private.work_signed_in_plan_macs(p_owner) f
      join mac_rank mr on mr.device_service_id = f.device_service_id
      where f.plan <> 'opencode-go'
         or (f.models <> '[]'::jsonb and exists (
           select 1 from atum_private.work_t3_mcp_runtime_candidates(p_owner) c
           where c.device_service_id = f.device_service_id
         ))
      group by f.plan
    ),
    plans_obj as (
      select jsonb_object_agg(
        pc.plan,
        jsonb_build_object(
          'consent', atum_private.work_consent_record(p_owner, pc.plan),
          'facts', coalesce(pf.facts, '[]'::jsonb),
          'rankedMachines', coalesce(pm.ranked_machines, '[]'::jsonb)
        )
      ) as plans
      from plan_catalog pc
      left join plan_facts pf on pf.plan = pc.plan
      left join plan_ranked_machines pm on pm.plan = pc.plan
    ),
    -- Work & model provider connection summaries ONLY: never reads google_connections,
    -- never calls google_data_allowed, and emits zero Google or non-model entries.
    ac_plan_facts as (
      select
        f.provider,
        f.device_service_id,
        f.observed_ms,
        f.recorded_at,
        f.models,
        case when d.display_name ~ '[@[:cntrl:]]' then 'Mac' else d.display_name end as display_name,
        f.recorded_at < statement_timestamp() - interval '86400 seconds' as stale
      from atum_private.device_services d
      join atum_private.work_routes w
        on w.device_service_id = d.device_service_id
       and w.enrollment_epoch = d.enrollment_epoch
      join atum_private.work_subscription_facts f
        on f.device_service_id = d.device_service_id
      where d.owner_principal = p_owner
        and d.state = 'active'
        and f.state = 'connected'
        and f.provider in ('codex', 'claude', 'antigravity')
    ),
    ac_plan_devices_ranked as (
      select
        provider,
        jsonb_build_object(
          'deviceServiceId', device_service_id,
          'displayName', display_name,
          'status', case when stale then 'stale' else 'connected' end,
          'observedAt', observed_ms
        ) as device_entry,
        row_number() over (
          partition by provider
          order by stale, recorded_at desc, observed_ms desc, display_name, device_service_id
        ) as rn
      from ac_plan_facts
    ),
    ac_plan_devices as (
      select
        provider,
        jsonb_agg(device_entry order by rn) as devices
      from ac_plan_devices_ranked
      where rn <= 64
      group by provider
    ),
    ac_preferred_models as (
      select distinct on (f.provider, m.value->>'id')
        f.provider,
        jsonb_build_object('id', m.value->>'id', 'displayName', m.value->>'displayName') as value,
        m.ordinality
      from ac_plan_facts f
      cross join lateral jsonb_array_elements(f.models) with ordinality m
      order by f.provider, m.value->>'id', f.stale, f.recorded_at desc, f.device_service_id
    ),
    ac_plan_models as (
      select
        provider,
        jsonb_agg(value order by ordinality, value->>'id') as models
      from ac_preferred_models
      group by provider
    ),
    ac_entries as (
      select
        p.id,
        jsonb_build_object(
          'id', p.id,
          'kind', 'plan',
          'provider', p.id,
          'custody', 'device',
          'status', case when d.devices is null then 'not_connected' else 'connected' end,
          'devices', coalesce(d.devices, '[]'::jsonb),
          'models', coalesce(m.models, '[]'::jsonb),
          'reach', jsonb_build_object(
            'chat', case when d.devices is null then 'none' else 'relay' end,
            'work', 'native',
            'agents', 'all'
          )
        ) as entry
      from (values ('codex'), ('claude'), ('antigravity')) p(id)
      left join ac_plan_devices d on d.provider = p.id
      left join ac_plan_models m on m.provider = p.id
      union all
      select
        'opencode_go' as id,
        jsonb_build_object(
          'id', 'opencode_go',
          'kind', 'apiKey',
          'provider', 'opencode_go',
          'custody', 'cloud',
          'status', case when c.state = 'connected' then 'connected' else 'not_connected' end,
          'models', coalesce((
            select jsonb_agg(jsonb_build_object('id', pm.model, 'displayName', pm.display_name) order by pm.sort_order, pm.model)
            from atum_private.provider_connection_models pm
            where pm.provider = 'opencode_go' and pm.active
          ), '[]'::jsonb),
          'reach', jsonb_build_object('chat', 'direct', 'work', 'none', 'agents', 'all')
        ) as entry
      from (select 1) singleton
      left join atum_private.provider_connections c
        on c.owner = p_owner and c.provider = 'opencode_go'
    ),
    ac_obj as (
      select jsonb_build_object(
        'profile', 'atum.account-connections/1',
        'connections', coalesce(jsonb_agg(entry order by id), '[]'::jsonb)
      ) as account_connections
      from ac_entries
    )
    select jsonb_build_object(
      'profile', 'atum.work-account-snapshot/1',
      'issuedAt', v_now_ms,
      'snapshotRevision', atum_private.work_snapshot_revision(p_owner, null),
      'accountConsent', atum_private.work_account_consent_record(p_owner),
      'plans', po.plans,
      'accountConnections', ao.account_connections,
      'subscriptions', jsonb_build_object(
        'chatGptRelay', atum_private.chatgpt_relay_status_json(p_owner),
        'openCodeGo', atum_private.provider_connection_status_json(p_owner)
      )
    )
    from plans_obj po
    cross join ac_obj ao
  );
end $$;
revoke all on function atum_private.work_account_snapshot_json(uuid)
  from public, anon, authenticated, ledger_service, atum_drive_ingress, service_role;

create function atum.device_service_work_account_snapshot(p_owner uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  perform 1 from atum.principals p where p.id = p_owner and p.kind = 'human' and p.state = 'active';
  if not found then raise exception 'matrix_denied'; end if;
  return atum_private.work_account_snapshot_json(p_owner);
end $$;
revoke all on function atum.device_service_work_account_snapshot(uuid)
  from public, anon, authenticated, ledger_service, atum_drive_ingress;
grant execute on function atum.device_service_work_account_snapshot(uuid) to service_role;

-- 8. Consolidated single-RPC agent model bootstrap (multi-agent batch + optional accountSnapshot).
--    Combines 1.1 cloudOffer, 1.3/1.4/1.5 destinations, workSelection (with revision & V2 efforts),
--    merged planEligibility (status + models + live-ranked machines), and read-only
--    homePlacementSummary in one round-trip, with zero Google tokens or content.
create function atum.matrix_agents_model_bootstrap(
  p_owner uuid,
  p_agents uuid[] default null,
  p_include_account boolean default false
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_agents uuid[];
  v_agent uuid;
  v_now_ms bigint := floor(extract(epoch from clock_timestamp()) * 1000)::bigint;
  v_include_account boolean := coalesce(p_include_account, false);
  v_all_plans text[] := array['codex', 'claude', 'antigravity', 'opencode-go'];
  v_efforts jsonb := '["none","minimal","low","medium","high","xhigh","max","ultra","ultrathink"]'::jsonb;
  v_agents_json jsonb;
  v_account_json jsonb;
  v_revision bigint;
begin
  perform 1 from atum.principals p where p.id = p_owner and p.kind = 'human' and p.state = 'active';
  if not found then raise exception 'matrix_denied'; end if;

  if p_agents is null then
    select coalesce(array_agg(a.principal order by a.principal), '{}'::uuid[])
    into v_agents
    from (
      select a.principal
      from atum.assistants a
      join atum.principals p on p.id = a.principal
      where a.owner_principal = p_owner and a.status = 'active'
        and p.kind = 'agent' and p.state = 'active'
      order by a.principal
      limit 64
    ) a;
  else
    if cardinality(p_agents) not between 1 and 64
      or exists (select 1 from unnest(p_agents) x where x is null)
      or cardinality(p_agents) <> (select count(distinct x) from unnest(p_agents) x)
    then
      raise exception 'matrix_invalid' using detail = 'invalid';
    end if;
    foreach v_agent in array p_agents loop
      perform atum_private.matrix_model_owned_agent(p_owner, v_agent);
    end loop;
    v_agents := p_agents;
  end if;

  select coalesce(jsonb_agg(
    jsonb_build_object(
      'agentPrincipal', req.agent_principal,
      'cloudOffer', atum_private.matrix_model_choice_snapshot(p_owner, req.agent_principal),
      'destinations', atum_private.matrix_model_destination_snapshot(p_owner, req.agent_principal),
      'workSelection', jsonb_build_object(
        'revision', coalesce(mc.revision, 0),
        'selection', mc.work_selection,
        'efforts', v_efforts
      ),
      'planEligibility', atum_private.work_plan_eligibility_with_machines_json(p_owner, req.agent_principal, v_all_plans),
      'homePlacementSummary', case
        when hp.home_id is not null and hp.state = 'active' then
          jsonb_build_object(
            'locationKind', hp.location_kind,
            'deviceServiceId', hp.location_device_service_id,
            'homeEpoch', hp.home_epoch,
            'placementRevision', hp.placement_revision,
            'moveInProgress', hp.active_move_id is not null
          )
        else null
      end
    ) order by req.ordinality
  ), '[]'::jsonb)
  into v_agents_json
  from unnest(v_agents) with ordinality req(agent_principal, ordinality)
  left join atum_private.matrix_model_choices mc
    on mc.owner = p_owner and mc.agent = req.agent_principal
  left join atum_private.agent_home_placements hp
    on hp.owner_principal = p_owner and hp.agent_principal = req.agent_principal;

  if v_include_account then
    v_account_json := atum_private.work_account_snapshot_json(p_owner);
  end if;

  v_revision := atum_private.work_snapshot_revision(p_owner, v_agents);

  return jsonb_build_object(
      'profile', 'atum.agent-model-bootstrap/1',
      'issuedAt', v_now_ms,
      'snapshotRevision', v_revision,
      'agents', v_agents_json
    )
    || case when v_include_account then jsonb_build_object('accountSnapshot', v_account_json) else '{}'::jsonb end;
end $$;
revoke all on function atum.matrix_agents_model_bootstrap(uuid, uuid[], boolean)
  from public, anon, authenticated, ledger_service, atum_drive_ingress;
grant execute on function atum.matrix_agents_model_bootstrap(uuid, uuid[], boolean) to service_role;

commit;
