-- 0668: Bootstrap helper plan reuse (PL/pgSQL) + failover sweep partial index.
-- Verifies exact function metadata/ACLs/ownership, partial index predicate and
-- agent_home_failover_sweep behavior, predecessor-vs-0668 byte-identical JSON
-- parity across the full state matrix (NULL/explicit/duplicate/foreign agents,
-- empty/no-Mac/two-Mac states, include_account true/false, 90s/5m/90m liveness
-- boundaries, T3 MCP expiry), and guarded rollback/reapply round-trip restoring
-- exact 0606 md5(prosrc) hashes.
\set ON_ERROR_STOP on
begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select no_plan();

-- ── 1. Function shape, language, volatility, security, search_path, owner, hashes, ACLs ──
select is(
  (select string_agg(
      format('%s|%s|%s|%s|%s|%s|%s',
        p.oid::regprocedure,
        l.lanname,
        p.prosecdef,
        p.provolatile,
        array_to_string(p.proconfig, ';'),
        pg_get_function_arguments(p.oid),
        pg_get_function_result(p.oid)
      ),
      E'\n' order by p.oid::regprocedure::text collate "C"
    )
   from pg_proc p
   join pg_language l on l.oid = p.prolang
   where p.oid in (
     'atum_private.work_device_liveness_view(uuid)'::regprocedure,
     'atum_private.work_mac_order(uuid)'::regprocedure,
     'atum_private.work_snapshot_revision(uuid,uuid[])'::regprocedure
   )),
  concat_ws(E'\n',
    'atum_private.work_device_liveness_view(uuid)|plpgsql|f|s|search_path=pg_catalog, pg_temp|p_owner uuid|TABLE(device_service_id uuid, liveness text, liveness_source text, last_heartbeat_at_ms bigint, avg_rtt_ms integer, liveness_rank integer, liveness_revision_ms bigint)',
    'atum_private.work_mac_order(uuid)|plpgsql|f|s|search_path=pg_catalog, pg_temp|p_owner uuid|TABLE(device_service_id uuid, ord bigint)',
    'atum_private.work_snapshot_revision(uuid,uuid[])|plpgsql|t|s|search_path=pg_catalog, pg_temp|p_owner uuid, p_agents uuid[] DEFAULT NULL::uuid[]|bigint'
  ),
  '0668 helpers keep exact signatures, defaults, return types, STABLE, SECURITY INVOKER/DEFINER, and pinned search_path'
);

select is(
  (select string_agg(md5(prosrc), ',' order by oid::regprocedure::text collate "C")
   from pg_proc
   where oid in (
     'atum_private.work_device_liveness_view(uuid)'::regprocedure,
     'atum_private.work_mac_order(uuid)'::regprocedure,
     'atum_private.work_snapshot_revision(uuid,uuid[])'::regprocedure
   )),
  'b445a43769288ad6613200ca83770565,1578c7a16168119497bc0d1608651e4b,c9cff111869fd82e3a764b27429701bd',
  '0668 PL/pgSQL helper bodies match expected md5(prosrc) hashes'
);

select ok(
  (select bool_and(p.proowner = ref.proowner)
   from pg_proc p
   cross join (
     select proowner from pg_proc
     where oid = 'atum.matrix_agents_model_bootstrap(uuid,uuid[],boolean)'::regprocedure
   ) ref
   where p.oid in (
     'atum_private.work_device_liveness_view(uuid)'::regprocedure,
     'atum_private.work_mac_order(uuid)'::regprocedure,
     'atum_private.work_snapshot_revision(uuid,uuid[])'::regprocedure
   )),
  '0668 helpers preserve function ownership'
);

select ok(
  not has_function_privilege(r, f, 'execute'),
  format('%s cannot execute private helper %s', r, f)
)
from unnest(array['public', 'anon', 'authenticated', 'service_role', 'ledger_service', 'atum_drive_ingress']) r,
unnest(array[
  'atum_private.work_device_liveness_view(uuid)',
  'atum_private.work_mac_order(uuid)',
  'atum_private.work_snapshot_revision(uuid,uuid[])'
]) f;

select ok(
  has_function_privilege('service_role', f, 'execute')
  and not has_function_privilege('public', f, 'execute')
  and not has_function_privilege('anon', f, 'execute')
  and not has_function_privilege('authenticated', f, 'execute'),
  format('public RPC %s keeps service_role-only execute', f)
)
from unnest(array[
  'atum.matrix_agents_model_bootstrap(uuid,uuid[],boolean)',
  'atum.device_service_work_account_snapshot(uuid)',
  'atum.device_service_work_plan_eligibility_with_machines_read(uuid,uuid,text[])',
  'atum.device_service_work_heartbeat(uuid,jsonb)'
]) f;

select ok(
  not has_function_privilege(r, f, 'execute'),
  format('%s cannot execute failover function %s', r, f)
)
from unnest(array['public', 'anon', 'authenticated', 'service_role']) r,
unnest(array[
  'atum.agent_home_failover_sweep(integer)',
  'atum_private.agent_home_failover_pending_basis(uuid)'
]) f;

-- ── 2. Partial index shape on atum_private.cloud_occurrences ──────────────────────────────
select ok(
  to_regclass('atum_private.cloud_occurrences_failover_live_idx') is not null,
  'cloud_occurrences_failover_live_idx exists'
);

select is(
  pg_get_indexdef('atum_private.cloud_occurrences_failover_live_idx'::regclass),
  $idx$CREATE INDEX cloud_occurrences_failover_live_idx ON atum_private.cloud_occurrences USING btree (agent, occurrence_at_ms) WHERE (state = ANY (ARRAY['claimed'::text, 'dispatched'::text]))$idx$,
  'cloud_occurrences_failover_live_idx has exact columns and partial predicate'
);

-- ── 3. Reference predecessor (0606 SQL) helpers in pg_temp ──────────────────────────────
create function pg_temp.ref_work_device_liveness_view(p_owner uuid)
returns table (
  device_service_id uuid,
  liveness text,
  liveness_source text,
  last_heartbeat_at_ms bigint,
  avg_rtt_ms integer,
  liveness_rank integer,
  liveness_revision_ms bigint
)
language sql stable as $$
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

create function pg_temp.ref_work_mac_order(p_owner uuid) returns table (device_service_id uuid, ord bigint)
language sql stable as $$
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
    left join pg_temp.ref_work_device_liveness_view(p_owner) lv on lv.device_service_id = d.device_service_id
    where d.owner_principal = p_owner and d.state = 'active'
  ) r
$$;

create function pg_temp.ref_work_snapshot_revision(p_owner uuid, p_agents uuid[] default null)
returns bigint
language sql stable as $$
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
    from pg_temp.ref_work_device_liveness_view(p_owner) lv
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

create function pg_temp.strip_issued_at(p jsonb) returns jsonb language sql immutable as $$
  select case
    when p ? 'accountSnapshot' then
      (p - 'issuedAt') || jsonb_build_object('accountSnapshot', (p->'accountSnapshot') - 'issuedAt')
    else
      p - 'issuedAt'
  end
$$;

create function pg_temp.liveness_json(p_owner uuid, p_new boolean) returns jsonb language plpgsql as $$
begin
  if p_new then
    return coalesce((
      select jsonb_agg(to_jsonb(r) order by r.device_service_id)
      from atum_private.work_device_liveness_view(p_owner) r
    ), '[]'::jsonb);
  else
    return coalesce((
      select jsonb_agg(to_jsonb(r) order by r.device_service_id)
      from pg_temp.ref_work_device_liveness_view(p_owner) r
    ), '[]'::jsonb);
  end if;
end $$;

create function pg_temp.order_json(p_owner uuid, p_new boolean) returns jsonb language plpgsql as $$
begin
  if p_new then
    return coalesce((
      select jsonb_agg(to_jsonb(r) order by r.ord, r.device_service_id)
      from atum_private.work_mac_order(p_owner) r
    ), '[]'::jsonb);
  else
    return coalesce((
      select jsonb_agg(to_jsonb(r) order by r.ord, r.device_service_id)
      from pg_temp.ref_work_mac_order(p_owner) r
    ), '[]'::jsonb);
  end if;
end $$;

-- ── 4. Work relay fixture + state matrix parity (0668 vs 0606 reference) ────────────────
\ir fixtures/0536_work_relay.inline-seed.sql

create function pg_temp.hb(
  p_dev text,
  p_state text default 'online',
  p_rtt integer default null,
  p_owner uuid default current_setting('w.owner')::uuid,
  p_epoch integer default 1
) returns jsonb language sql as $$
  select atum.device_service_work_heartbeat(
    p_owner,
    jsonb_build_object(
      'operation', 'work_heartbeat',
      'deviceServiceId', p_dev,
      'accountId', p_owner::text,
      'routeEpoch', p_epoch,
      'tunnelState', p_state
    )
      || case when p_rtt is null then '{}'::jsonb else jsonb_build_object('avgRttMs', p_rtt) end
  )
$$;

create function pg_temp.plan_report(
  p_dev text,
  p_provider text,
  p_models jsonb,
  p_state text default 'connected',
  p_observed bigint default null
) returns jsonb language sql as $$
  select atum.device_service_work_subscription_report(
    current_setting('w.owner')::uuid,
    jsonb_build_object(
      'operation', 'work_subscription_report',
      'deviceServiceId', p_dev,
      'accountId', current_setting('w.owner'),
      'routeEpoch', 1,
      'provider', p_provider,
      'state', p_state,
      'observedAt', coalesce(p_observed, pg_temp.now_ms() + 1000),
      'models', p_models
    )
  )
$$;

create function pg_temp.t3_publish(p_dev text, p_ttl_ms bigint default 600000) returns jsonb language sql as $$
  select atum.device_service_work_t3_mcp_set(
    current_setting('w.owner')::uuid,
    p_dev::uuid,
    'https://mac.work.test/mcp',
    'v1.' || repeat('a', 16) || '.' || repeat('b', 22) || '.cc',
    1,
    pg_temp.now_ms() + p_ttl_ms
  )
$$;

-- State A: Empty / no-Mac / no-agent owner.
select set_config('t.empty_owner',
  atum.matrix_resolve_principal('https://work0668.test', 'EMPTY0668OWNER')->>'principal', true);

select is(
  pg_temp.liveness_json(current_setting('t.empty_owner')::uuid, true),
  pg_temp.liveness_json(current_setting('t.empty_owner')::uuid, false),
  'State A (empty owner): work_device_liveness_view matches 0606'
);
select is(
  pg_temp.order_json(current_setting('t.empty_owner')::uuid, true),
  pg_temp.order_json(current_setting('t.empty_owner')::uuid, false),
  'State A (empty owner): work_mac_order matches 0606'
);
select is(
  atum_private.work_snapshot_revision(current_setting('t.empty_owner')::uuid, null),
  pg_temp.ref_work_snapshot_revision(current_setting('t.empty_owner')::uuid, null),
  'State A (empty owner): work_snapshot_revision matches 0606'
);
select is(
  atum.matrix_agents_model_bootstrap(current_setting('t.empty_owner')::uuid, null, false)->'agents',
  '[]'::jsonb,
  'State A (empty owner): bootstrap returns empty agents array'
);

-- State B: Owner with active agents but zero active Macs (both fixture Macs temporarily revoked).
update atum_private.device_services
   set state = 'revoked', revoked_at = clock_timestamp()
 where owner_principal = current_setting('w.owner')::uuid;

select is(
  pg_temp.liveness_json(current_setting('w.owner')::uuid, true),
  pg_temp.liveness_json(current_setting('w.owner')::uuid, false),
  'State B (no active Macs): work_device_liveness_view matches 0606'
);
select is(
  pg_temp.order_json(current_setting('w.owner')::uuid, true),
  pg_temp.order_json(current_setting('w.owner')::uuid, false),
  'State B (no active Macs): work_mac_order matches 0606'
);
select is(
  atum_private.work_snapshot_revision(current_setting('w.owner')::uuid, array[current_setting('w.a1')::uuid, current_setting('w.a2')::uuid]),
  pg_temp.ref_work_snapshot_revision(current_setting('w.owner')::uuid, array[current_setting('w.a1')::uuid, current_setting('w.a2')::uuid]),
  'State B (no active Macs): work_snapshot_revision matches 0606'
);

-- Restore both Macs for State C (two-Mac matrix).
update atum_private.device_services
   set state = 'active', revoked_at = null
 where owner_principal = current_setting('w.owner')::uuid;
update atum_private.device_services set display_name = 'MacBook Pro' where device_service_id = current_setting('w.dev')::uuid;
update atum_private.device_services set display_name = 'Mac mini' where device_service_id = current_setting('w.dev2')::uuid;

select pg_temp.plan_report(current_setting('w.dev'), 'codex', '[{"id":"gpt-6.2-sol","displayName":"GPT-6.2 Sol","efforts":["low","medium","high","xhigh"],"defaultEffort":"high"}]'::jsonb);
select pg_temp.plan_report(current_setting('w.dev2'), 'codex', '[{"id":"gpt-6.2-sol","displayName":"GPT-6.2 Sol"}]'::jsonb);
select pg_temp.plan_report(current_setting('w.dev'), 'claude', '[{"id":"claude-opus-5-5","displayName":"Claude Opus 5.5"}]'::jsonb);
select pg_temp.plan_report(current_setting('w.dev'), 'opencode-go', '[{"id":"opencode-go/deepseek-v4.1-flash","displayName":"DeepSeek V4.1 Flash"}]'::jsonb);
select pg_temp.t3_publish(current_setting('w.dev'), 600000);
select pg_temp.t3_publish(current_setting('w.dev2'), 600000);

select atum.device_service_work_account_consent_set(
  current_setting('w.owner')::uuid,
  '{"operation":"work_account_consent_set","alsoWhenScheduled":true}'::jsonb
);
select atum.device_service_work_consent_revoke(
  current_setting('w.owner')::uuid,
  '{"operation":"work_consent_revoke","provider":"claude"}'::jsonb
);

-- State C1: w.dev live online (30s old, rank 0) + w.dev2 legacy-fresh (no heartbeat, rank 1).
select pg_temp.hb(current_setting('w.dev'), 'online', 24);
update atum_private.work_device_liveness
   set last_heartbeat_at = clock_timestamp() - interval '30 seconds',
       recorded_at = clock_timestamp() - interval '30 seconds'
 where device_service_id = current_setting('w.dev')::uuid;

select is(
  pg_temp.liveness_json(current_setting('w.owner')::uuid, true),
  pg_temp.liveness_json(current_setting('w.owner')::uuid, false),
  'State C1 (online 30s + legacy-fresh): work_device_liveness_view matches 0606'
);
select is(
  pg_temp.order_json(current_setting('w.owner')::uuid, true),
  pg_temp.order_json(current_setting('w.owner')::uuid, false),
  'State C1 (online 30s + legacy-fresh): work_mac_order matches 0606'
);
select is(
  atum_private.work_snapshot_revision(current_setting('w.owner')::uuid, null),
  pg_temp.ref_work_snapshot_revision(current_setting('w.owner')::uuid, null),
  'State C1: account work_snapshot_revision matches 0606'
);
select is(
  atum_private.work_snapshot_revision(current_setting('w.owner')::uuid, array[current_setting('w.a1')::uuid, current_setting('w.a2')::uuid]),
  pg_temp.ref_work_snapshot_revision(current_setting('w.owner')::uuid, array[current_setting('w.a1')::uuid, current_setting('w.a2')::uuid]),
  'State C1: scoped work_snapshot_revision matches 0606'
);

-- State C2: 90s boundary — 85s stays online (rank 0); 95s becomes degraded (rank 2) + revision bumps.
update atum_private.work_device_liveness
   set last_heartbeat_at = clock_timestamp() - interval '85 seconds',
       recorded_at = clock_timestamp() - interval '85 seconds'
 where device_service_id = current_setting('w.dev')::uuid;
select is(
  (select liveness || ':' || liveness_rank from atum_private.work_device_liveness_view(current_setting('w.owner')::uuid)
   where device_service_id = current_setting('w.dev')::uuid),
  'online:0',
  'State C2a (85s heartbeat): stays online rank 0'
);
select is(
  pg_temp.liveness_json(current_setting('w.owner')::uuid, true),
  pg_temp.liveness_json(current_setting('w.owner')::uuid, false),
  'State C2a (85s heartbeat): work_device_liveness_view matches 0606'
);

update atum_private.work_device_liveness
   set last_heartbeat_at = clock_timestamp() - interval '95 seconds',
       recorded_at = clock_timestamp() - interval '95 seconds'
 where device_service_id = current_setting('w.dev')::uuid;
select is(
  (select liveness || ':' || liveness_rank from atum_private.work_device_liveness_view(current_setting('w.owner')::uuid)
   where device_service_id = current_setting('w.dev')::uuid),
  'degraded:2',
  'State C2b (95s heartbeat): crosses 90s boundary into degraded rank 2'
);
select is(
  pg_temp.liveness_json(current_setting('w.owner')::uuid, true),
  pg_temp.liveness_json(current_setting('w.owner')::uuid, false),
  'State C2b (95s heartbeat): work_device_liveness_view matches 0606'
);
select is(
  pg_temp.order_json(current_setting('w.owner')::uuid, true),
  pg_temp.order_json(current_setting('w.owner')::uuid, false),
  'State C2b (95s heartbeat): work_mac_order matches 0606'
);
select is(
  atum_private.work_snapshot_revision(current_setting('w.owner')::uuid, array[current_setting('w.a1')::uuid]),
  pg_temp.ref_work_snapshot_revision(current_setting('w.owner')::uuid, array[current_setting('w.a1')::uuid]),
  'State C2b (95s heartbeat): work_snapshot_revision matches 0606'
);

-- State C3: 5m boundary — 295s stays degraded (rank 2); 305s becomes offline (rank 3) + revision bumps.
update atum_private.work_device_liveness
   set last_heartbeat_at = clock_timestamp() - interval '295 seconds',
       recorded_at = clock_timestamp() - interval '295 seconds'
 where device_service_id = current_setting('w.dev')::uuid;
select is(
  (select liveness || ':' || liveness_rank from atum_private.work_device_liveness_view(current_setting('w.owner')::uuid)
   where device_service_id = current_setting('w.dev')::uuid),
  'degraded:2',
  'State C3a (295s heartbeat): stays degraded rank 2'
);
select is(
  pg_temp.liveness_json(current_setting('w.owner')::uuid, true),
  pg_temp.liveness_json(current_setting('w.owner')::uuid, false),
  'State C3a (295s heartbeat): work_device_liveness_view matches 0606'
);

update atum_private.work_device_liveness
   set last_heartbeat_at = clock_timestamp() - interval '305 seconds',
       recorded_at = clock_timestamp() - interval '305 seconds'
 where device_service_id = current_setting('w.dev')::uuid;
select is(
  (select liveness || ':' || liveness_rank from atum_private.work_device_liveness_view(current_setting('w.owner')::uuid)
   where device_service_id = current_setting('w.dev')::uuid),
  'offline:3',
  'State C3b (305s heartbeat): crosses 5m boundary into offline rank 3'
);
select is(
  pg_temp.liveness_json(current_setting('w.owner')::uuid, true),
  pg_temp.liveness_json(current_setting('w.owner')::uuid, false),
  'State C3b (305s heartbeat): work_device_liveness_view matches 0606'
);
select is(
  atum_private.work_snapshot_revision(current_setting('w.owner')::uuid, array[current_setting('w.a1')::uuid]),
  pg_temp.ref_work_snapshot_revision(current_setting('w.owner')::uuid, array[current_setting('w.a1')::uuid]),
  'State C3b (305s heartbeat): work_snapshot_revision matches 0606'
);

-- State C4: Legacy-fact > 90m offline boundary + sleeping heartbeat + expired T3 MCP publication.
update atum_private.work_subscription_facts
   set observed_ms = pg_temp.now_ms() - 5500000
 where device_service_id = current_setting('w.dev2')::uuid;
select pg_temp.hb(current_setting('w.dev'), 'sleeping', 45);
update atum_private.device_service_work_t3_mcp
   set expires_at_ms = pg_temp.now_ms() - 5000
 where device_service_id = current_setting('w.dev2')::uuid;

select is(
  pg_temp.liveness_json(current_setting('w.owner')::uuid, true),
  pg_temp.liveness_json(current_setting('w.owner')::uuid, false),
  'State C4 (sleeping + stale legacy fact >90m + expired T3 MCP): work_device_liveness_view matches 0606'
);
select is(
  pg_temp.order_json(current_setting('w.owner')::uuid, true),
  pg_temp.order_json(current_setting('w.owner')::uuid, false),
  'State C4: work_mac_order matches 0606'
);
select is(
  atum_private.work_snapshot_revision(current_setting('w.owner')::uuid, array[current_setting('w.a1')::uuid, current_setting('w.a2')::uuid]),
  pg_temp.ref_work_snapshot_revision(current_setting('w.owner')::uuid, array[current_setting('w.a1')::uuid, current_setting('w.a2')::uuid]),
  'State C4: work_snapshot_revision matches 0606'
);

-- Restore healthy live online + fresh legacy-fact + unexpired T3 MCP for full bootstrap parity capture.
select pg_temp.hb(current_setting('w.dev'), 'online', 19);
update atum_private.work_subscription_facts
   set observed_ms = pg_temp.now_ms() - 1000
 where device_service_id = current_setting('w.dev2')::uuid;
select pg_temp.t3_publish(current_setting('w.dev2'), 600000);

-- State D: Error / denied / invalid inputs on matrix_agents_model_bootstrap.
select is(
  pg_temp.err($q$select atum.matrix_agents_model_bootstrap(gen_random_uuid(), null, false)$q$),
  'P0001:matrix_denied',
  'State D: unknown owner is denied'
);
select is(
  pg_temp.err($q$select atum.matrix_agents_model_bootstrap(current_setting('w.owner')::uuid, array[current_setting('w.a1')::uuid, current_setting('w.a1')::uuid], false)$q$),
  'P0001:matrix_invalid:invalid',
  'State D: duplicate p_agents rejected'
);
select is(
  pg_temp.err($q$select atum.matrix_agents_model_bootstrap(current_setting('w.owner')::uuid, '{}'::uuid[], false)$q$),
  'P0001:matrix_invalid:invalid',
  'State D: empty explicit p_agents rejected'
);
select is(
  pg_temp.err($q$select atum.matrix_agents_model_bootstrap(current_setting('w.owner')::uuid, array[current_setting('w.a1')::uuid, null::uuid], false)$q$),
  'P0001:matrix_invalid:invalid',
  'State D: NULL element in p_agents rejected'
);
select is(
  pg_temp.err($q$select atum.matrix_agents_model_bootstrap(current_setting('w.owner')::uuid, array[current_setting('w.b1')::uuid], true)$q$),
  'P0001:matrix_not_found',
  'State D: foreign agent rejected'
);

-- ── 5. Failover sweep behavior with cloud_occurrences_failover_live_idx ─────────────────
\ir ../../scripts/cloud-file-test-fixture.sql
select atum.matrix_human_user_record(current_setting('f.owner')::uuid, 'https://authority.test/',
  '01JDRVCMPNXQ7R8S9T0V2W3X4Y', '@owner0668:authority.test');

select set_config('f.ctrl_key', (select atum_private.key_id(public_key) from (
  select decode('302a300506032b6570032100' || repeat('77', 32), 'hex') public_key) key), true);
insert into atum_private.cloud_controller_signing_keys(key_id, controller, public_key, state)
values (current_setting('f.ctrl_key'), '16100000-0000-4000-8000-000000000001',
  decode('302a300506032b6570032100' || repeat('77', 32), 'hex'), 'active');

insert into atum_private.cloud_agent_home(agent_principal, owner_principal, generation, manifest_key,
  manifest_sha256, size_bytes, image_digest, config_digest, quiesced, parent_generation,
  committed_lease_generation, committed_invocation, committed_at)
values (current_setting('f.agent')::uuid, current_setting('f.owner')::uuid, 2,
  'v1/' || current_setting('f.owner') || '/' || current_setting('f.agent') || '/generations/2.manifest',
  repeat('2', 64), 200, 'sha256:' || repeat('3', 64), 'sha256:' || repeat('4', 64), true, 1, 1, null, clock_timestamp());

select set_config('f.dev', '66800000-0000-4000-8000-000000000001', true);
select set_config('f.local_exec', '66800000-0000-4000-8000-000000000002', true);
insert into atum_private.device_services(device_service_id, owner_principal, display_name, os_version,
  identity_key_spki, identity_key_id, approval_key_spki, approval_key_id, matrix_user_id, matrix_device_id,
  matrix_fingerprint, enrollment_epoch, scopes, pinned_controller_keys, state)
values (current_setting('f.dev')::uuid, current_setting('f.owner')::uuid, 'Failover 0668 Mac', '26.7.0',
  decode(repeat('81', 91), 'hex'), atum_private.key_id(decode(repeat('81', 91), 'hex')),
  decode(repeat('82', 91), 'hex'), atum_private.key_id(decode(repeat('82', 91), 'hex')),
  (select matrix_user from atum_private.human_matrix_users where principal = current_setting('f.owner')::uuid),
  'D1-FAILOVER-0668', 'KQ0n6ZGXFokRaoRUNI2blPYRIkCBcXfENFad4dxrhh1', 1,
  array['terminal', 'computer'], array[current_setting('f.ctrl_key')], 'active');
insert into atum.matrix_executors(id, owner, agent, kind, device, host_device, session_id, operation_id, state, expires_at)
values (current_setting('f.local_exec')::uuid, current_setting('f.owner')::uuid,
  current_setting('f.agent')::uuid, 'local', 'D1-FAILOVER-0668', 'D1-FAILOVER-0668',
  'D1Failover0668', gen_random_uuid(), 'active', clock_timestamp() + interval '2 hours');

select set_config('f.home', atum.matrix_agent_home_read(current_setting('f.owner')::uuid,
  current_setting('f.agent')::uuid)->>'homeId', true);
update atum_private.agent_home_policies
   set fallback_order = jsonb_build_array(
         jsonb_build_object('kind', 'cloud', 'enabled', true),
         jsonb_build_object('kind', 'mac', 'deviceServiceId', current_setting('f.dev'), 'enabled', true)
       ),
       failover_mode = 'observe'
 where agent_principal = current_setting('f.agent')::uuid;

insert into atum_private.agent_home_readiness(home_id, location_kind, location_device_service_id,
  home_epoch, received_at_platform, reported_at_local_ms, last_ready_at_platform, reachable, power_state,
  home_accessible, runtime_usable, matrix_intake_working)
values
  (current_setting('f.home')::uuid, 'cloud', null, 1, clock_timestamp(),
   pg_temp.now_ms(), clock_timestamp() - interval '20 minutes', false, 'unknown', false, false, false),
  (current_setting('f.home')::uuid, 'mac', current_setting('f.dev')::uuid, 1, clock_timestamp(),
   pg_temp.now_ms(), clock_timestamp() - interval '1 second', true, 'awake', true, true, true);

select set_config('f.ckpt', '66800000-0000-4000-8000-000000000020', true);
insert into atum_private.agent_home_checkpoints(checkpoint_id, home_id, owner_principal,
  agent_principal, generation, parent_generation, producing_home_epoch, expected_placement_revision,
  manifest_sha256, upload_verified, state, committed_at)
values (current_setting('f.ckpt')::uuid, current_setting('f.home')::uuid,
  current_setting('f.owner')::uuid, current_setting('f.agent')::uuid, 3, 2, 1, 1,
  repeat('e', 64), true, 'committed', clock_timestamp());
insert into atum_private.agent_home_checkpoint_archives(checkpoint_id, home_id, owner_principal,
  agent_principal, generation, storage_path, byte_size, root_version, archive_sha256,
  manifest_sha256, state)
values (current_setting('f.ckpt')::uuid, current_setting('f.home')::uuid,
  current_setting('f.owner')::uuid, current_setting('f.agent')::uuid, 3,
  'agent-home/v2.1/' || current_setting('f.owner') || '/' || current_setting('f.agent') || '/'
    || current_setting('f.home') || '/generations/3/' || current_setting('f.ckpt')
    || '.66800000-0000-4000-8000-000000000021.sealed', 300, 1, repeat('f', 64), repeat('e', 64), 'ready');
update atum_private.agent_home_placements
   set selected_generation = 3, placement_revision = 2,
       epoch_committed_at = clock_timestamp() - interval '20 minutes'
 where home_id = current_setting('f.home')::uuid;
update atum_private.cloud_agent_home
   set generation = 3, parent_generation = 2,
       manifest_key = 'v1/' || current_setting('f.owner') || '/' || current_setting('f.agent') || '/generations/3.manifest',
       manifest_sha256 = repeat('e', 64)
 where agent_principal = current_setting('f.agent')::uuid;

-- Insert historical skipped/completed rows + a future claimed row: none should trigger failover.
insert into atum_private.cloud_occurrences(
  owner, agent, executor, schedule_id, occurrence_at_ms, definition_digest, catchup_window_ms,
  room, state, skip_reason, outcome, transaction_id, expires_at
) values
  (current_setting('f.owner')::uuid, current_setting('f.agent')::uuid, current_setting('f.executor')::uuid,
   'sched_hist_skip', pg_temp.now_ms() - 60000, repeat('a', 64), 300000, '!occ0668:test',
   'skipped', 'missed', null, null, clock_timestamp() + interval '1 hour'),
  (current_setting('f.owner')::uuid, current_setting('f.agent')::uuid, current_setting('f.executor')::uuid,
   'sched_hist_done', pg_temp.now_ms() - 30000, repeat('b', 64), 300000, '!occ0668:test',
   'completed', null, 'answered', gen_random_uuid(), clock_timestamp() + interval '1 hour'),
  (current_setting('f.owner')::uuid, current_setting('f.agent')::uuid, current_setting('f.executor')::uuid,
   'sched_future_claimed', pg_temp.now_ms() + 600000, repeat('c', 64), 300000, '!occ0668:test',
   'claimed', null, null, null, clock_timestamp() + interval '1 hour');

select is(
  atum_private.agent_home_failover_pending_basis(current_setting('f.agent')::uuid),
  null::text,
  'failover pending basis ignores skipped, completed, and future claimed occurrences'
);
select is(
  (atum.agent_home_failover_sweep(32)->>'eligible')::int,
  0,
  'agent_home_failover_sweep finds 0 eligible homes when only skipped/completed/future occurrences exist'
);

-- Insert a due claimed occurrence: pending basis becomes 'occurrence' and sweep observes it.
select set_config('f.due_occ', '66800000-0000-4000-8000-000000000030', true);
insert into atum_private.cloud_occurrences(
  id, owner, agent, executor, schedule_id, occurrence_at_ms, definition_digest, catchup_window_ms,
  room, state, expires_at
) values (
  current_setting('f.due_occ')::uuid,
  current_setting('f.owner')::uuid, current_setting('f.agent')::uuid, current_setting('f.executor')::uuid,
  'sched_due_live', pg_temp.now_ms() - 5000, repeat('d', 64), 300000, '!occ0668:test',
  'claimed', clock_timestamp() + interval '1 hour'
);

select is(
  atum_private.agent_home_failover_pending_basis(current_setting('f.agent')::uuid),
  'occurrence',
  'failover pending basis detects due claimed occurrence via partial index'
);
select is(
  atum.agent_home_failover_sweep(32) - 'considered',
  '{"eligible":1,"observed":1,"created":0}'::jsonb,
  'agent_home_failover_sweep observes due claimed occurrence cleanly'
);

-- Transition to dispatched: still detected as 'occurrence'.
update atum_private.cloud_occurrences
   set state = 'dispatched'
 where id = current_setting('f.due_occ')::uuid;
select is(
  atum_private.agent_home_failover_pending_basis(current_setting('f.agent')::uuid),
  'occurrence',
  'failover pending basis detects due dispatched occurrence via partial index'
);

-- Transition to completed: leaves partial index and pending basis returns NULL.
update atum_private.cloud_occurrences
   set state = 'completed', outcome = 'answered', transaction_id = gen_random_uuid()
 where id = current_setting('f.due_occ')::uuid;
select is(
  atum_private.agent_home_failover_pending_basis(current_setting('f.agent')::uuid),
  null::text,
  'failover pending basis clears once occurrence transitions to completed'
);

-- ── 6. Live 0668 vs restored 0606 byte-identical bootstrap JSON + rollback/reapply round-trip ──
select set_config('b.new_null_acct',
  pg_temp.strip_issued_at(atum.matrix_agents_model_bootstrap(current_setting('w.owner')::uuid, null, true))::text, true);
select set_config('b.new_null_noacct',
  pg_temp.strip_issued_at(atum.matrix_agents_model_bootstrap(current_setting('w.owner')::uuid, null, false))::text, true);
select set_config('b.new_expl_acct',
  pg_temp.strip_issued_at(atum.matrix_agents_model_bootstrap(current_setting('w.owner')::uuid, array[current_setting('w.a2')::uuid, current_setting('w.a1')::uuid], true))::text, true);
select set_config('b.new_expl_noacct',
  pg_temp.strip_issued_at(atum.matrix_agents_model_bootstrap(current_setting('w.owner')::uuid, array[current_setting('w.a1')::uuid], false))::text, true);
select set_config('b.new_empty_acct',
  pg_temp.strip_issued_at(atum.matrix_agents_model_bootstrap(current_setting('t.empty_owner')::uuid, null, true))::text, true);

-- Roll back 0668 -> 0606 verbatim inside the test transaction.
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
revoke all on function atum_private.work_mac_order(uuid)
  from public, anon, authenticated, ledger_service, atum_drive_ingress, service_role;

create or replace function atum_private.work_snapshot_revision(p_owner uuid, p_agents uuid[] default null)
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

drop index if exists atum_private.cloud_occurrences_failover_live_idx;

select is(
  (select string_agg(md5(prosrc), ',' order by oid::regprocedure::text collate "C")
   from pg_proc
   where oid in (
     'atum_private.work_device_liveness_view(uuid)'::regprocedure,
     'atum_private.work_mac_order(uuid)'::regprocedure,
     'atum_private.work_snapshot_revision(uuid,uuid[])'::regprocedure
   )),
  'b71047772f1e5802e234d1572601a436,5c49ff623e3687fa28e5b80088287e67,bad16fe224ec367ad93bd41af2e96195',
  'rollback restores exact 0606 md5(prosrc) hashes'
);
select is(
  to_regclass('atum_private.cloud_occurrences_failover_live_idx'),
  null::regclass,
  'rollback drops cloud_occurrences_failover_live_idx'
);

-- Compare live 0668 JSON vs restored 0606 SQL JSON byte-for-byte (ignoring only issuedAt).
select is(
  current_setting('b.new_null_acct'),
  pg_temp.strip_issued_at(atum.matrix_agents_model_bootstrap(current_setting('w.owner')::uuid, null, true))::text,
  '0668 vs 0606 byte-identical JSON: p_agents=NULL, include_account=true'
);
select is(
  current_setting('b.new_null_noacct'),
  pg_temp.strip_issued_at(atum.matrix_agents_model_bootstrap(current_setting('w.owner')::uuid, null, false))::text,
  '0668 vs 0606 byte-identical JSON: p_agents=NULL, include_account=false'
);
select is(
  current_setting('b.new_expl_acct'),
  pg_temp.strip_issued_at(atum.matrix_agents_model_bootstrap(current_setting('w.owner')::uuid, array[current_setting('w.a2')::uuid, current_setting('w.a1')::uuid], true))::text,
  '0668 vs 0606 byte-identical JSON: explicit p_agents, include_account=true'
);
select is(
  current_setting('b.new_expl_noacct'),
  pg_temp.strip_issued_at(atum.matrix_agents_model_bootstrap(current_setting('w.owner')::uuid, array[current_setting('w.a1')::uuid], false))::text,
  '0668 vs 0606 byte-identical JSON: explicit p_agents, include_account=false'
);
select is(
  current_setting('b.new_empty_acct'),
  pg_temp.strip_issued_at(atum.matrix_agents_model_bootstrap(current_setting('t.empty_owner')::uuid, null, true))::text,
  '0668 vs 0606 byte-identical JSON: empty owner, include_account=true'
);

-- Re-apply 0668 inside the test transaction and verify full restoration.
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

select is(
  (select string_agg(md5(prosrc), ',' order by oid::regprocedure::text collate "C")
   from pg_proc
   where oid in (
     'atum_private.work_device_liveness_view(uuid)'::regprocedure,
     'atum_private.work_mac_order(uuid)'::regprocedure,
     'atum_private.work_snapshot_revision(uuid,uuid[])'::regprocedure
   )),
  'b445a43769288ad6613200ca83770565,1578c7a16168119497bc0d1608651e4b,c9cff111869fd82e3a764b27429701bd',
  'reapply restores exact 0668 md5(prosrc) hashes'
);
select is(
  pg_get_indexdef('atum_private.cloud_occurrences_failover_live_idx'::regclass),
  $idx$CREATE INDEX cloud_occurrences_failover_live_idx ON atum_private.cloud_occurrences USING btree (agent, occurrence_at_ms) WHERE (state = ANY (ARRAY['claimed'::text, 'dispatched'::text]))$idx$,
  'reapply restores exact cloud_occurrences_failover_live_idx definition'
);
select is(
  pg_temp.strip_issued_at(atum.matrix_agents_model_bootstrap(current_setting('w.owner')::uuid, null, true))::text,
  current_setting('b.new_null_acct'),
  'post-reapply bootstrap output remains byte-identical'
);

select * from finish();
rollback;
