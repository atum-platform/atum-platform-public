-- Owner admin dashboard: read-only aggregate report functions.
-- Six STABLE security-definer functions, each returning one jsonb section for
-- the Shell's /admin/dashboard page (people, assistants and cloud, apps, money,
-- health, recent activity). They read counts, states, short ids and public
-- handles only: never message bodies, emails, tokens, keys or payment details.
-- Executable by service_role only; the Shell calls them after its own owner
-- gate (ATUM_ADMIN_USER_IDS). No table, grant or trigger changes.
-- Depends on the schema as of 0287. Numbered 0311 beyond the 0290 hotfix reserve;
-- 0288-0289 and 0291-0310 are reserved in scripts/verify-current-lineage.mjs so
-- the main sequence stays checked, and the I1A lock migration_max is 0311.
-- Rollback: supabase/rollbacks/0311_admin_dashboard_reports.down.sql.
begin;

-- People: totals, sign-ups per day, active people per day, official apps.
create or replace function atum.admin_report_users(p_days integer default 14)
returns jsonb
language sql
stable
security definer
set search_path = pg_catalog, pg_temp
as $$
  with v as (
    select (now() at time zone 'utc')::date as today,
           greatest(1, least(coalesce(p_days, 14), 90)) as n
  ),
  days as (
    select d::date as day
    from v, generate_series(v.today - (v.n - 1), v.today, interval '1 day') d
  ),
  signups as (
    select (created_at at time zone 'utc')::date as day, count(*) as c
    from atum.principals where kind = 'human' group by 1
  ),
  act as (
    select (i.created_at at time zone 'utc')::date as day, i.owner as who
    from atum.matrix_invocations i
    union all
    select (t.created_at at time zone 'utc')::date, t.sender_principal
    from atum_private.app_bot_turns t where t.sender_principal is not null
  ),
  active as (
    select day, count(distinct who) as c from act group by 1
  )
  select jsonb_build_object(
    'totals', jsonb_build_object(
      'people', (select count(*) from atum.principals where kind = 'human'),
      'agents', (select count(*) from atum.principals where kind = 'agent'),
      'apps', (select count(*) from atum.principals where kind = 'app'),
      'organizations', (select count(*) from atum.principals where kind = 'organization'),
      'legacy_shell_accounts', (select count(*) from auth.users)
    ),
    'days', (
      select coalesce(jsonb_agg(jsonb_build_object(
        'day', d.day,
        'signups', coalesce(s.c, 0),
        'active', coalesce(a.c, 0)
      ) order by d.day), '[]'::jsonb)
      from days d left join signups s using (day) left join active a using (day)
    ),
    'official', (
      select coalesce(jsonb_agg(jsonb_build_object(
        'slug', a.slug, 'name', a.display_name, 'tier', a.verification_tier,
        'status', a.status
      ) order by a.slug), '[]'::jsonb)
      from atum.apps a where a.verification_tier = 'official'
    )
  );
$$;

-- Assistants and cloud: assistants, seats, turns, outcomes, latency.
create or replace function atum.admin_report_assistants(p_days integer default 14)
returns jsonb
language sql
stable
security definer
set search_path = pg_catalog, pg_temp
as $$
  with v as (
    select (now() at time zone 'utc')::date as today,
           greatest(1, least(coalesce(p_days, 14), 90)) as n
  ),
  days as (
    select d::date as day
    from v, generate_series(v.today - (v.n - 1), v.today, interval '1 day') d
  ),
  inv as (
    select (i.created_at at time zone 'utc')::date as day,
           (o.invocation is not null) as cloud
    from atum.matrix_invocations i
    left join atum_private.cloud_invocation_outcomes o on o.invocation = i.fence
  ),
  turns as (
    select day,
           count(*) filter (where cloud) as cloud,
           count(*) filter (where not cloud) as mac
    from inv group by 1
  ),
  outcomes as (
    select (settled_at at time zone 'utc')::date as day, outcome, count(*) as c
    from atum_private.cloud_invocation_outcomes group by 1, 2
  ),
  lat as (
    select extract(epoch from (o.settled_at - i.created_at)) as secs
    from atum_private.cloud_invocation_outcomes o
    join atum.matrix_invocations i on i.fence = o.invocation
    cross join v
    where (o.settled_at at time zone 'utc')::date >= v.today - (v.n - 1)
      and o.settled_at >= i.created_at
  )
  select jsonb_build_object(
    'assistants', jsonb_build_object(
      'total', (select count(*) from atum.assistants),
      'by_status', (
        select coalesce(jsonb_object_agg(status, c), '{}'::jsonb)
        from (select status, count(*) as c from atum.assistants group by 1) s
      )
    ),
    'cloud', jsonb_build_object(
      'enrollments_active', (select count(*) from atum_private.cloud_enrollments
        where kind = 'cloud' and state not in ('revoking', 'revoked')),
      'seats_used', (select count(*) from atum_private.cloud_enrollments
        where state not in ('revoking', 'revoked')),
      'seats_capacity', (select coalesce(sum(capacity), 0)
        from atum_private.cloud_controllers where active and retired_at is null),
      'enrollments_by_state', (
        select coalesce(jsonb_object_agg(k, c), '{}'::jsonb)
        from (select kind || '/' || state as k, count(*) as c
          from atum_private.cloud_enrollments group by 1) e
      )
    ),
    'days', (
      select coalesce(jsonb_agg(jsonb_build_object(
        'day', d.day,
        'cloud_turns', coalesce(t.cloud, 0),
        'mac_turns', coalesce(t.mac, 0),
        'answered', coalesce((select sum(c) from outcomes x where x.day = d.day and x.outcome = 'answered'), 0),
        'stopped', coalesce((select sum(c) from outcomes x where x.day = d.day and x.outcome = 'stopped'), 0),
        'failed', coalesce((select sum(c) from outcomes x where x.day = d.day and x.outcome = 'failed'), 0),
        'uncertain', coalesce((select sum(c) from outcomes x where x.day = d.day and x.outcome = 'uncertain'), 0)
      ) order by d.day), '[]'::jsonb)
      from days d left join turns t using (day)
    ),
    'latency_seconds', jsonb_build_object(
      'samples', (select count(*) from lat),
      'p50', (select round((percentile_cont(0.5) within group (order by secs))::numeric, 1) from lat),
      'p90', (select round((percentile_cont(0.9) within group (order by secs))::numeric, 1) from lat)
    )
  );
$$;

-- Apps: Start-chat requests, turns per app per day, failure classes with raw codes.
create or replace function atum.admin_report_apps(p_days integer default 14)
returns jsonb
language sql
stable
security definer
set search_path = pg_catalog, pg_temp
as $$
  with v as (
    select (now() at time zone 'utc')::date as today,
           greatest(1, least(coalesce(p_days, 14), 90)) as n
  ),
  turns as (
    select a.slug, (t.created_at at time zone 'utc')::date as day, t.state,
           t.outcome_code, t.undeliverable_reason, t.reconciliation_resolution
    from atum_private.app_bot_turns t
    join atum.apps a on a.id = t.app_id
    cross join v
    where (t.created_at at time zone 'utc')::date >= v.today - (v.n - 1)
  ),
  starts as (
    select r.slug, r.state, coalesce(r.reason, '') as reason
    from atum_private.app_bot_start_requests r
    cross join v
    where (r.created_at at time zone 'utc')::date >= v.today - (v.n - 1)
  )
  select jsonb_build_object(
    'start_requests', (
      select coalesce(jsonb_agg(jsonb_build_object(
        'slug', slug, 'state', state, 'reason', reason, 'count', c
      ) order by slug, state, reason), '[]'::jsonb)
      from (select slug, state, reason, count(*) as c from starts group by 1, 2, 3) s
    ),
    'turns_by_app_day', (
      select coalesce(jsonb_agg(jsonb_build_object(
        'slug', slug, 'day', day, 'count', c
      ) order by day, slug), '[]'::jsonb)
      from (select slug, day, count(*) as c from turns group by 1, 2) s
    ),
    'failure_classes', (
      select coalesce(jsonb_agg(jsonb_build_object(
        'slug', slug, 'state', state, 'outcome_code', coalesce(outcome_code, ''),
        'undeliverable_reason', coalesce(undeliverable_reason, ''),
        'reconciliation', coalesce(reconciliation_resolution, ''), 'count', c
      ) order by c desc, slug), '[]'::jsonb)
      from (
        select slug, state, outcome_code, undeliverable_reason,
               reconciliation_resolution, count(*) as c
        from turns where state <> 'published'
        group by 1, 2, 3, 4, 5
      ) s
    ),
    'bots', (
      select coalesce(jsonb_agg(jsonb_build_object(
        'slug', b.slug, 'state', b.state, 'session_state', b.session_state
      ) order by b.slug), '[]'::jsonb)
      from atum_private.app_bots b
    )
  );
$$;

-- Money: top-up orders, Proton ledger granted vs consumed, ledger operations,
-- Store purchases and hires, refunds.
create or replace function atum.admin_report_money(p_days integer default 14)
returns jsonb
language sql
stable
security definer
set search_path = pg_catalog, pg_temp
as $$
  with v as (
    select (now() at time zone 'utc')::date as today,
           greatest(1, least(coalesce(p_days, 14), 90)) as n
  ),
  days as (
    select d::date as day
    from v, generate_series(v.today - (v.n - 1), v.today, interval '1 day') d
  ),
  orders as (
    select status, amount_vnd, created_at, paid_at from atum_private.matrix_proton_topup_orders
    union all
    select status, amount_vnd, created_at, paid_at from atum_private.proton_orders
  ),
  granted as (
    select (created_at at time zone 'utc')::date as day,
           sum(paid_protons + bonus_protons) as protons
    from atum_private.proton_ledger group by 1
  ),
  consumed as (
    select (created_at at time zone 'utc')::date as day, sum(charge_protons) as protons
    from atum_private.proton_spend_events group by 1
  ),
  ops as (
    select (o.created_at at time zone 'utc')::date as day, o.kind, count(*) as c
    from ledger.operations o cross join v
    where (o.created_at at time zone 'utc')::date >= v.today - (v.n - 1)
    group by 1, 2
  ),
  paid as (
    select (paid_at at time zone 'utc')::date as day, count(*) as c, sum(amount_vnd) as vnd
    from orders where paid_at is not null group by 1
  )
  select jsonb_build_object(
    'topups', jsonb_build_object(
      'by_status', (
        select coalesce(jsonb_object_agg(status, c), '{}'::jsonb)
        from (select status, count(*) as c from orders group by 1) s
      ),
      'paid_orders', (select count(*) from orders where paid_at is not null),
      'paid_vnd', (select coalesce(sum(amount_vnd), 0) from orders where paid_at is not null)
    ),
    'days', (
      select coalesce(jsonb_agg(jsonb_build_object(
        'day', d.day,
        'paid_orders', coalesce(p.c, 0),
        'paid_vnd', coalesce(p.vnd, 0),
        'protons_granted', coalesce(g.protons, 0),
        'protons_consumed', coalesce(c.protons, 0)
      ) order by d.day), '[]'::jsonb)
      from days d
      left join paid p using (day) left join granted g using (day) left join consumed c using (day)
    ),
    'ledger_operations', (
      select coalesce(jsonb_agg(jsonb_build_object(
        'day', day, 'kind', kind, 'count', c
      ) order by day, kind), '[]'::jsonb)
      from ops
    ),
    'store', jsonb_build_object(
      'purchases_by_kind_status', (
        select coalesce(jsonb_agg(jsonb_build_object(
          'kind', kind, 'status', status, 'count', c, 'protons', protons
        ) order by kind, status), '[]'::jsonb)
        from (select kind, status, count(*) as c, sum(amount_protons) as protons
          from atum_private.catalog_purchases group by 1, 2) s
      ),
      'hires', (
        select coalesce(jsonb_object_agg(k, c), '{}'::jsonb)
        from (select case when cancelled_at is null then 'active' else 'cancelled' end as k,
            count(*) as c from atum_private.agent_hires group by 1) h
      )
    ),
    'refunds', jsonb_build_object(
      'store_refunds', (select count(*) from atum_private.proton_catalog_refunds),
      'store_refunded_protons', (select coalesce(sum(amount_protons), 0) from atum_private.proton_catalog_refunds),
      'spend_refunds', (select count(*) from atum_private.proton_spend_refunds),
      'spend_refunded_protons', (select coalesce(sum(amount_protons), 0) from atum_private.proton_spend_refunds)
    )
  );
$$;

-- Errors and health: failed or unknown turns, app-bot failures, Drive
-- mappings, provisioning queue, watchdog, admission denials, open reports.
create or replace function atum.admin_report_health(p_days integer default 14)
returns jsonb
language sql
stable
security definer
set search_path = pg_catalog, pg_temp
as $$
  with v as (
    select (now() at time zone 'utc')::date as today,
           greatest(1, least(coalesce(p_days, 14), 90)) as n
  )
  select jsonb_build_object(
    'cloud_outcomes_window', (
      select coalesce(jsonb_object_agg(outcome, c), '{}'::jsonb)
      from (
        select o.outcome, count(*) as c
        from atum_private.cloud_invocation_outcomes o cross join v
        where (o.settled_at at time zone 'utc')::date >= v.today - (v.n - 1)
        group by 1
      ) s
    ),
    'app_bot_turns_not_published', (
      select coalesce(jsonb_object_agg(state, c), '{}'::jsonb)
      from (
        select t.state, count(*) as c
        from atum_private.app_bot_turns t cross join v
        where (t.created_at at time zone 'utc')::date >= v.today - (v.n - 1)
          and t.state <> 'published'
        group by 1
      ) s
    ),
    'drive_mappings', (
      select coalesce(jsonb_object_agg(state, c), '{}'::jsonb)
      from (select state, count(*) as c from atum_private.drive_mappings group by 1) s
    ),
    'drive_provisioning', jsonb_build_object(
      'pending', (select count(*) from atum_private.drive_provision_outbox where completed_at is null),
      'blocked', (select count(*) from atum_private.drive_provision_outbox
        where completed_at is null and blocked_reason is not null),
      'last_error_codes', (
        select coalesce(jsonb_object_agg(last_error_code, c), '{}'::jsonb)
        from (select last_error_code, count(*) as c from atum_private.drive_provision_outbox
          where completed_at is null and last_error_code is not null group by 1) s
      )
    ),
    'watchdog_events_window', (
      select count(*) from atum_private.matrix_watchdog_events w cross join v
      where (w.at at time zone 'utc')::date >= v.today - (v.n - 1)
    ),
    'admission_denials_window', (
      select coalesce(jsonb_object_agg(reason, c), '{}'::jsonb)
      from (
        select d.reason, sum(d.denials) as c
        from atum_private.cloud_admission_denial_log d cross join v
        where (d.hour at time zone 'utc')::date >= v.today - (v.n - 1)
        group by 1
      ) s
    ),
    'open_reports', (select count(*) from atum.reports where status = 'open')
  );
$$;

-- Recent activity: the latest significant events, newest first. Actors are
-- short ids; there is no message content and no email address here.
create or replace function atum.admin_report_activity(p_limit integer default 50)
returns jsonb
language sql
stable
security definer
set search_path = pg_catalog, pg_temp
as $$
  with ev as (
    select created_at as at, 'signup' as kind, left(id::text, 8) as actor, '' as detail
    from atum.principals where kind = 'human'
    union all
    select e.created_at, 'cloud ' || e.kind, left(e.owner::text, 8), e.state
    from atum_private.cloud_enrollments e
    union all
    select p.created_at, 'store purchase', left(p.user_id::text, 8), p.kind || ' ' || p.status
    from atum_private.catalog_purchases p
    union all
    select o.paid_at, 'top-up paid', left(o.owner::text, 8), o.amount_vnd::text || ' VND'
    from atum_private.matrix_proton_topup_orders o where o.paid_at is not null
    union all
    select o.paid_at, 'top-up paid', left(o.user_id::text, 8), o.amount_vnd::text || ' VND'
    from atum_private.proton_orders o where o.paid_at is not null
    union all
    select r.created_at, 'app start', left(r.owner::text, 8), r.slug || ' ' || r.state
    from atum_private.app_bot_start_requests r
    union all
    select t.created_at, 'app turn ' || t.state, left(coalesce(t.sender_principal, t.payer_principal)::text, 8),
           coalesce(t.outcome_code, '')
    from atum_private.app_bot_turns t where t.state <> 'published'
    union all
    select o.settled_at, 'cloud turn ' || o.outcome, '', ''
    from atum_private.cloud_invocation_outcomes o where o.outcome in ('failed', 'uncertain')
    union all
    select x.created_at, 'report', left(x.reporter_user_id::text, 8), x.status::text
    from atum.reports x
  ),
  latest as (
    select at, kind, actor, detail from ev where at is not null
    order by at desc limit greatest(1, least(coalesce(p_limit, 50), 200))
  )
  select coalesce(jsonb_agg(jsonb_build_object(
    'at', at, 'kind', kind, 'actor', actor, 'detail', detail
  ) order by at desc), '[]'::jsonb) from latest;
$$;

do $$
declare
  f text;
begin
  foreach f in array array[
    'atum.admin_report_users(integer)',
    'atum.admin_report_assistants(integer)',
    'atum.admin_report_apps(integer)',
    'atum.admin_report_money(integer)',
    'atum.admin_report_health(integer)',
    'atum.admin_report_activity(integer)'
  ] loop
    execute format('revoke all on function %s from public, anon, authenticated', f);
    execute format('grant execute on function %s to service_role', f);
  end loop;
end $$;

commit;
