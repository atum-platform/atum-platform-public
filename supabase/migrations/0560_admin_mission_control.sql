-- Owner-only Mission Control, based on the metadata sources in 0311 and 0435.
-- See docs/operations/admin-dashboard.md for the reporting and alert definitions.
begin;

-- Direct interactive Matrix turns retain an owner, not the event sender. Restrict
-- attribution to top-level direct interactions and exclude synthetic events and
-- delegated tasks. App turns record the actual sender.
create view atum_private.admin_mc_matrix_turns as
  select i.owner as person, i.fence as id, i.created_at, i.published_event
  from atum.matrix_invocations i
  where i.group_mode is null and coalesce(i.group_depth, 0) = 0
    and i.cloud_group_invocation is null and i.task_id is null and i.event not like '$atum-%';

create index matrix_invocations_mc_created_idx on atum.matrix_invocations (created_at);
create index matrix_invocations_mc_owner_created_idx on atum.matrix_invocations (owner, created_at);
create index app_bot_turns_mc_created_idx on atum_private.app_bot_turns (created_at);
create index app_bot_turns_mc_event_idx on atum_private.app_bot_turns (event_at);
create index app_bot_turns_mc_sender_event_idx on atum_private.app_bot_turns (sender_principal, event_at);
create index cloud_invocation_outcomes_mc_settled_idx on atum_private.cloud_invocation_outcomes (settled_at);
create index app_bot_turns_mc_outcome_idx on atum_private.app_bot_turns ((
  case when state = 'published' and outcome_code = 'reply'
    then coalesce(published_at, updated_at) else updated_at end
));

-- A time-only scan can walk other senders' history during a per-person lookup.
create index app_bot_turns_mc_sender_outcome_idx on atum_private.app_bot_turns (sender_principal, (
  case when state = 'published' and outcome_code = 'reply'
    then coalesce(published_at, updated_at) else updated_at end
), id);

-- Split creation, send and outcome time so each polling window can use its
-- own index. In particular, an old turn may acquire a recent outcome.
create view atum_private.admin_mc_outcomes as
  select i.person, i.id, o.settled_at as at,
         case o.outcome when 'failed' then 'cloud_failed' when 'uncertain' then 'cloud_uncertain' end as code,
         o.outcome = 'answered' as answered, null::uuid as app
  from atum_private.cloud_invocation_outcomes o
  join atum_private.admin_mc_matrix_turns i on i.id = o.invocation
  where o.outcome in ('answered', 'failed', 'uncertain')
  union all
  select i.person, i.id, i.created_at, null, true, null
  from atum_private.admin_mc_matrix_turns i
  where i.published_event is not null
    and not exists (select from atum_private.cloud_invocation_outcomes o where o.invocation = i.id)
  union all
  select t.sender_principal, t.id,
         case when t.state = 'published' and t.outcome_code = 'reply'
           then coalesce(t.published_at, t.updated_at) else t.updated_at end,
         case
           when t.state = 'undeliverable' then 'app_undeliverable'
           when t.outcome_code = 'app_timeout' then 'app_timeout'
           when t.outcome_code = 'outcome_unknown' then 'app_outcome_unknown'
           when t.outcome_code = 'app_unavailable' then 'app_unavailable'
           when t.state = 'failed' then 'app_failed'
         end,
         t.state = 'published' and t.outcome_code = 'reply', t.app_id
  from atum_private.app_bot_turns t;

create function atum_private.admin_mc_last_active(p_person uuid) returns timestamptz
language sql stable set search_path = pg_catalog, pg_temp as $$
  select greatest(
    (select i.created_at from atum_private.admin_mc_matrix_turns i
      where i.person = p_person and i.created_at <= now() order by i.created_at desc limit 1),
    (select t.event_at from atum_private.app_bot_turns t
      where t.sender_principal = p_person and t.event_at <= now() order by t.event_at desc limit 1)
  )
$$;

create function atum_private.admin_mc_failure_label(p_code text) returns text
language sql immutable strict set search_path = pg_catalog, pg_temp as $$
  select case p_code
    when 'cloud_failed' then 'Cloud turn failed'
    when 'cloud_uncertain' then 'Cloud turn outcome unknown'
    when 'app_undeliverable' then 'App reply undeliverable'
    when 'app_timeout' then 'App timed out'
    when 'app_outcome_unknown' then 'App turn outcome unknown'
    when 'app_unavailable' then 'App unavailable'
    else 'App turn failed'
  end
$$;

-- Credit reconciliation follows the exact provider reference and beneficiary used
-- by 0164 (including Team Space orders). Legacy orders use their order line.
create view atum_private.admin_mc_topups as
  select 'matrix'::text as source, o.id, o.owner as beneficiary,
         coalesce(o.purchased_by, o.owner) as buyer, o.status, o.created_at, o.paid_at,
         exists (select 1 from ledger.operations l where l.kind = 'topup'
           and l.reference = 'matrix-payos:' || o.order_code::text and l.principal = o.owner) as credited
  from atum_private.matrix_proton_topup_orders o
  union all
  select 'legacy', o.id, null::uuid, null::uuid, o.status, o.created_at, o.paid_at,
         exists (select 1 from atum_private.proton_ledger l where l.order_id = o.id and l.user_id = o.user_id)
  from atum_private.proton_orders o;

-- The optional refund ledger is held in production. A completed uncredited
-- refund intentionally leaves the top-up without a Proton credit.
create function atum_private.admin_mc_refunded_topup(p_order uuid) returns boolean
language plpgsql stable set search_path = pg_catalog, pg_temp as $$
declare
  refunded boolean;
begin
  if to_regclass('atum_private.matrix_proton_topup_refunds') is null then return false; end if;
  execute 'select exists (select 1 from atum_private.matrix_proton_topup_refunds
    where order_id = $1 and category = ''uncredited'' and state = ''transferred'')'
    into refunded using p_order;
  return refunded;
end
$$;

create function atum.admin_mc_counts() returns jsonb
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  with clock as not materialized (
    select (date_trunc('day', now() at time zone 'Asia/Ho_Chi_Minh')
      at time zone 'Asia/Ho_Chi_Minh') as midnight
  ), people as (
    select id, created_at from atum.principals where kind = 'human'
  ), starts as (
    select i.person from atum_private.admin_mc_matrix_turns i cross join clock c
    where i.created_at between c.midnight and now()
    union all
    select t.sender_principal from atum_private.app_bot_turns t cross join clock c
    where t.created_at between c.midnight and now()
  ), sends as (
    select i.person, i.created_at as sent_at from atum_private.admin_mc_matrix_turns i cross join clock c
    where i.created_at between least(c.midnight, now() - interval '5 minutes') and now()
    union all
    select t.sender_principal, t.event_at from atum_private.app_bot_turns t cross join clock c
    where t.event_at between least(c.midnight, now() - interval '5 minutes') and now()
  ), active as (
    select count(distinct s.person) filter (where s.sent_at >= now() - interval '5 minutes') as active_now,
           count(distinct s.person) filter (where s.sent_at >= c.midnight) as active_today
    from sends s join people p on p.id = s.person cross join clock c
  )
  select jsonb_build_object(
    'activeNow', active.active_now,
    'activeToday', active.active_today,
    'turnsToday', (select count(*) from starts s join people p on p.id = s.person),
    'failedToday', (select count(*) from atum_private.admin_mc_outcomes o join people p on p.id = o.person
      where o.code is not null and o.at between clock.midnight and now()),
    'newToday', (select count(*) from people where created_at between clock.midnight and now()),
    'paidToday', (select count(*) from atum_private.admin_mc_topups where paid_at between clock.midnight and now()),
    'people', (select count(*) from people),
    'generatedAt', now()
  )
  from clock cross join active
$$;

-- Sort and paginate before enriching the page with assistants and apps. MAS
-- matches are issuer-scoped inputs from the owner-only Shell, never stored here.
create function atum.admin_mc_people(
  p_filter text default 'all', p_search text default '', p_sort text default 'last_active',
  p_cursor jsonb default null, p_limit integer default 50, p_mas_search jsonb default null
) returns jsonb
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  with cfg as (
    select coalesce(nullif(p_search, ''), '') as search,
           greatest(1, least(coalesce(p_limit, 50), 100)) as page_size,
           (date_trunc('day', now() at time zone 'Asia/Ho_Chi_Minh')
             at time zone 'Asia/Ho_Chi_Minh') as midnight
  ), people as (
    select p.id, p.created_at as joined, a.handle, nullif(btrim(n.display_name), '') as name,
           g.state, g.connected_at, g.google_email
    from atum.principals p
    left join atum_private.aliases a on a.principal = p.id and a.state = 'assigned'
    left join atum_private.principal_handle_names n on n.principal = p.id
    left join atum_private.google_connections g on g.owner = p.id
    cross join cfg
    -- Keep suspended profiles visible. Leave deletion progress to the D1 queue.
    where p.kind = 'human' and p.state not in ('deleting', 'deleted') and (
      cfg.search = '' or strpos(lower(coalesce(n.display_name, '')), lower(cfg.search)) > 0
      or strpos(lower(coalesce(a.handle, '')), lower(ltrim(cfg.search, '@'))) > 0 and ltrim(cfg.search, '@') <> ''
      or strpos(lower(coalesce(g.google_email, '')), lower(cfg.search)) > 0
      or exists (select 1 from atum.principal_identities i where i.principal = p.id
        and i.issuer = p_mas_search->>'issuer' and (p_mas_search->'subjects') ? i.subject)
    )
  ), starts_today as not materialized (
    select i.person from atum_private.admin_mc_matrix_turns i cross join cfg
    where i.created_at between cfg.midnight and now()
    union all
    select t.sender_principal from atum_private.app_bot_turns t cross join cfg
    where t.created_at between cfg.midnight and now()
  ), active_now as (
    select i.person from atum_private.admin_mc_matrix_turns i
    where i.created_at between now() - interval '5 minutes' and now()
    union
    select t.sender_principal from atum_private.app_bot_turns t
    where t.event_at between now() - interval '5 minutes' and now()
  ), recent_failures as (
    select distinct o.person from atum_private.admin_mc_outcomes o
    where o.code is not null and o.at between now() - interval '24 hours' and now()
  ), balances as (
    select a.principal, coalesce(sum(b.balance), 0) as balance
    from ledger.principal_accounts a join people p on p.id = a.principal
    join ledger.pgledger_accounts b on b.id in (a.paid, a.earned, a.promo)
    group by a.principal
  ), spend as (
    select o.principal, greatest(0, -sum(e.amount)) as amount
    from ledger.operations o join people p on p.id = o.principal
    join ledger.principal_accounts a on a.principal = o.principal
    join ledger.pgledger_transfers tr on tr.metadata->>'operation' = o.id::text
    join ledger.pgledger_entries e on e.transfer_id = tr.id
      and e.account_id in (a.paid, a.earned, a.promo, a.held_paid, a.held_earned, a.held_promo)
    where o.created_at between now() - interval '7 days' and now()
      and (o.kind in ('settle_usage', 'cloud_admission_settle', 'settle_purchase', 'agent_hire', 'agent_hire_renewal')
        or left(o.kind, 6) = 'usage_')
    group by o.principal
  ), paid as (
    select distinct buyer from atum_private.admin_mc_topups where paid_at <= now() and buyer is not null
  ), rows as (
    select p.*,
           a.person is not null as active,
           p.joined between cfg.midnight and now() as new_today,
           f.person is not null as failing,
           paid.buyer is not null or coalesce(s.amount, 0) > 0 as spent,
           coalesce(b.balance, 0) as balance, coalesce(s.amount, 0) as spent_7d,
           paid.buyer is not null as topped_up,
           case when p.joined <= now() - interval '24 hours'
             then p.handle is null or not exists (select from atum_private.admin_mc_outcomes o
               where o.person = p.id and o.answered and o.at <= now())
             else false end as stuck
    from people p cross join cfg
    left join active_now a on a.person = p.id
    left join recent_failures f on f.person = p.id
    left join balances b on b.principal = p.id
    left join spend s on s.principal = p.id
    left join paid on paid.buyer = p.id
  ), filters as (
    select count(*) as total, count(*) filter (where active) as active,
           count(*) filter (where new_today) as new_today, count(*) filter (where stuck) as stuck,
           count(*) filter (where failing) as failing, count(*) filter (where spent) as spent
    from rows
  ), today_for_sort as (
    select t.person, count(*) as turns from starts_today t
    where p_sort = 'turns_today' group by t.person
  ), sort_input as (
    select r.*, case when p_sort = 'turns_today' then coalesce(t.turns, 0) end as sort_today,
           case when p_sort in ('joined', 'turns_today', 'protons', 'name') then null
             else atum_private.admin_mc_last_active(r.id) end as sort_last_active
    from rows r left join today_for_sort t on t.person = r.id
    where case p_filter when 'active_now' then active when 'new_today' then new_today
      when 'stuck' then stuck when 'failing' then failing when 'spent_money' then spent else true end
  ), sorted as (
    select r.*,
           case p_sort when 'joined' then -extract(epoch from r.joined)
             when 'turns_today' then -r.sort_today when 'protons' then -r.balance
             when 'name' then 0 else coalesce(-extract(epoch from r.sort_last_active), 1e20) end as sort_value,
           (case when p_sort = 'name' then lower(coalesce(r.name, r.handle, '')) else '' end) collate "C" as sort_name
    from sort_input r
  ), page_plus as (
    select * from sorted
    where p_cursor is null or (sort_value, sort_name, id) >
      ((p_cursor->>'value')::numeric, coalesce(p_cursor->>'sort_name', '') collate "C",
        (p_cursor->>'id')::uuid)
    order by sort_value, sort_name, id limit (select page_size + 1 from cfg)
  ), page as (
    select * from page_plus order by sort_value, sort_name, id limit (select page_size from cfg)
  ), today_for_page as (
    select t.person, count(*) as turns from starts_today t join page p on p.id = t.person
    where p_sort is distinct from 'turns_today' group by t.person
  ), page_details as (
    select p.*,
           case when p_sort in ('joined', 'turns_today', 'protons', 'name') then atum_private.admin_mc_last_active(p.id)
             else p.sort_last_active end as last_active,
           coalesce(p.sort_today, t.turns, 0) as today,
           f.at as failure_at, f.code,
           case when p.handle is null then 'signed_up'
                when (case when p.joined <= now() - interval '24 hours' then p.stuck
                      else not exists (select from atum_private.admin_mc_outcomes o
                        where o.person = p.id and o.answered and o.at <= now()) end) then 'handle'
                when p.topped_up then 'topped_up'
                when p.connected_at is not null then 'google'
                else 'first_answer' end as stage
    from page p
    left join today_for_page t on t.person = p.id
    left join lateral (
      select o.at, o.code from atum_private.admin_mc_outcomes o
      where o.person = p.id and o.code is not null and o.at <= now()
      order by o.at desc, o.id desc limit 1
    ) f on true
  ), app_activity as (
    select t.sender_principal as person, t.app_id, count(*) as turns
    from atum_private.app_bot_turns t join page p on p.id = t.sender_principal
    where t.created_at between now() - interval '7 days' and now()
    group by t.sender_principal, t.app_id
    union all
    select r.owner, r.app_id, 0
    from atum_private.app_bot_start_requests r join page p on p.id = r.owner
    where r.state = 'ready' and r.updated_at between now() - interval '7 days' and now()
  ), app_stats as (
    select person, app_id, sum(turns) as turns from app_activity group by person, app_id
  )
  select jsonb_build_object(
    'rows', coalesce((select jsonb_agg(jsonb_build_object(
      'userId', p.id, 'name', p.name, 'handle', p.handle, 'email', p.google_email,
      'identities', coalesce((select jsonb_object_agg(i.issuer, i.subject)
        from atum.principal_identities i where i.principal = p.id), '{}'::jsonb),
      'joinedAt', p.joined, 'lastActiveAt', p.last_active, 'activeNow', p.active, 'surface', null,
      'turnsToday', p.today, 'lastFailure', case when p.code is not null then jsonb_build_object(
        'at', p.failure_at, 'code', p.code, 'label', atum_private.admin_mc_failure_label(p.code)) end,
      'protons', jsonb_build_object('balance', p.balance / 1000000.0, 'spent7d', p.spent_7d / 1000000.0),
      'onboarding', p.stage, 'stuck', p.stuck, 'googleConnected', coalesce(p.state = 'ready', false),
      'assistants', coalesce((select jsonb_agg(jsonb_build_object('id', s.id, 'name', s.display_name, 'status', 'unknown')
        order by s.is_default desc, s.display_name, s.id)
        from atum.assistants s where s.owner_principal = p.id and s.status = 'active'), '[]'::jsonb),
      'apps', coalesce((select jsonb_agg(jsonb_build_object('slug', a.slug, 'name', a.display_name, 'turns7d', t.turns)
        order by t.turns desc, a.slug)
        from app_stats t join atum.apps a on a.id = t.app_id where t.person = p.id), '[]'::jsonb)
    ) order by p.sort_value, p.sort_name, p.id) from page_details p), '[]'::jsonb),
    'total', (select count(*) from sorted),
    'filterCounts', (select jsonb_build_object('all', total, 'active_now', active, 'new_today', new_today,
      'stuck', stuck, 'failing', failing, 'spent_money', spent) from filters),
    'nextCursor', case when (select count(*) from page_plus) > (select page_size from cfg) then (
      select (jsonb_build_object('value', sort_value::text, 'id', id, 'sort', p_sort)
        || case when p_sort = 'name' then jsonb_build_object('sort_name', sort_name) else '{}'::jsonb end)::text
      from page order by sort_value desc, sort_name desc, id desc limit 1) end
  )
$$;

create table atum_private.admin_incidents (
  dedupe_key text primary key,
  id uuid not null unique default gen_random_uuid(),
  kind text not null check (kind in ('turn_failures', 'signup_stall', 'app_failure_rate',
    'topup_not_credited', 'assistant_crashloop')),
  level text not null check (level in ('P1', 'P2')),
  title text not null,
  detail text not null,
  person uuid references atum.principals(id) on delete set null,
  opened_at timestamptz not null,
  closed_at timestamptz,
  cooldown_until timestamptz,
  notified_at timestamptz
);
alter table atum_private.admin_incidents enable row level security;
revoke all on atum_private.admin_incidents from public, anon, authenticated, service_role, ledger_monitor;

create function atum.admin_mc_incidents() returns jsonb
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select coalesce(jsonb_agg(jsonb_build_object('id', id, 'kind', kind, 'level', level,
    'title', title, 'detail', detail, 'userId', person, 'openedAt', opened_at)
    order by opened_at desc, id desc), '[]'::jsonb)
  from (
    select id, kind, level, title, detail, person, opened_at from atum_private.admin_incidents
    where closed_at is null order by opened_at desc, id desc limit 100
  ) open_incidents
$$;

create function atum.admin_mc_activity(p_since timestamptz default null, p_limit integer default 50) returns jsonb
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  with window_start as not materialized (
    select greatest(now() - interval '30 days', coalesce(p_since, now() - interval '7 days')) as since
  ), recent_first_answers as (
    select o.person, min(o.at) as at
    from atum_private.admin_mc_outcomes o cross join window_start w
    where o.person is not null and o.answered and o.at between w.since and now()
    group by o.person
  ), events as (
    select p.created_at as at, 'signup:' || p.id as id, 'signed_up' as kind, p.id as person,
           'Signed up' as detail, false as problem, false as money, null::text as app_slug
    from atum.principals p where p.kind = 'human'
    union all
    select a.created_at, 'handle:' || a.id, 'picked_handle', a.principal,
           'Picked a handle', false, false, null
    from atum_private.alias_events a
    where a.to_state = 'assigned' and a.principal is not null and a.from_state is distinct from 'assigned'
    union all
    select a.at, 'first_answer:' || a.person, 'first_answer', a.person,
           'First chat answered', false, false, null
    from recent_first_answers a cross join window_start w
    where (select true from atum_private.admin_mc_outcomes o
      where o.person = a.person and o.answered and o.at < w.since limit 1) is null
    union all
    select t.at, 'failure:' || coalesce(t.app::text, 'matrix') || ':' || t.id, 'turn_failed', t.person,
           atum_private.admin_mc_failure_label(t.code) || ' (' || t.code || ')', true, false, null
    from atum_private.admin_mc_outcomes t cross join window_start w
    where t.code is not null and t.at between w.since and now()
    union all
    select o.paid_at, o.source || ':paid:' || o.id, 'topup_paid', o.buyer, 'Top-up paid', false, true, null
    from atum_private.admin_mc_topups o where o.paid_at is not null
    union all
    select o.created_at, o.source || ':pending:' || o.id, 'topup_pending', o.buyer,
           'Top-up pending', false, true, null
    from atum_private.admin_mc_topups o where o.status in ('creating', 'pending')
    union all
    select i.opened_at, 'incident:' || i.id, 'topup_not_credited', i.person, i.detail, true, true, null
    from atum_private.admin_incidents i where i.kind = 'topup_not_credited' and i.closed_at is null
    union all
    select r.updated_at, 'app:' || r.owner || ':' || r.request_id, 'app_opened', r.owner,
           'Opened ' || r.slug, false, false, r.slug
    from atum_private.app_bot_start_requests r where r.state = 'ready'
    union all
    select g.connected_at, 'google:connected:' || g.owner || ':' || g.revision, 'google_connected', g.owner,
           'Google connected', false, false, null
    from atum_private.google_connections g where g.connected_at is not null
    union all
    select g.updated_at, 'google:attention:' || g.owner || ':' || g.revision, 'google_expired', g.owner,
           'Google connection needs attention', true, false, null
    from atum_private.google_connections g where g.state = 'attention'
    union all
    select d.created_at, 'mac:' || d.device_service_id, 'mac_connected', d.owner_principal,
           'Mac connected', false, false, null
    from atum_private.device_services d
    union all
    select m.committed_at, 'move:' || m.move_id, 'assistant_moved', m.owner_principal,
           case when m.target_kind = 'mac' then 'Assistant moved to Mac' else 'Assistant moved to cloud' end,
           false, false, null
    from atum_private.agent_home_moves m where m.status = 'committed'
    union all
    select e.created_at, 'cloud:' || e.id, 'assistant_moved', e.owner,
           'Cloud assistant enrolled', false, false, null
    from atum_private.cloud_enrollments e where e.kind = 'cloud'
  ), latest as (
    select e.* from events e cross join window_start w
    where e.at between w.since and now()
    order by e.at desc, e.id desc limit greatest(1, least(coalesce(p_limit, 50), 50))
  )
  select coalesce(jsonb_agg(jsonb_build_object(
    'id', e.id, 'at', e.at, 'kind', e.kind, 'userId', p.id, 'personName', nullif(btrim(n.display_name), ''),
    'detail', e.detail, 'problem', e.problem, 'money', e.money
  ) || case when e.app_slug is not null then jsonb_build_object('app', jsonb_build_object(
    'slug', e.app_slug, 'name', coalesce(a.display_name, e.app_slug))) else '{}'::jsonb end
    order by e.at desc, e.id desc), '[]'::jsonb)
  from latest e
  left join atum.principals p on p.id = e.person and p.kind = 'human'
  left join atum_private.principal_handle_names n on n.principal = p.id
  left join atum.apps a on a.slug = e.app_slug
$$;

create function atum.admin_mc_watchdog_scan(p_seed boolean default false) returns integer
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  scan_at timestamptz := statement_timestamp();
  open_count integer;
begin
  -- Serialize episode updates with delivery claims, including the monitor's
  -- nested call. An open episode keeps its identity until the condition clears.
  perform pg_advisory_xact_lock(hashtextextended('atum.admin_mc_watchdog', 0));
  with app_sample as (
    select t.app,
           count(*) filter (where t.at >= scan_at - interval '1 hour') as recent,
           count(*) filter (where t.at >= scan_at - interval '1 hour' and t.code is not null) as recent_failed,
           count(*) filter (where t.at < scan_at - interval '1 hour') as baseline,
           count(*) filter (where t.at < scan_at - interval '1 hour' and t.code is not null) as baseline_failed
    from atum_private.admin_mc_outcomes t
    where t.app is not null and (t.answered or t.code is not null)
      and t.at between scan_at - interval '25 hours' and scan_at
    group by t.app
  ), signup_stalls as materialized (
    select p.id, p.created_at, case when a.handle is null then 'no handle' else 'no first answer' end as reason
    from atum.principals p
    left join atum_private.aliases a on a.principal = p.id and a.state = 'assigned'
    where p.kind = 'human' and p.state = 'active'
      and p.created_at between scan_at - interval '7 days' and scan_at - interval '24 hours'
      and (a.handle is null or not exists (select from atum_private.admin_mc_outcomes o
        where o.person = p.id and o.answered and o.at <= scan_at))
  ), candidates as materialized (
    select 'turn_failures:' || p.id as key, 'turn_failures' as kind, 'P2' as level,
           'Turn failure burst' as title, count(*) || ' failed turns in 30 minutes' as detail, p.id as person
    from atum_private.admin_mc_outcomes t join atum.principals p on t.person = p.id and p.kind = 'human'
    where t.code is not null and t.at between scan_at - interval '30 minutes' and scan_at
    group by p.id having count(*) >= 3
    union all
    select 'signup_stall', 'signup_stall', 'P2', 'Signups stalled',
           count(*) || ' stalled signups (' || count(*) filter (where reason = 'no handle') ||
           ' without a handle, ' || count(*) filter (where reason = 'no first answer') ||
           ' without a first answer). Sample by signup age: ' ||
           (select string_agg(reason || ', ' || floor(extract(epoch from scan_at - created_at) / 86400)
             || 'd old', '; ' order by created_at desc, id) from (
               select * from signup_stalls order by created_at desc, id limit 3
             ) sample), null
    from signup_stalls having count(*) > 0
    union all
    select 'app_failure_rate:' || s.app, 'app_failure_rate', 'P1', 'App failure rate jumped',
           a.slug || ': ' || s.recent_failed || ' of ' || s.recent || ' recent outcomes failed', null
    from app_sample s join atum.apps a on a.id = s.app
    where s.recent >= 10 and s.baseline >= 20 and s.recent_failed >= 3
      and s.recent_failed::numeric / nullif(s.recent, 0) >= 0.30
      and s.recent_failed::numeric / nullif(s.recent, 0)
          - s.baseline_failed::numeric / nullif(s.baseline, 0) >= 0.20
    union all
    select 'topup_not_credited:' || o.source || ':' || o.id, 'topup_not_credited', 'P1', 'Paid top-up not credited',
           case o.source when 'matrix' then 'Matrix top-up has no matching ledger credit'
             else 'Legacy top-up has no matching ledger credit' end, p.id
    from atum_private.admin_mc_topups o
    left join atum.principals p on p.id = o.buyer and p.kind = 'human'
    where o.paid_at between scan_at - interval '7 days' and scan_at - interval '15 minutes'
      and not o.credited
      and case when o.source = 'matrix' then not atum_private.admin_mc_refunded_topup(o.id) else true end
    -- assistant_crashloop is dormant until S2 supervisor heartbeat data exists.
  ), opened as (
    insert into atum_private.admin_incidents as i (dedupe_key, kind, level, title, detail, person, opened_at, notified_at)
    select key, kind, level, title, detail, person, scan_at, case when p_seed then now() end from candidates
    on conflict (dedupe_key) do update set
      id = case when i.closed_at is not null then excluded.id else i.id end,
      opened_at = case when i.closed_at is not null then excluded.opened_at else i.opened_at end,
      notified_at = case when i.closed_at is not null then null else i.notified_at end,
      closed_at = null, detail = excluded.detail, person = excluded.person
    where i.closed_at is not null or (i.detail, i.person) is distinct from (excluded.detail, excluded.person)
  ), closed as (
    update atum_private.admin_incidents i set closed_at = scan_at
    where i.closed_at is null and not exists (select 1 from candidates c where c.key = i.dedupe_key)
  )
  select count(*) into open_count from candidates;
  delete from atum_private.admin_incidents where closed_at < scan_at - interval '30 days';
  return open_count;
end
$$;

-- Baseline existing episodes for the dashboard without paging on first run.
do $$
begin
  perform atum.admin_mc_watchdog_scan(true);
end
$$;

-- The existing AWS production monitor gets a dedicated send queue projection
-- and acknowledgement. It has no access to the person/report RPCs or table.
create function atum.admin_mc_monitor_claim(p_notify boolean, p_notify_p1 boolean default false) returns setof jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  perform atum.admin_mc_watchdog_scan();
  return query
    with due as (
      select i.dedupe_key from atum_private.admin_incidents i
      where i.closed_at is null and i.notified_at is null
        and (p_notify is true or (p_notify_p1 is true and i.level = 'P1'))
        and (i.cooldown_until is null or i.cooldown_until <= statement_timestamp())
      order by i.level, i.opened_at, i.id limit 10
    ), claimed as (
      update atum_private.admin_incidents i set cooldown_until = statement_timestamp() + interval '2 hours'
      from due where due.dedupe_key = i.dedupe_key returning i.id, i.level, i.title, i.detail, i.opened_at
    )
    select jsonb_build_object('id', id, 'level', level, 'title', title, 'detail', detail)
    from claimed order by level, opened_at, id;
end
$$;

create function atum.admin_mc_monitor_sent(p_ids uuid[]) returns void
language sql security definer set search_path = pg_catalog, pg_temp as $$
  update atum_private.admin_incidents set notified_at = statement_timestamp()
  where id = any(p_ids) and notified_at is null and cooldown_until > statement_timestamp()
$$;

revoke all on atum_private.admin_mc_matrix_turns, atum_private.admin_mc_topups, atum_private.admin_mc_outcomes
  from public, anon, authenticated, service_role, ledger_monitor;
revoke all on function atum_private.admin_mc_failure_label(text), atum_private.admin_mc_refunded_topup(uuid),
  atum_private.admin_mc_last_active(uuid)
  from public, anon, authenticated, service_role, ledger_monitor;
revoke all on function atum.admin_mc_counts(), atum.admin_mc_people(text,text,text,jsonb,integer,jsonb),
  atum.admin_mc_activity(timestamptz,integer), atum.admin_mc_incidents(), atum.admin_mc_watchdog_scan(boolean),
  atum.admin_mc_monitor_claim(boolean,boolean), atum.admin_mc_monitor_sent(uuid[])
  from public, anon, authenticated, service_role, ledger_monitor;
grant execute on function atum.admin_mc_counts(), atum.admin_mc_people(text,text,text,jsonb,integer,jsonb),
  atum.admin_mc_activity(timestamptz,integer), atum.admin_mc_incidents()
  to service_role;
grant execute on function atum.admin_mc_monitor_claim(boolean,boolean), atum.admin_mc_monitor_sent(uuid[])
  to ledger_monitor;

commit;
